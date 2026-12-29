-module(ecai_learning_migration_tests).

-include_lib("eunit/include/eunit.hrl").

-define(STORE, ecai_learning_store).
-define(ID, {<<"finding">>, <<"v1">>}).
-define(LAST, 257).

automatic_migration_test_() ->
    [
        {"migrate a closed learning table", {timeout, 30, fun() -> migrate(clean) end}},
        {"migrate a dirty table without invoking DETS repair",
            {timeout, 30, fun() -> migrate(dirty) end}},
        {"reject corrupt input and retry from the original path",
            {timeout, 30, fun reject_and_retry/0}},
        {"kill the migrator before publication, then safely retry",
            {timeout, 30, fun interrupted_migration/0}},
        {"fresh store replays acknowledged writes across rollover and process death",
            {timeout, 30, fun fresh_store/0}}
    ].

with_root(Fun) ->
    ?assertEqual(undefined, whereis(?STORE)),
    Suffix = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Root = filename:absname(filename:join(
        os:getenv("TMPDIR", "/tmp"), "ecai-migration-" ++ Suffix)),
    ok = file:make_dir(Root),
    try
        ok = file:change_mode(Root, 8#700),
        Path = filename:join([Root, "dets", "codebase_learning.dets"]),
        ok = filelib:ensure_dir(Path),
        Fun(#{state_root => Root, segment_bytes => 4096}, Path)
    after
        ok = file:del_dir_r(Root)
    end.

with_store(Opts, Fun) ->
    {ok, _} = ?STORE:start_link(Opts),
    try Fun() after ok = ?STORE:stop() end.

write_legacy(Path, Rows) ->
    {ok, Tab} = dets:open_file(make_ref(), [{file, Path}, {type, set}]),
    try
        ok = dets:insert(Tab, Rows),
        ok = dets:sync(Tab)
    after
        ok = dets:close(Tab)
    end.

%% Reproduce v9 mark_dirty after a sync. The slot index and live buckets
%% remain intact but a normal open would first try to rebuild the table.
mark_dirty(Path) ->
    {ok, Fd} = file:open(Path, [raw, binary, read, write]),
    try
        {ok, <<FreeList:32, 16#abcdef:32, 1:32, 1:32, 9:32>>} = file:pread(Fd, 0, 20),
        ok = file:pwrite(Fd, 8, <<0:32>>),
        {ok, FreeList} = file:position(Fd, FreeList),
        ok = file:truncate(Fd),
        ok = file:sync(Fd)
    after
        ok = file:close(Fd)
    end,
    ?assertMatch({error, {needs_repair, _}},
        dets:open_file(make_ref(), [{file, Path}, {access, read}, {repair, false}])).

events() ->
    [#{seq => Seq, type => repair, id => ?ID, at => <<"2026-12-28T02:00:00Z">>,
       state => #{status => queued, attempt => Seq, persist_seq => Seq}}
     || Seq <- lists:seq(?LAST, 1, -1)].

legacy_rows(Analysis, Relation) ->
    Repair = #{status => queued, persist_seq => ?LAST, patch => <<"keep original">>},
    Incident = #{application => ecai, module => worker, persist_seq => ?LAST + 1,
                 observed_event => #{payload => <<"keep incident">>}},
    [
        {{analysis, ecai, worker}, Analysis},
        {{graph, ecai}, ecai_code_graph:build([Analysis])},
        {{relations, ecai}, [Relation]},
        {{relation_keys, ecai}, [ecai_relation:key(Relation)]},
        {{relation_benchmark, ecai}, #{sampled => 1, recovered_keys => [<<"k">>]}},
        {{module_knowledge, ecai, worker}, #{score => 5}},
        {{app_knowledge, ecai}, #{modules => 1}},
        {global_knowledge, #{epoch => 7}},
        {{repair, <<"finding">>, <<"v1">>}, Repair},
        {{log_incident, <<"alert">>}, Incident},
        {{release_change, <<"commit">>}, #{subject => <<"change">>}},
        {{release_baseline, <<"prod">>}, #{ref => <<"v1">>}},
        {{checkpoint, learner}, #{completed => 7, queue => [one, two]}},
        {{meta, event_seq}, ?LAST + 1},
        {{event, log_incident, <<"alert">>, ?LAST + 1},
            #{seq => ?LAST + 1, type => log_incident, id => <<"alert">>,
              at => <<"2026-12-28T02:00:01Z">>, state => #{persist_seq => ?LAST + 1}}}
        | [{{event, repair, ?ID, maps:get(seq, E)}, E} || E <- events()]
    ].

migrate(Mode) ->
    with_root(fun(Opts, Path) ->
        %% A single analysis exceeds the test rollover size even after compression.
        Analysis = #{module => worker, source => crypto:strong_rand_bytes(12288)},
        {ok, Relation} = ecai_relation:new({module, worker}, calls, {module, other}),
        Rows = legacy_rows(Analysis, Relation),
        write_legacy(Path, Rows),
        case Mode of dirty -> mark_dirty(Path); clean -> ok end,
        ok = file:change_mode(Path, 8#400),
        {ok, Original} = file:read_file(Path),
        Before = proplists:get_value({repair, <<"finding">>, <<"v1">>}, Rows),
        {New, History, IndexSize} = with_store(Opts, fun() ->
            #{storage := segmented, segments := Segments, event_seq := Seq} = ?STORE:status(),
            ?assert(Segments > 1),
            ?assertEqual(?LAST + 1, Seq),
            check_collections(Analysis, Relation, Rows),
            ?assertEqual({ok, Before}, ?STORE:get_repair(<<"finding">>, <<"v1">>)),
            ?assertEqual(events(), ?STORE:events(repair, ?ID, 1000)),
            ?assertEqual(lists:sublist(events(), 100), ?STORE:events(repair, ?ID)),
            ?assertEqual({ok, #{completed => 7, queue => [one, two]}},
                ?STORE:get_checkpoint(learner)),
            ok = ?STORE:delete_checkpoint(learner),
            {ok, Updated} = ?STORE:compare_and_put_repair(
                <<"finding">>, <<"v1">>, Before, #{status => verified}),
            ?assertEqual(?LAST + 2, maps:get(persist_seq, Updated)),
            [Head | Tail] = All = ?STORE:events(repair, ?ID, 1000),
            ?assertEqual(?LAST + 2, maps:get(seq, Head)),
            ?assertEqual(events(), Tail),
            {Updated, All, maps:get(index_entries, ?STORE:status())}
        end),
        %% The retained old file must never roll back current state on restart.
        lists:foreach(fun(_) ->
            with_store(Opts, fun() ->
                check_collections(Analysis, Relation, Rows),
                ?assertEqual({ok, New}, ?STORE:get_repair(<<"finding">>, <<"v1">>)),
                ?assertEqual({error, conflict}, ?STORE:compare_and_put_repair(
                    <<"finding">>, <<"v1">>, Before, #{status => stale})),
                ?assertEqual(History, ?STORE:events(repair, ?ID, 1000)),
                ?assertEqual(not_found, ?STORE:get_checkpoint(learner)),
                ?assertEqual(#{}, maps:get(runtime_checkpoints, ?STORE:snapshot_data())),
                ?assertEqual(IndexSize, maps:get(index_entries, ?STORE:status())),
                ?assertEqual(?LAST + 2, maps:get(event_seq, ?STORE:status()))
            end)
        end, [first, second]),
        ?assertEqual({ok, Original}, file:read_file(Path)),
        ?assertNot(filelib:is_file(Path ++ ".TMP"))
    end).

check_collections(Analysis, Relation, Rows) ->
    ?assertEqual({ok, Analysis}, ?STORE:get_analysis(ecai, worker)),
    ?assertEqual([Analysis], ?STORE:analyses(ecai)),
    ?assertEqual({ok, ecai_code_graph:build([Analysis])}, ?STORE:get_graph(ecai)),
    ?assertEqual({ok, [Relation]}, ?STORE:get_relations(ecai)),
    ?assertEqual({ok, [ecai_relation:key(Relation)]}, ?STORE:relation_keys(ecai)),
    ?assertEqual({ok, #{sampled => 1, recovered_keys => [<<"k">>]}},
        ?STORE:get_relation_benchmark(ecai)),
    ?assertEqual([#{score => 5}], ?STORE:module_knowledge(ecai)),
    ?assertEqual({ok, #{modules => 1}}, ?STORE:get_app_knowledge(ecai)),
    ?assertEqual({ok, #{epoch => 7}}, ?STORE:get_global_knowledge()),
    ?assertEqual(1, length(?STORE:repairs(<<"finding">>))),
    Incident = proplists:get_value({log_incident, <<"alert">>}, Rows),
    ?assertEqual({ok, Incident}, ?STORE:get_log_incident(<<"alert">>)),
    ?assertEqual([Incident#{fingerprint => <<"alert">>}], ?STORE:log_incidents(ecai, worker)),
    Event = proplists:get_value({event, log_incident, <<"alert">>, ?LAST + 1}, Rows),
    ?assertEqual([Event], ?STORE:events(log_incident, <<"alert">>)),
    ?assertEqual([#{subject => <<"change">>, commit => <<"commit">>}], ?STORE:release_changes()),
    ?assertEqual(#{<<"prod">> => #{ref => <<"v1">>}}, ?STORE:release_baselines()),
    #{analyses := [Thin], repairs := [Repair], log_incidents := [Alert],
      relation_sets := #{ecai := #{count := 1}}, release_memory := #{change_count := 1}}
        = ?STORE:snapshot_data(),
    ?assertNot(maps:is_key(source, Thin)),
    ?assertNot(maps:is_key(patch, Repair)),
    ?assertNot(maps:is_key(observed_event, Alert)).

%% Start unlinked so an expected init failure cannot kill the test.
expect_init_error(Opts) ->
    case gen_server:start(?STORE, Opts, []) of
        {error, _} -> ok;
        {ok, Pid} ->
            ok = gen_server:stop(Pid),
            error(accepted_invalid_legacy_input)
    end.

reject_and_retry() ->
    with_root(fun(Opts, Path) ->
        write_legacy(Path, [{{meta, event_seq}, 1}, {global_knowledge, #{old => true}}]),
        {ok, Original} = file:read_file(Path),
        expect_init_error(Opts),
        ?assertEqual({ok, Original}, file:read_file(Path)),
        ok = file:write_file(Path, <<"not a DETS table">>),
        expect_init_error(Opts),
        ?assertEqual({ok, <<"not a DETS table">>}, file:read_file(Path)),
        ok = file:delete(Path),
        write_legacy(Path, [{global_knowledge, #{epoch => 1}}]),
        with_store(Opts, fun() ->
            ?assertEqual({ok, #{epoch => 1}}, ?STORE:get_global_knowledge()),
            ?assertEqual(0, maps:get(event_seq, ?STORE:status()))
        end)
    end).

kill_store(Pid) ->
    M = erlang:monitor(process, Pid),
    exit(Pid, kill),
    receive {'DOWN', M, process, Pid, killed} -> ok
    after 5000 -> error(store_did_not_exit)
    end.

interrupted_migration() ->
    with_root(fun(Opts, Path) ->
        Analysis = #{module => worker, source => crypto:strong_rand_bytes(12288)},
        {ok, Relation} = ecai_relation:new(worker, calls, other),
        Rows = legacy_rows(Analysis, Relation),
        write_legacy(Path, Rows),
        {ok, Original} = file:read_file(Path),
        Parent = self(),
        Hook = fun(before_publish) ->
            Parent ! {ready, self()},
            receive resume -> ok after 10000 -> error(migration_test_timeout) end
        end,
        {Caller, Ref} = spawn_monitor(fun() ->
            gen_server:start({local, ?STORE}, ?STORE, Opts#{migration_hook => Hook}, [])
        end),
        receive
            {ready, Pid} ->
                ?assertEqual(Pid, whereis(?STORE)),
                kill_store(Pid),
                receive {'DOWN', Ref, process, Caller, _} -> ok
                after 5000 -> error(migration_caller_stuck)
                end;
            {'DOWN', Ref, process, Caller, Why} ->
                error({migration_did_not_reach_publication, Why})
        after 10000 -> error(migration_never_staged)
        end,
        ?assertEqual({ok, Original}, file:read_file(Path)),
        with_store(Opts, fun() ->
            check_collections(Analysis, Relation, Rows),
            ?assertEqual(events(), ?STORE:events(repair, ?ID, 1000)),
            ?assertEqual(?LAST + 1, maps:get(event_seq, ?STORE:status()))
        end),
        ?assertEqual({ok, Original}, file:read_file(Path))
    end).

fresh_store() ->
    with_root(fun(Opts, _Path) ->
        {ok, R} = ecai_relation:new(worker, calls, target),
        {ok, Pid} = ?STORE:start_link(Opts),
        unlink(Pid),
        Source = crypto:strong_rand_bytes(12288),
        Expected = try
            ok = ?STORE:put_analysis(ecai, worker, #{source => Source}),
            ok = ?STORE:put_relations(ecai, [R, R]),
            lists:foreach(fun(I) ->
                ok = ?STORE:put_repair(<<"finding">>, <<"v1">>,
                    #{attempt => I, patch => crypto:strong_rand_bytes(1200)})
            end, lists:seq(1, 16)),
            ?assert(maps:get(segments, ?STORE:status()) > 1),
            ?STORE:get_repair(<<"finding">>, <<"v1">>)
        after
            %% Bypass terminate/2. Each successful call must already be durable.
            kill_store(Pid)
        end,
        with_store(Opts, fun() ->
            ?assertEqual({ok, #{source => Source}}, ?STORE:get_analysis(ecai, worker)),
            ?assertEqual(Expected, ?STORE:get_repair(<<"finding">>, <<"v1">>)),
            ?assertEqual({ok, [R]}, ?STORE:get_relations(ecai)),
            ?assertEqual({ok, [ecai_relation:key(R)]}, ?STORE:relation_keys(ecai)),
            ?assertEqual(lists:seq(16, 1, -1), [maps:get(seq, E) || E <- ?STORE:events(repair, ?ID)]),
            ?assertEqual(1, length(?STORE:repairs()))
        end)
    end).
