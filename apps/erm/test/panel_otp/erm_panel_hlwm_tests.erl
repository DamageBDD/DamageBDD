-module(erm_panel_hlwm_tests).
-include_lib("eunit/include/eunit.hrl").

multihead_snapshot_test() ->
    Command = fun
        (["list_monitors"]) ->
            {ok, <<"0: 1920x1080+0+0 with tag \"one two\" [FOCUS]\n"
                   "1: 0x600+0+0 with tag \"invalid\"\n"
                   "3: 900x1600+1920+38 with tag \"3\" (name \"right\")\n">>};
        (["chain", ",", "tag_status", "0", ",", "echo", B,
          ",", "tag_status", "3", ",", "echo", B,
          ",", "foreach", "C", "clients.", "--filter-name=focus",
          "get_attr", "clients.focus.winid", ",", "echo", B,
          ",", "foreach", "C", "clients.", "--filter-name=0x[0-9a-fA-F]+",
          "sprintf", "ROW", Format, "C", "C", "C", "C", "C", "echo", "ROW"]) ->
            ?assertEqual(5, length(binary:matches(Format, B))),
            {ok, fields(B, [<<"\t#one two\t:dev\t!3\t.4\t-5\t">>, <<"\t%one two\t+3\t">>, <<"0xa">>],
                        [[<<"0x7">>, <<"Firefox">>, <<>>, <<"3">>, <<"Docs — Work"/utf8>>],
                         [<<"0x8">>, <<"Erm_Panel">>, <<>>, <<"3">>, <<"ERM Panel">>],
                         [<<"0x9">>, <<"erm_menu">>, <<>>, <<"3">>, <<"Windows">>],
                         [<<"0xa">>, <<"Editor">>, <<>>, <<"one two">>, <<"<x>\tA\nB  東京"/utf8>>],
                         [<<"0xb">>, <<"Rofi">>, <<>>, <<"3">>, <<"Search">>],
                         [<<"0xc">>, <<>>, <<"term0">>, <<"4">>, <<>>]])}
    end,
    Windows = [#{id => <<"0xa">>, title => <<"<x> A B 東京"/utf8>>, app => <<"Editor">>,
                 tag => <<"one two">>, focused => true},
               #{id => <<"0x7">>, title => <<"Docs — Work"/utf8>>, app => <<"Firefox">>,
                 tag => <<"3">>, focused => false},
               #{id => <<"0xc">>, title => <<"Untitled">>, app => <<"term0">>,
                 tag => <<"4">>, focused => false}],
    ?assertEqual([#{index => 0, rect => {0, 0, 1920, 1080}, focused => true,
                    title => <<"<x> A B 東京"/utf8>>, windows => Windows,
                    tags => [{$#, <<"one two">>}, {$:, <<"dev">>}, {$!, <<"3">>},
                             {$., <<"4">>}, {$-, <<"5">>}]},
                  #{index => 3, rect => {1920, 38, 900, 1600}, focused => false,
                    title => <<>>, windows => Windows,
                    tags => [{$%, <<"one two">>}, {$+, <<"3">>}]}],
                 erm_panel_hlwm:snapshot(Command)).

fields(B, Header, Windows) ->
    iolist_to_binary([[[Part,B,"\n"] || Part <- Header],
                      [[lists:join(B,Row),B,"\n"] || Row <- Windows]]).

