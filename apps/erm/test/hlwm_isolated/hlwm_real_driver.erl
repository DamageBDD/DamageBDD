%% A command loop for the Python process-lifecycle harness. exec and exec-port
%% are the real erlexec dependency; only herbstclient itself is a fixture.
-module(hlwm_real_driver).
-export([main/0, init/1]).

main() ->
    logger:set_primary_config(level, emergency),
    process_flag(trap_exit, true),
    application:set_env(erm, hlwm_restart_ms, 100),
    %% Let the production owner start erlexec, including a missing SHELL.
    start_supervisor(os:getenv("HLWM_TEST_SUPERVISOR")),
    start_monitor(),
    io:format("HLWM_READY~n"),
    loop().

loop() ->
    case io:get_line("") of
        eof -> halt();
        Line ->
            command(string:trim(Line)),
            loop()
    end.

command("status") ->
    S = hlwm_events:status(),
    io:format("HLWM_STATUS ~p ~p ~p~n",
              [maps:get(os_pid, S), maps:get(subscribers, S), maps:get(restart_pending, S)]);
command("kill_owner") ->
    exit(whereis(hlwm_events), kill),
    io:format("HLWM_OK~n");
command("stop_owner") ->
    ok = gen_server:stop(hlwm_events),
    io:format("HLWM_OK~n");
command("start_owner") ->
    start_monitor(),
    io:format("HLWM_OK~n");
command("legacy_start") ->
    {ok, P} = erm_window_event_handler:start_link(),
    unlink(P),
    Me = self(),
    ok = erm_window_event_handler:subscribe(fun(Tokens) -> Me ! {legacy_event, Tokens} end),
    io:format("HLWM_OK~n");
command("legacy_stop") ->
    ok = gen_server:stop(erm_window_event_handler),
    io:format("HLWM_OK~n");
command("events") ->
    Events = gen_server:call(hlwm_events, {get, events}),
    io:format("HLWM_EVENTS ~B~n", [length(Events)]);
command("legacy_events") ->
    Count = count_legacy_events(0),
    io:format("HLWM_LEGACY_EVENTS ~B~n", [Count]);
command("subscriber_start") ->
    Me = self(),
    Monitor = whereis(hlwm_events),
    P = spawn(fun() ->
        ok = hlwm_events:subscribe(Monitor),
        Me ! {subscribed, self()},
        receive stop -> ok end
    end),
    receive {subscribed, P} -> ok after 2000 -> error(subscriber_timeout) end,
    put(test_subscriber, P),
    io:format("HLWM_OK~n");
command("subscriber_kill") ->
    exit(get(test_subscriber), kill),
    io:format("HLWM_OK~n");
command("supervisor_check") ->
    P = whereis(hlwm_events),
    Owned = lists:any(fun({hlwm_events, Child, worker, _}) -> Child =:= P;
                        (_) -> false end, supervisor:which_children(erm_sup)),
    io:format("HLWM_SUPERVISED ~p~n", [Owned]);
command("strict_start_check") ->
    P = whereis(hlwm_events),
    {error, {already_started, P}} = hlwm_events:start_link(#{}),
    io:format("HLWM_OK~n");
command("stop_supervisor") ->
    ok = gen_server:stop(erm_sup, shutdown, 5000),
    io:format("HLWM_OK~n");
command("quit") -> halt();
command(Other) -> error({unknown_test_command, Other}).

start_monitor() ->
    P = hlwm_events:get_or_start(#{}),
    true = is_pid(P),
    unlink(P),
    ok.

count_legacy_events(N) ->
    receive {legacy_event, _Tokens} -> count_legacy_events(N + 1)
    after 0 -> N end.

start_supervisor("supervised") ->
    {ok, Sup} = supervisor:start_link({local, erm_sup}, ?MODULE, empty),
    unlink(Sup);
start_supervisor("boot_gap") ->
    Me = self(),
    spawn(fun() ->
        {ok, _Sup} = supervisor:start_link({local, erm_sup}, ?MODULE, {boot_gap, Me}),
        receive stop -> ok end
    end),
    Sup = receive {supervisor_initializing, P} -> P
          after 2000 -> error(supervisor_init_timeout) end,
    Sup = whereis(erm_sup),
    spawn(fun() -> Me ! {started_during_init, hlwm_events:get_or_start(#{})} end),
    %% The registered supervisor is deliberately still initializing. The
    %% client must wait for it, rather than claim the singleton standalone.
    receive {started_during_init, Early} -> error({escaped_supervisor, Early})
    after 50 -> ok end,
    undefined = whereis(hlwm_events),
    Sup ! continue_init,
    receive {started_during_init, Owner} when is_pid(Owner) -> ok
    after 5000 -> error(supervised_start_timeout) end;
start_supervisor(_) -> ok.

init(empty) -> {ok, {#{strategy => one_for_one}, []}};
init({boot_gap, Parent}) ->
    Parent ! {supervisor_initializing, self()},
    receive continue_init -> ok end,
    Child = #{id => hlwm_events, start => {hlwm_events, start_link, [#{}]},
              restart => permanent, shutdown => 5000,
              type => worker, modules => [hlwm_events]},
    {ok, {#{strategy => one_for_one}, [Child]}}.
