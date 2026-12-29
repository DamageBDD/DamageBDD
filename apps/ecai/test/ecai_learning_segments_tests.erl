%% SPDX-License-Identifier: Apache-2.0
-module(ecai_learning_segments_tests).
-include_lib("eunit/include/eunit.hrl").

-define(DB, ecai_learning_segments).
-define(STORE, ecai_learning_store).

with_root(F) ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"), "learning-segment-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Root),
    Path = filename:join([Root, "dets", "codebase_learning.dets"]),
    try
        ok = filelib:ensure_dir(Path),
        F(Path, #{state_root => Root, segment_bytes => 4096})
    after file:del_dir_r(Root) end.

with_db(Path, Opts, Fun) ->
    {ok, Db} = ?DB:open(Path, Opts),
    try Fun(Db) after ?DB:close(Db) end.

legacy(Path, Rows) ->
    {ok, T} = dets:open_file(make_ref(), [{file, Path}, {type, set}]),
    try ok = dets:insert(T, Rows) after ok = dets:close(T) end.

%% Simulate an interrupted commit after all bytes reached disk but before
%% HEAD was replaced. The old revision and history must remain inseparable.
interrupted_transition_test() ->
    with_root(fun(Path, Opts) ->
        {ok, Pid} = gen_server:start({local, ?STORE}, ?STORE, Opts, []),
        Ref = monitor(process, Pid),
        ok = ?STORE:put_repair(<<"a">>, <<"v">>, #{status => queued}),
        {ok, Before} = ?STORE:get_repair(<<"a">>, <<"v">>),
        #{file := Dir, table_info := Info} = ?STORE:status(),
        Pending = filename:join(Dir, "HEAD.new"),
        ok = file:write_file(Pending, <<"incomplete">>),
        ?assertMatch({error, _}, ?STORE:compare_and_put_repair(<<"a">>, <<"v">>,
            Before, #{status => lost, patch => crypto:strong_rand_bytes(14000)})),
        receive {'DOWN', Ref, process, Pid, {learning_commit_failed, _}} -> ok
        after 3000 -> error(owner_not_stopped) end,
        ?assert(length(filelib:wildcard(filename:join(Dir, "*.seg"))) > 2),
        {ok, _} = ?STORE:start_link(Opts),
        try
            ?assertEqual({ok, Before}, ?STORE:get_repair(<<"a">>, <<"v">>)),
            ?assertEqual(Info, maps:get(table_info, ?STORE:status())),
            ?assertNot(filelib:is_file(Pending)),
            ?assertEqual(1, length(filelib:wildcard(filename:join(Dir, "*.seg")))),
            ?assertMatch({ok, #{persist_seq := 2}},
                ?STORE:compare_and_put_repair(<<"a">>, <<"v">>, Before, #{status => ready})),
            ?assertMatch([#{seq := 2}, #{seq := 1}],
                ?STORE:events(repair, {<<"a">>, <<"v">>})),
            ?assertNot(filelib:is_file(Path))
        after ok = ?STORE:stop() end
    end).

%% The old DETS file can still exist. Damage to any committed segment or
%% manifest must not silently start an empty store or re-import old state.
damaged_commit_test() ->
    with_root(fun(Path, Opts) ->
        legacy(Path, [{{opaque, 1}, #{nested => [ok, 1, 2, 3]}}]),
        {ok, Original} = file:read_file(Path),
        Big = crypto:strong_rand_bytes(20000),
        Dir = with_db(Path, Opts, fun(D) ->
            {ok, Next} = ?DB:commit(D, [{put, latest, Big}, {put, key2, <<"2">>}]),
            #{file := Root, segments := N} = ?DB:status(Next),
            ?assert(N > 4),
            ?assert(lists:all(fun(P) -> filelib:file_size(P) =< 4096 end,
                filelib:wildcard(filename:join(Root, "*.seg")))),
            Root
        end),
        lists:foreach(fun(Name) ->
            P = filename:join(Dir, Name),
            {ok, <<B, Rest/binary>> = Contents} = file:read_file(P),
            Bad = <<(B bxor 1), Rest/binary>>,
            ok = file:write_file(P, Bad),
            ?assertMatch({error, _}, ?DB:open(Path, Opts)),
            ?assertEqual({ok, Bad}, file:read_file(P)),
            ok = file:delete(P),
            ?assertMatch({error, _}, ?DB:open(Path, Opts)),
            ok = file:write_file(P, Contents)
        end, ["HEAD", "0.seg", "1.seg", "4.seg"]),
        ok = file:rename(Dir, Dir ++ ".away"),
        ?assertEqual({error, missing_segment_directory}, ?DB:open(Path, Opts)),
        ok = file:rename(Dir ++ ".away", Dir),
        with_db(Path, Opts#{segment_bytes => 8192}, fun(D) ->
            ?assertMatch(#{segment_bytes := 4096}, ?DB:status(D)),
            ?assertEqual([{latest, Big}], ?DB:lookup(D, latest)),
            ?assertMatch([{{opaque, 1}, #{nested := [ok, 1, 2, 3]}}], ?DB:lookup(D, {opaque, 1}))
        end),
        ?assertEqual({ok, Original}, file:read_file(Path))
    end).

changed_source_test() ->
    with_root(fun(Path, Opts) ->
        legacy(Path, [{global_knowledge, #{version => 1}}]),
        Hook = fun(before_publish) ->
            legacy(Path, [{global_knowledge, #{version => 2}}])
        end,
        ?assertEqual({error, legacy_changed}, ?DB:open(Path, Opts#{migration_hook => Hook})),
        with_db(Path, Opts, fun(Tab) ->
            ?assertEqual([{global_knowledge, #{version => 2}}], ?DB:lookup(Tab, global_knowledge))
        end)
    end).

writer_exclusion_test_() ->
    {timeout, 10, fun() ->
        with_root(fun(Path, Opts) ->
            with_db(Path, Opts, fun(Db) ->
                ?assertEqual({error, learning_store_locked}, ?DB:open(Path, Opts)),
                ?assertMatch({ok, _}, ?DB:commit(Db, [{put, active, true}]))
            end),
            with_db(Path, Opts, fun(Db) ->
                ?assertEqual([{active, true}], ?DB:lookup(Db, active))
            end)
        end)
    end}.

invalid_history_test() ->
    Cases = [
        [{{meta, event_seq}, 2}, {{event, repair, a, 2}, #{seq => 2}}],
        [{{meta, event_seq}, 2}, {{event, repair, a, 1}, #{}}, {{event, repair, b, 1}, #{}}],
        [{{meta, event_seq}, 1}, {{event, repair, a, 1}, #{seq => 2}}],
        [{{meta, event_seq}, 0}, {{repair, a, b}, #{persist_seq => 1}}],
        [{{event, repair, a, 1}, #{seq => 1}}]
    ],
    [with_root(fun(Path, Opts) ->
        legacy(Path, Rows),
        {ok, Input} = file:read_file(Path),
        ?assertMatch({error, {legacy_migration, _}}, ?DB:open(Path, Opts)),
        ?assertEqual({ok, Input}, file:read_file(Path))
    end) || Rows <- Cases],
    ok.
