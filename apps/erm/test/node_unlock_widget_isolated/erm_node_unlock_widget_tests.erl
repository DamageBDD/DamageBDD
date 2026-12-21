-module(erm_node_unlock_widget_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.

widget_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun unlock_and_retry/0,
        fun unavailable_and_uninitialized/0,
        fun close_during_request/0
    ]}.

setup() ->
    application:set_env(erm, log_to_file, false),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake}),
    unlink(Sup),
    ok = gtknode4:await_ready(1000),
    Sup.

cleanup(Sup) ->
    erm_node_unlock:close(),
    gen_server:stop(Sup).

open() ->
    register(node_unlock_test, self()),
    ok = erm_node_unlock:show(),
    {Worker, status} = next_request(),
    Worker.

next_request() ->
    receive {node_request, Pid, Op} -> {Pid, Op}
    after 1000 -> error(expected_node_request)
    end.

%% gtkgs names are scoped to the owner. Resolve the widget's reference once
%% through its registry; all reads, edits and input use the public gtkgs API.
object(Name) ->
    Gs = gtkgs:server(),
    gen_server:call(Gs, {read, whereis(erm_node_unlock), Name, id}).

wait_property(Name, Property, Value) ->
    Ref = object(Name),
    ok = wait(fun() -> gtkgs:read(Ref, Property) =:= Value end, 100).

wait(Check, N) ->
    case Check() of
        true -> ok;
        false when N > 0 -> timer:sleep(10), wait(Check, N - 1);
        false -> error(widget_update_timed_out)
    end.

click(Name) -> gtkgs:inject(object(Name), clicked, #{}).

unlock_and_retry() ->
    StatusWorker = open(),
    Password = object(node_unlock_password),
    ?assertEqual(true, gtkgs:read(Password, secret)),
    ?assertEqual(false, gtkgs:read(Password, enabled)),
    Owner = whereis(erm_node_unlock),
    ok = erm_node_unlock:show(),
    ?assertEqual(Owner, whereis(erm_node_unlock)),
    StatusWorker ! {reply, {ok, locked}},
    wait_property(node_unlock_submit, enabled, true),
    Sample = <<" a passphrase with spaces ">>,
    ok = gtkgs:config(Password, {text, Sample}),
    ok = gtkgs:inject(Password, activate, #{key => return}),
    {Submit, {unlock, Sample}} = next_request(),
    ?assertEqual(<<>>, gtkgs:read(Password, text)),
    ?assertEqual(false, gtkgs:read(Password, enabled)),
    ok = click(node_unlock_submit),
    Submit ! {reply, {error, invalid_password}},
    wait_property(node_unlock_submit, enabled, true),
    ok = gtkgs:config(Password, {text, Sample}),
    ok = click(node_unlock_submit),
    {Second, {unlock, Sample}} = next_request(),
    Second ! {reply, ok},
    wait_property(node_unlock_check, enabled, true),
    ?assertEqual(false, gtkgs:read(Password, enabled)),
    ?assertEqual(false, gtkgs:read(object(node_unlock_submit), enabled)),
    ?assertEqual(<<>>, gtkgs:read(Password, text)),
    ?assertEqual(nomatch, binary:match(term_to_binary(gtkgs:events_since(0)), Sample)).

unavailable_and_uninitialized() ->
    Initial = open(),
    Initial ! {reply, {error, unavailable}},
    wait_property(node_unlock_check, enabled, true),
    ?assertEqual(false, gtkgs:read(object(node_unlock_password), enabled)),
    ok = click(node_unlock_check),
    {Next, status} = next_request(),
    Next ! {reply, {ok, uninitialized}},
    wait_property(node_unlock_check, enabled, true),
    ?assertEqual(false, gtkgs:read(object(node_unlock_submit), enabled)),
    ok = click(node_unlock_check),
    {Last, status} = next_request(),
    Last ! {reply, {ok, unlocked}},
    wait_property(node_unlock_check, enabled, true),
    ?assertEqual(false, gtkgs:read(object(node_unlock_password), enabled)).

close_during_request() ->
    Worker = open(),
    UiMon = monitor(process, whereis(erm_node_unlock)),
    WorkMon = monitor(process, Worker),
    ok = click(node_unlock_close),
    receive {'DOWN', UiMon, process, _, normal} -> ok after 1000 -> error(window_still_open) end,
    receive {'DOWN', WorkMon, process, Worker, _} -> ok after 1000 -> error(worker_still_alive) end.
-endif.