empty_and_invalid_clients_test() ->
    Snapshot = fun(Rows) ->
        erm_panel_hlwm:snapshot(fun
            (["list_monitors"]) -> {ok, <<"0: 800x600+0+0">>};
            (["chain", ",", "tag_status", "0", ",", "echo", B | _]) ->
                {ok, fields(B, [<<"\t#one\t">>, <<>>], Rows)}
        end)
    end,
    ?assertMatch([#{windows := [], title := <<>>}], Snapshot([])),
    ?assertMatch([#{title := <<>>, windows := [#{focused := false}]}],
                 Snapshot([[<<"0x123">>, <<"App">>, <<>>, <<"other">>, <<"Hidden tag">>]])),
    ?assertEqual(error, Snapshot([[<<"0x123">>, <<"App">>]])),
    ?assertEqual(error, Snapshot([[<<"0x123 title">>, <<"App">>, <<>>, <<"tag">>, <<"Title">>]])).

discard_incomplete_snapshot_test() ->
    ?assertEqual(error, erm_panel_hlwm:snapshot(fun(_) -> error end)),
    ?assertEqual(error, erm_panel_hlwm:snapshot(fun(_) -> {ok, <<"no screens">>} end)),
    ?assertEqual(error, erm_panel_hlwm:snapshot(fun
        (["list_monitors"]) -> {ok, <<"3: 640x480+15+0">>};
        (["chain" | _]) -> {ok, <<"partial reply">>}
    end)),
    ?assertEqual(error, erm_panel_hlwm:snapshot(fun
        (["list_monitors"]) -> {ok, <<"0: 900x600+0+0\n1: 900x600+900+0">>};
        (["chain", ",", "tag_status", "0", ",", "echo", B | _]) ->
            {ok, <<"\t#one\t", B/binary, "\n", B/binary, "Editor">>}
    end)).

argv_test() ->
    Name = <<"$(ignored) * 'test' 東京"/utf8>>,
    ?assertEqual(["and", ",", "focus_monitor", "2", ",", "use", Name],
                 erm_panel_hlwm:select_args(2, Name)),
    ?assertEqual(["and", ".", "focus_monitor", "0", ".", "use", <<",">>],
                 erm_panel_hlwm:select_args(0, <<",">>)),
    ?assertEqual({ok, Name}, erm_panel_hlwm:run(os:find_executable("printf"), ["%s", Name], 1000)),
    ?assertEqual(error, erm_panel_hlwm:run(os:find_executable("sleep"), ["30"], 40)).

framing_test() ->
    {[], A} = erm_panel_hlwm:frames(<<"window_title_changed\t0x4\ntitle\n">>, <<>>),
    {Lines, <<"erm_">>} = erm_panel_hlwm:frames(<<"reload", 0, "tag_changed\t3", 0, "erm_">>, A),
    ?assertEqual([background, refresh], lists:map(fun erm_panel_hlwm:event/1, Lines)),
    ?assertEqual({focus, <<"0x42">>}, erm_panel_hlwm:event(<<"focus_changed\t0x42\tEditor\tDocs">>)),
    ?assertEqual(refresh, erm_panel_hlwm:event(<<"focus_changed\tbad ID\tEditor">>)),
    ?assertEqual(refresh, erm_panel_hlwm:event(<<"tag_flags">>)),
    {[Hook], <<>>} = erm_panel_hlwm:frames(<<"panel\tclock", 0>>, <<"erm_">>),
    ?assertEqual(clock, erm_panel_hlwm:event(Hook)),
    ?assertEqual(kdeconnect, erm_panel_hlwm:event(<<"erm_panel\tkdeconnect">>)),
    {[], drop} = erm_panel_hlwm:frames(binary:copy(<<"x">>, 65537), <<>>),
    ?assertEqual({[<<"monitor_removed">>], <<>>},
                 erm_panel_hlwm:frames(<<"quit_panel", 0, "monitor_removed", 0>>, drop)),
    ?assertEqual(refresh, erm_panel_hlwm:event(<<"monitors_changed">>)),
    ?assertEqual(ignore, erm_panel_hlwm:event(<<"quit_panel\t1">>)).

%% Exercise the shared owner contract without launching any WM or X server.
with_listener(Run) ->
    Test = self(),
    Client = fun(Args) ->
        Test ! {query, self(), Args},
        receive {reply, Result} -> Result after 3000 -> error end
    end,
    true = register(hlwm_events, self()),
    try
        {ok, Server} = gen_server:start_link({local, erm_panel_hlwm}, erm_panel_hlwm, Client, []),
        Listener = receive
            {'$gen_call', From, {subscribe, Pid}} -> gen_server:reply(From, ok), Pid
        after 1000 -> error(no_subscription) end,
        Ref = monitor(process, Listener),
        try
            ok = erm_panel_hlwm:subscribe(),
            Run(Listener)
        after gen_server:stop(Server) end,
        receive {'DOWN', Ref, process, Listener, _} -> ok
        after 1000 -> error(orphan_subscription) end
    after unregister(hlwm_events) end.

upgrade_test() ->
    Previous = {state, fun(_) -> error end, #{}, [], undefined, undefined, false, undefined},
    {noreply, S} = erm_panel_hlwm:handle_info(unknown, Previous),
    ?assertEqual(erlang:append_element(Previous, []), S).

recent_windows_test() ->
    with_listener(fun(Listener) ->
        Hook = fun(Raw) -> Listener ! {hlwm_event, self(), #{raw => Raw}} end,
        Reply = fun(Worker, Current, Ids) ->
            Worker ! {reply, {ok, <<"0: 800x600+0+0">>}},
            receive
                {query, Worker, ["chain", ",", "tag_status", "0", ",", "echo", Boundary | _]} ->
                    Rows = [[Id, "Editor", "", "one", "Report"] || Id <- Ids],
                    Worker ! {reply, {ok, fields(Boundary, [<<"\t#one\t">>, Current], Rows)}}
            after 1000 -> error(no_tags) end
        end,
        Order = fun() ->
            receive
                {panel_desktop, [#{windows := Windows}]} -> [Id || #{id := Id} <- Windows]
            after 1000 -> error(no_desktop) end
        end,
        [A,B,C,D] = All = [<<"0x1">>, <<"0x2">>, <<"0x3">>, <<"0x4">>],
        Reply(query(["list_monitors"]), A, All),
        ?assertEqual(All, Order()),
        %% Visit several identically titled windows while a read is
        %% blocked, then return to the original before the next snapshot.
        Hook("monitor_changed"),
        Old = query(["list_monitors"]),
        [Hook(["focus_changed\t", Id, "\tReport"]) || Id <- [D,C,D,A]],
        Hook("erm_panel\tclock"),
        receive {panel_hook, clock} -> ok after 500 -> error(no_clock) end,
        Reply(Old, A, All),
        Reply(query(["list_monitors"]), A, All),
        ?assertEqual([A,D,C,B], Order()),
        %% The snapshot corrects a missed focus hook. A closed XID must
        %% lose its rank, even if a later client reuses it.
        Hook("tag_changed"),
        Reply(query(["list_monitors"]), B, [A,B,C]),
        ?assertEqual([B,A,C], Order()),
        Hook("tag_changed"),
        Reply(query(["list_monitors"]), <<>>, [D,C,B,A]),
        ?assertEqual([B,A,C,D], Order())
    end).

shared_events_test() ->
    with_listener(fun(Listener) ->
        %% Keep the first query blocked while a burst of events is delivered.
        %% Clock and activity hooks must remain responsive during the query.
        First = query(["list_monitors"]),
        [Listener ! {hlwm_event, self(), #{raw => "monitor_changed"}} || _ <- lists:seq(1, 30)],
        lists:foreach(fun({Raw, Expected}) ->
            Listener ! {hlwm_event, self(), #{raw => Raw}},
            receive {panel_hook, Action} -> ?assertEqual(Expected, Action)
            after 500 -> error({no_hook, Raw}) end
        end, [{"erm_panel\tclock", clock}, {"erm_panel\tactivity", activity},
              {"reload", reload}, {"quit_panel", quit}]),
        ?assertEqual({0, 0, 800, 600}, desktop(First, <<"0: 800x600+0+0">>)),
        ?assertEqual({0, 0, 900, 720}, desktop(query(["list_monitors"]), <<"0: 900x720+0+0">>)),
        %% A second click overtakes a query already in flight. Even a
        %% complete response from the first click must not flash onscreen.
        ok = erm_panel_hlwm:use(0, <<"one">>),
        query(erm_panel_hlwm:select_args(0, <<"one">>)) ! {reply, {ok, <<>>}},
        Old = query(["list_monitors"]),
        ok = erm_panel_hlwm:use(0, <<"two">>),
        %% The WM must receive the click while its old read is still blocked.
        UseTwo = query(erm_panel_hlwm:select_args(0, <<"two">>)),
        reply_desktop(Old, <<"0: 640x480+0+0">>),
        UseTwo ! {reply, {ok, <<>>}},
        ?assertEqual({0, 0, 1024, 768}, desktop(query(["list_monitors"]), <<"0: 1024x768+0+0">>)),
        %% A failed update must leave the last layout intact.
        ok = erm_panel_hlwm:use(0, <<",">>),
        query(["and", ".", "focus_monitor", "0", ".", "use", <<",">>]) ! {reply, {ok, <<>>}},
        query(["list_monitors"]) ! {reply, error},
        receive
            {query, _, _} -> error(extra_query);
            {panel_desktop, _} -> error(lost_layout)
        after 150 -> ok end
    end).

query(Args) ->
    receive {query, Worker, Actual} -> ?assertEqual(Args, Actual), Worker
    after 1000 -> error({no_query, Args}) end.

desktop(Worker, Monitor) ->
    reply_desktop(Worker, Monitor),
    receive {panel_desktop, [#{rect := Rect}]} -> Rect
    after 1000 -> error(no_desktop) end.

reply_desktop(Worker, Monitor) ->
    Worker ! {reply, {ok, Monitor}},
    receive
        {query, Worker, ["chain", ",", "tag_status", "0", ",", "echo", B | _]} ->
            Worker ! {reply, {ok, fields(B, [<<"\t#one\t">>, <<>>], [])}}
    after 1000 -> error(no_tags) end.

idle_exit_test() ->
    Owner = self(),
    {Listener, Ref} = spawn_monitor(fun() ->
        erm_panel_hlwm:idle(Owner, os:find_executable("printf"), ["erm_panel\\tactivity\\0"])
    end),
    receive {event, Listener, activity} -> ok after 500 -> error(no_event) end,
    receive {'DOWN', Ref, process, Listener, wm_exit} -> ok
    after 500 -> error(no_exit) end.

%% The real idle client can ignore stdin EOF. Verify the actual Linux child
%% exits if the panel owner disappears without executing terminate/2.
idle_owner_death_test() ->
    Owner = spawn(fun() -> receive stop -> ok end end),
    {Listener, Ref} = spawn_monitor(fun() ->
        erm_panel_hlwm:idle(Owner, os:find_executable("sleep"), ["30"])
    end),
    try
        Identity = await_child(Listener, 100),
        ?assert(erm_dm_ops:process_alive(Identity)),
        exit(Owner, kill),
        receive {'DOWN', Ref, process, Listener, normal} -> ok
        after 3500 -> error(orphan_listener) end,
        ?assertNot(erm_dm_ops:process_alive(Identity))
    after exit(Owner, kill) end.

%% Both a foreground selection and a background read own a real OS
%% process. Check orderly restart and the case where terminate/2 cannot run.
command_owner_shutdown_test_() ->
    [{lists:flatten(io_lib:format("~p worker on ~p shutdown", [Role, Stop])),
      fun() -> worker_shutdown(Role, Stop) end} ||
        Role <- [selection, snapshot], Stop <- [normal, kill]].

worker_shutdown(Role, Stop) ->
    Test = self(),
    Sleep = os:find_executable("sleep"),
    Command = fun(Args) ->
        Selection = hd(Args) =:= "and",
        case Selection =:= (Role =:= selection) of
            true ->
                Test ! {started, self()},
                erm_panel_hlwm:run(Sleep, ["30"], 30000);
            false -> error
        end
    end,
    true = register(hlwm_events, Test),
    try
        {ok, Server} = gen_server:start_link({local,erm_panel_hlwm}, erm_panel_hlwm, Command, []),
        unlink(Server),
        try
            receive {'$gen_call',From,{subscribe,_}} -> gen_server:reply(From,ok)
            after 1000 -> error(no_subscription) end,
            case Role of selection -> erm_panel_hlwm:use(0, <<"one">>); snapshot -> ok end,
            Worker = receive {started, Pid} -> Pid after 1000 -> error(no_worker) end,
            Ref = monitor(process, Worker),
            Identity = await_child(Worker, 100),
            ?assert(erm_dm_ops:process_alive(Identity)),
            case Stop of normal -> gen_server:stop(Server); kill -> exit(Server,kill) end,
            receive {'DOWN',Ref,process,Worker,_} -> ok after 2500 -> error(orphan_command) end,
            ?assertNot(erm_dm_ops:process_alive(Identity))
        after
            exit(Server,kill)
        end
    after unregister(hlwm_events) end.

await_child(_, 0) -> error(no_idle_child);
await_child(Pid, N) ->
    case process_info(Pid, links) of
        {links, [Port]} when is_port(Port) ->
            case erm_dm_ops:port_identity(Port) of
                undefined -> timer:sleep(5), await_child(Pid, N - 1);
                Id -> Id
            end;
        _ -> timer:sleep(5), await_child(Pid, N - 1)
    end.
