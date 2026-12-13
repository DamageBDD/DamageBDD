%% The userspace runtime owns one private AF_UNIX command endpoint. It accepts
%% only app names from erm_cli_apps; the interactive shell keeps its run_erl
%% console and does not share this protocol.
-module(erm_cli_server).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([start_link/0, child_spec/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([test_start_link/1]).
test_start_link(Listener) ->
    gen_server:start_link(?MODULE, {test_listener, Listener}, []).
-endif.

child_spec() ->
    #{id => ?MODULE, start => {?MODULE, start_link, []}, restart => permanent,
      shutdown => 5000, type => worker, modules => [?MODULE]}.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-ifdef(TEST).
init({test_listener, Listener}) ->
    process_flag(trap_exit, true),
    {ok, acceptor_state(Listener, #{})};
init([]) -> initialize().
-else.
init([]) -> initialize().
-endif.
initialize() ->
    process_flag(trap_exit, true),
    case erm_cli:socket_path() of
        {ok, Path} ->
            case prepare(Path) of
                ok -> listen(Path);
                {error, Reason} -> {stop, Reason}
            end;
        {error, Reason} -> {stop, Reason}
    end.

prepare(Path) ->
    case erm_cli:socket_info(Path) of
        {error, enoent} -> ok;
        {ok, Info} ->
            case gen_tcp:connect({local, Path}, 0,
                    [{inet_backend, inet}, {active, false}], 250) of
                {ok, Socket} -> gen_tcp:close(Socket), {error, already_listening};
                {error, econnrefused} -> remove_stale(Path, Info);
                {error, enoent} -> ok;
                {error, Reason} -> {error, Reason}
            end;
        Error -> Error
    end.

remove_stale(Path, #file_info{inode = Inode, major_device = Device}) ->
    case erm_cli:socket_info(Path) of
        {ok, #file_info{inode = Inode, major_device = Device}} -> file:delete(Path);
        _ -> {error, socket_changed}
    end.

listen(Path) ->
    Options = [{inet_backend, inet}, {ifaddr, {local, Path}}, binary,
               {active, false}, {packet, 4}, {packet_size, 256},
               {backlog, 16}, {send_timeout, 2000}],
    case gen_tcp:listen(0, Options) of
        {ok, Listener} ->
            case file:change_mode(Path, 8#600) of
                ok ->
                    {ok, Info} = erm_cli:socket_info(Path),
                    {ok, acceptor_state(Listener, #{path => Path,
                           inode => Info#file_info.inode,
                           device => Info#file_info.major_device})};
                {error, Reason} ->
                    gen_tcp:close(Listener), file:delete(Path), {stop, Reason}
            end;
        {error, Reason} -> {stop, Reason}
    end.

acceptor_state(Listener, State) ->
    Server = self(),
    Acceptor = spawn_link(fun() -> accept(Listener, Server) end),
    State#{listener => Listener, acceptor => Acceptor, readers => #{}, pending => undefined}.

%% Bounded readers keep the listener responsive while a launch is in progress.
%% Concurrent opens receive busy instead of queuing launches beyond the
%% client's deadline. App APIs start under erm_sup or without links.
accept(Listener, Server) ->
    case gen_tcp:accept(Listener) of
        {ok, Socket} ->
            case gen_server:call(Server, new_reader) of
                {ok, Reader} ->
                    case gen_tcp:controlling_process(Socket, Reader) of
                        ok -> Reader ! {socket, Socket};
                        _ -> gen_tcp:close(Socket), exit(Reader, kill)
                    end;
                busy ->
                    gen_tcp:send(Socket, <<"error busy">>),
                    gen_tcp:close(Socket)
            end,
            accept(Listener, Server);
        {error, closed} -> ok;
        {error, Reason} -> exit({accept_failed, Reason})
    end.

read_request(Server) ->
    receive {socket, Socket} ->
        try
            case gen_tcp:recv(Socket, 0, 2000) of
                {ok, Command} ->
                    Reply = gen_server:call(Server, {command, Command}, infinity),
                    gen_tcp:send(Socket, Reply);
                _ -> ok
            end
        after gen_tcp:close(Socket) end
    after 2500 -> ok
    end.

handle_call(new_reader, _From, #{readers := Readers} = State) when map_size(Readers) < 16 ->
    Server = self(),
    {Pid, Monitor} = spawn_monitor(fun() -> read_request(Server) end),
    {reply, {ok, Pid}, State#{readers := Readers#{Monitor => Pid}}};
handle_call(new_reader, _From, State) -> {reply, busy, State};
handle_call({command, <<"ping">>}, _From, State) -> {reply, <<"ok">>, State};
handle_call({command, <<"open ", Name/binary>>}, From, #{pending := undefined} = State) ->
    Server = self(),
    Token = make_ref(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        Result = try erm_cli_apps:open(binary_to_list(Name))
                 catch Class:Reason -> {error, {Class, Reason}} end,
        Server ! {opened, Token, Result}
    end),
    Timer = erlang:send_after(25000, self(), {launch_timeout, Token}),
    {noreply, State#{pending := {Token, Pid, Monitor, Timer, From}}};
handle_call({command, <<"open ", _/binary>>}, _From, State) ->
    {reply, <<"error busy">>, State};
handle_call({command, _}, _From, State) ->
    {reply, <<"error invalid_command">>, State};
handle_call(_, _From, State) -> {reply, {error, bad_request}, State}.

reply(Result) ->
    case Result of
        ok -> <<"ok">>;
        {error, Error} ->
            %% Bounded printable diagnostics, never an Erlang external term.
            Text = io_lib:format("~0P", [Error, 6]),
            Bytes = unicode:characters_to_binary(Text),
            <<"error ", (binary:part(Bytes, 0, min(2048, byte_size(Bytes))))/binary>>;
        _ -> <<"error app_launch_failed">>
    end.

handle_cast(_, State) -> {noreply, State}.
handle_info({opened, Token, Result},
            #{pending := {Token, _, Monitor, Timer, From}} = State) ->
    erlang:cancel_timer(Timer),
    erlang:demonitor(Monitor, [flush]),
    gen_server:reply(From, reply(Result)),
    {noreply, State#{pending := undefined}};
handle_info({launch_timeout, Token},
            #{pending := {Token, Pid, Monitor, _, From}} = State) ->
    exit(Pid, kill),
    erlang:demonitor(Monitor, [flush]),
    gen_server:reply(From, <<"error launch_timeout (app may still be opening)">>),
    {noreply, State#{pending := undefined}};
handle_info({'DOWN', Monitor, process, _, Reason},
            #{pending := {_, _, Monitor, Timer, From}} = State) ->
    erlang:cancel_timer(Timer),
    gen_server:reply(From, reply({error, {launch_failed, Reason}})),
    {noreply, State#{pending := undefined}};
handle_info({'DOWN', Monitor, process, _, _}, #{readers := Readers} = State) ->
    {noreply, State#{readers := maps:remove(Monitor, Readers)}};
handle_info({'EXIT', Acceptor, Reason}, #{acceptor := Acceptor} = State) ->
    {stop, {acceptor_exit, Reason}, State};
handle_info(_, State) -> {noreply, State}.

terminate(_, #{listener := Listener, acceptor := Acceptor} = State) ->
    gen_tcp:close(Listener),
    exit(Acceptor, shutdown),
    maps:foreach(fun(Monitor, Reader) ->
        exit(Reader, kill), erlang:demonitor(Monitor, [flush])
    end, maps:get(readers, State)),
    case maps:get(pending, State) of
        undefined -> ok;
        {_, Pid, Monitor, Timer, _} ->
            erlang:cancel_timer(Timer), exit(Pid, kill),
            erlang:demonitor(Monitor, [flush])
    end,
    cleanup_socket(State).

cleanup_socket(#{path := Path, inode := Inode, device := Device}) ->
    %% Do not remove a socket that somebody replaced during shutdown.
    case erm_cli:socket_info(Path) of
        {ok, #file_info{inode = Inode, major_device = Device}} -> file:delete(Path);
        _ -> ok
    end,
    ok;
cleanup_socket(_) -> ok.
