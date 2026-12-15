%% On-demand GTKGS window for the local DamageBDD node.
-module(erm_node_unlock).
-behaviour(gen_server).

-export([show/0, close/0, start_link/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {window, gtk_monitor, phase = checking, worker = undefined}).

show() ->
    case whereis(?MODULE) of
        undefined ->
            case prepare_gtk() of
                ok -> open_window();
                Error -> Error
            end;
        Pid -> gen_server:call(Pid, show)
    end.

close() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:stop(Pid)
    end.

prepare_gtk() ->
    %% Starting the GTK session may itself add a child to erm_sup. Do this
    %% before asking that supervisor to start our widget.
    try
        case whereis(gtkgs) of
            undefined ->
                case erm_sup:start_gtknode4_on_demand() of
                    {ok, _} -> gtknode4:await_ready(5000);
                    Error -> Error
                end;
            _ -> gtknode4:await_ready(5000)
        end
    catch _:_ -> {error, gtk_unavailable}
    end.

open_window() ->
    Result = case whereis(erm_sup) of
        undefined -> gen_server:start({local, ?MODULE}, ?MODULE, [], []);
        Sup -> supervisor:start_child(Sup, #{id => ?MODULE,
            start => {?MODULE, start_link, []}, restart => temporary})
    end,
    case Result of
        {ok, _} -> ok;
        {error, {already_started, Pid}} -> gen_server:call(Pid, show);
        Error -> Error
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    process_flag(sensitive, true),
    process_flag(trap_exit, true),
    Server = gtkgs:server(),
    case gtkgs:create_tree(Server, tree()) of
        {ok, [Window]} ->
            %% Older native builds may ignore an option. Verify the actual
            %% GtkEntry before presenting the window or enabling input.
            case gtkgs:read(node_unlock_password, secret) of
                true ->
                    ok = gtkgs:config(Window, {show, true}),
                    S = #state{window = Window, gtk_monitor = monitor(process, Server)},
                    {ok, check_status(S)};
                _ -> {stop, masked_entry_unavailable}
            end;
        {error, Reason} -> {stop, Reason}
    end.

tree() ->
    [{window, node_unlock_window, [{title, "Unlock DamageBDD node"}, {width, 430},
        {height, 220}, {show, false}, {wm_class, "erm_node_unlock"}], [
        {frame, [{orient, vertical}, {spacing, 12}, {margin, 18}], [
            {label, node_unlock_status, [{text, "Checking local node status..."}, {wrap, true}]},
            {entry, node_unlock_password, [{secret, true}, {enable, false},
                {placeholder, "Node password"}, {hexpand, true}]},
            {frame, [{orient, horizontal}, {spacing, 8}], [
                {button, node_unlock_submit, [{label, "Unlock"}, {enable, false}]},
                {button, node_unlock_check, [{label, "Check status"}, {enable, false}]},
                {button, node_unlock_close, [{label, "Close"}]}
            ]}
        ]}
    ]}].

