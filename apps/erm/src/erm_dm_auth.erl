%%%-------------------------------------------------------------------
%%% Authentication state machine.
%%%
%%% Credentials never enter this process. The native helper owns GREETD_SOCK,
%%% PAM conversations and GtkPasswordEntry/GtkEntry prompt buffers. Erlang sends
%%% only username + opaque session id and receives sanitized state events.
%%%-------------------------------------------------------------------
-module(erm_dm_auth).
-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/0, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record(state, {
    user = undefined,
    session = undefined,
    phase = idle,
    port = undefined,
    started_at = undefined,
    last_error = undefined
}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
status() -> gen_server:call(?MODULE, status).

init([]) ->
    process_flag(trap_exit, true),
    Id = to_bin(erm_dm_config:get(default_session, "herbstluftwm")),
    Session = case erm_dm_sessions:lookup(Id) of
        {ok, _} -> Id;
        _ -> undefined
    end,
    {ok, #state{session = Session}}.

handle_call(status, _From, S) ->
    {reply, public_status(S), S};
handle_call({select_user, User0}, _From, S = #state{phase = idle}) ->
    User = to_bin(User0),
    case erm_dm_users:lookup(User) of
        {ok, _} -> {reply, ok, S#state{user = User, last_error = undefined}};
        Error -> {reply, Error, S}
    end;
handle_call({select_session, Id0}, _From, S = #state{phase = idle}) ->
    Id = to_bin(Id0),
    case erm_dm_sessions:lookup(Id) of
        {ok, _} -> {reply, ok, S#state{session = Id, last_error = undefined}};
        Error -> {reply, Error, S}
    end;
handle_call(login, _From, S = #state{phase = idle, user = U, session = Session}) when
    is_binary(U), is_binary(Session)
->
    case erm_dm_switch:greeter_action(U) of
        new_login -> authenticate(U, Session, S);
        resumed ->
            %% greetd still owns this greeter. Do not enter accepted or exit:
            %% the other desktop's locker handles the returning user.
            {reply, {ok, resumed}, S#state{user = undefined, last_error = undefined}};
        {error, Reason} ->
            Error = {switch_session, Reason},
            {reply, {error, Error}, S#state{last_error = Error}}
    end;
handle_call(login, _From, S = #state{phase = idle}) ->
    {reply, {error, selection_incomplete}, S};
handle_call(login, _From, S) ->
    {reply, {error, busy}, S};
handle_call(cancel, _From, S = #state{phase = accepted}) ->
    {reply, {error, session_starting}, S};
handle_call(cancel, _From, S) ->
    {reply, ok, request_cancel(S)};
handle_call(_, _, S) ->
    {reply, {error, unsupported_call}, S}.

authenticate(User, Session, S) ->
    case start_helper(User, Session) of
        {ok, Port} ->
            {reply, {ok, authenticating}, S#state{
                phase = authenticating,
                port = Port,
                started_at = erlang:monotonic_time(millisecond),
                last_error = undefined
            }};
        Error ->
            {reply, Error, S#state{last_error = sanitize(Error)}}
    end.

handle_cast(_, S) -> {noreply, S}.

handle_info({Port, {data, {eol, Data}}}, S = #state{port = Port}) ->
    {noreply, helper_event(Data, S)};
handle_info({Port, {data, {noeol, _Data}}}, S = #state{port = Port}) ->
    %% The native protocol only emits short fixed tokens. Overlong lines are
    %% discarded rather than accumulated into OTP state.
    {noreply, S};
handle_info({Port, {exit_status, Status}}, S = #state{port = Port, phase = Phase}) ->
    case {Status, Phase} of
        {0, accepted} -> {noreply, S#state{port = undefined}};
        {_, cancelling} -> {noreply, finish_attempt(cancelled, undefined, S)};
        {_, failed} -> {noreply, finish_attempt(S#state.last_error, S#state.last_error, S)};
        _ -> {noreply, finish_attempt(interrupted, {helper_exit, Status}, S)}
    end;
handle_info({'EXIT', Port, Reason}, S = #state{port = Port}) ->
    {noreply, finish_attempt(interrupted, sanitize(Reason), S)};
handle_info({cancel_timeout, Port}, S = #state{port = Port, phase = Phase}) when Phase =/= accepted ->
    _ = erm_dm_ops:stop_port(Port),
    {noreply, finish_attempt(cancelled, cancellation_timeout, S)};
handle_info(stop_greeter, S = #state{phase = accepted}) ->
    case erm_dm_config:get(exit_on_accept, true) of
        true ->
            spawn(fun() ->
                timer:sleep(25),
                init:stop(0)
            end);
        false ->
            ok
    end,
    {noreply, S};
handle_info(_, S) ->
    {noreply, S}.

terminate(_, S) ->
    _ = cancel_helper(S),
    ok.
code_change(_, S, _) -> {ok, S}.

start_helper(User, SessionId) ->
    Helper0 = erm_dm_config:get(auth_helper, default_helper()),
    Helper = path(Helper0),
    case filelib:is_regular(Helper) of
        false ->
            {error, {auth_helper_missing, Helper}};
        true ->
            Env = sanitized_env(["GREETD_SOCK", "DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR"
                                 | erm_dm_config:phone_env()]),
            try
            Port = open_port({spawn_executable, Helper}, [
                binary,
                exit_status,
                stderr_to_stdout,
                {line, 512},
                {args, [binary_to_list(User), binary_to_list(SessionId)]},
                {env, Env}
            ]),
            {ok, Port}
            catch error:_ -> {error, auth_helper_start_failed} end
    end.

default_helper() ->
    case code:priv_dir(erm) of
        {error, _} -> "apps/erm/priv/erm_greetd_auth";
        Dir -> filename:join(Dir, "erm_greetd_auth")
    end.

helper_event(<<"state:prompt">>, S = #state{phase = cancelling}) -> S;
helper_event(<<"state:authenticating">>, S = #state{phase = cancelling}) -> S;
helper_event(<<"state:prompt">>, S) ->
    publish(prompt),
    S#state{phase = prompting};
helper_event(<<"state:authenticating">>, S) ->
    publish(authenticating),
    S#state{phase = authenticating};
helper_event(<<"state:accepted">>, S) ->
    publish(accepted),
    erlang:send_after(100, self(), stop_greeter),
    S#state{phase = accepted};
helper_event(<<"state:cancelled">>, S) ->
    publish(cancelled),
    S#state{phase = cancelling};
helper_event(<<"error:auth_failed">>, S) ->
    publish(auth_failed),
    S#state{phase = failed, last_error = auth_failed};
helper_event(<<"error:", Rest/binary>>, S) ->
    Err = {auth_helper, safe_token(Rest)},
    publish(Err),
    S#state{phase = failed, last_error = Err};
helper_event(_Unknown, S) ->
    S.

request_cancel(S = #state{port = undefined}) ->
    finish_attempt(cancelled, undefined, S);
request_cancel(S = #state{port = Port, phase = cancelling}) ->
    %% An existing request already has its own bounded fallback timer.
    S#state{port = Port};
request_cancel(S = #state{port = Port}) ->
    send_cancel(Port),
    erlang:send_after(1500, self(), {cancel_timeout, Port}),
    S#state{phase = cancelling};
request_cancel(S) -> S.

%% Retry becomes available only after the helper has actually relinquished
%% its greetd conversation. Also notify the chooser on silent helper exits.
finish_attempt(Result, LastError, S) ->
    publish({idle, Result}),
    S#state{phase = idle, port = undefined, last_error = LastError}.

send_cancel(Port) ->
    _ =
        try
            port_command(Port, <<"cancel\n">>)
        catch
            _:_ -> false
        end,
    ok.

cancel_helper(S = #state{port = undefined}) -> S;
cancel_helper(S = #state{phase = accepted, port = Port}) ->
    %% greetd has accepted StartSession; don't cancel it while the greeter's
    %% normal shutdown is handing control to the authenticated session.
    await_cancel_exit(Port, erlang:monotonic_time(millisecond) + 1000),
    S#state{port = undefined};
cancel_helper(S = #state{port = Port}) ->
    send_cancel(Port),
    %% Shutdown also gives the helper a chance to cancel the greetd session
    %% before TERM. Simply disconnecting could leave authentication pending.
    await_cancel_exit(Port, erlang:monotonic_time(millisecond) + 1000),
    S#state{phase = idle, port = undefined}.

await_cancel_exit(Port, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {exit_status, _}} -> ok;
        {'EXIT', Port, _} -> ok;
        {Port, {data, _}} -> await_cancel_exit(Port, Deadline)
    after Remaining -> erm_dm_ops:stop_port(Port)
    end.

public_status(S) ->
    #{
        user => S#state.user,
        session => S#state.session,
        phase => S#state.phase,
        last_error => S#state.last_error,
        helper_alive => is_port(S#state.port)
    }.

publish(Event) ->
    case whereis(erm_dm_ui) of
        undefined -> ok;
        Pid -> Pid ! {erm_dm_auth, Event}
    end.

sanitized_env(Names) ->
    [
        {N,
            case os:getenv(N) of
                false -> false;
                V -> V
            end}
     || N <- Names
    ].

safe_token(B) ->
    <<<<C>> || <<C>> <= B, (C >= $a andalso C =< $z) orelse C =:= $_ orelse C =:= $->>.
sanitize({auth_helper_missing, _} = E) -> E;
sanitize(_) -> internal_error.
path(B) when is_binary(B) -> binary_to_list(B);
path(L) when is_list(L) -> L.
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