handle_call(show, _From, S = #state{phase = Phase}) ->
    ok = gtkgs:config(S#state.window, {show, true}),
    case Phase of
        unlocked -> {reply, ok, check_status(S)};
        unknown -> {reply, ok, check_status(S)};
        _ -> {reply, ok, S}
    end;
handle_call(_, _From, S) -> {reply, {error, unsupported_call}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, node_unlock_close, click, _, _}, S) -> {stop, normal, S};
handle_info({gtkgs, node_unlock_window, hidden, _, _}, S) -> {stop, normal, S};
handle_info({gtkgs, node_unlock_window, destroy, _, _}, S) ->
    %% GTKGS already removed the window and its children.
    {stop, normal, S#state{window = undefined}};
handle_info({gtkgs, node_unlock_check, click, _, _}, S = #state{worker = undefined}) ->
    {noreply, check_status(S)};
handle_info({gtkgs, node_unlock_submit, click, _, _}, S = #state{phase = locked}) ->
    {noreply, submit(S), hibernate};
handle_info({gtkgs, node_unlock_password, keypress, _, ['Return' | _]},
            S = #state{phase = locked}) ->
    {noreply, submit(S), hibernate};
handle_info({node_reply, Pid, Reply}, S = #state{worker = {Pid, Mon}}) ->
    demonitor(Mon, [flush]),
    {noreply, finish(S#state.phase, Reply, S#state{worker = undefined})};
handle_info({'DOWN', Mon, process, _, _}, S = #state{gtk_monitor = Mon}) ->
    {stop, normal, S#state{window = undefined}};
handle_info({'DOWN', Mon, process, _, _}, S = #state{worker = {_, Mon}}) ->
    {noreply, finish(S#state.phase, {error, unavailable}, S#state{worker = undefined})};
handle_info(_, S) -> {noreply, S}.

check_status(S) ->
    ok = gtkgs:config(node_unlock_password, {text, <<>>}),
    S1 = render(checking, "Checking local node status...", S),
    request(fun erm_node_unlock_client:status/0, S1).

submit(S) ->
    Password = gtkgs:read(node_unlock_password, text),
    ok = gtkgs:config(node_unlock_password, {text, <<>>}),
    case Password of
        <<>> -> render(locked, "Enter the node password.", S);
        P when is_binary(P) ->
            S1 = render(unlocking, "Unlocking local node...", S),
            request(fun() -> erm_node_unlock_client:unlock(P) end, S1);
        _ -> render(locked, "Could not read the password. Enter it again.", S)
    end.

request(Fun, S) ->
    Owner = self(),
    Worker = spawn_opt(fun() ->
        process_flag(sensitive, true),
        Reply = try Fun() catch _:_ -> {error, unavailable} end,
        Owner ! {node_reply, self(), Reply}
    end, [link, monitor]),
    S#state{worker = Worker}.

finish(checking, {ok, locked}, S) ->
    render(locked, "The local node is locked. Enter its password.", S);
finish(checking, {ok, unlocked}, S) ->
    render(unlocked, "The local node is already unlocked.", S);
finish(checking, {ok, uninitialized}, S) ->
    render(unknown, "Initialize the node wallet in DamageBDD, then check status.", S);
finish(unlocking, ok, S) ->
    render(unlocked, "DamageBDD node unlocked.", S);
finish(unlocking, {error, invalid_password}, S) ->
    render(locked, "Incorrect node password. Try again.", S);
finish(unlocking, {error, password_required}, S) ->
    render(locked, "Enter the node password.", S);
finish(unlocking, {error, not_initialized}, S) ->
    render(unknown, "The node wallet needs to be initialized in DamageBDD.", S);
finish(_, {error, forbidden}, S) ->
    render(unknown, "Ask the node operator to grant this desktop the node_unlock permission.", S);
finish(_, {error, unauthorized}, S) ->
    render(unknown, "The node rejected this desktop credential. Reconnect the ERM bridge.", S);
finish(_, {error, invalid_config}, S) ->
    render(unknown, "Check the DamageBDD bridge settings in ERM.", S);
finish(checking, {error, unavailable}, S) ->
    render(unknown, "Check that the local DamageBDD node and its ERM bridge are running.", S);
finish(_, {error, busy}, S) ->
    render(unknown, "The node is busy. Check its status again shortly.", S);
finish(unlocking, _, S) ->
    render(unknown, "Could not confirm the unlock. Check the node status.", S);
finish(checking, _, S) ->
    render(unknown, "Could not read node status. Check that DamageBDD is running.", S).

render(Phase, Text, S) ->
    Locked = Phase =:= locked,
    ok = gtkgs:config(node_unlock_password, [{enable, Locked}, {setfocus, Locked}]),
    ok = gtkgs:config(node_unlock_submit, {enable, Locked}),
    ok = gtkgs:config(node_unlock_check, {enable, Phase =/= checking andalso Phase =/= unlocking}),
    ok = gtkgs:config(node_unlock_status, {text, Text}),
    S#state{phase = Phase}.

terminate(_, S) ->
    case S#state.worker of
        {Pid, _} -> exit(Pid, kill);
        undefined -> ok
    end,
    case S#state.window of
        undefined -> ok;
        Window ->
            %% GTKGS also destroys all owner objects when this process exits.
            try
                _ = gtkgs:config(node_unlock_password, {text, <<>>}),
                gtkgs:destroy(Window)
            catch _:_ -> ok
            end
    end,
    ok.
