%% SPDX-License-Identifier: Apache-2.0
%% Opt-in. Needs about 2.2 GiB free on the filesystem backing TMPDIR.
-module(ecai_learning_capacity_tests).
-include_lib("eunit/include/eunit.hrl").

near_limit_test_() ->
    case os:getenv("ECAI_LARGE_STORE_TEST") of
        "1" -> {timeout, 900, fun near_limit/0};
        _ -> []
    end.

near_limit() ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"),
        "ecai-capacity-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Root),
    try
        File = filename:join([Root, "dets", "codebase_learning.dets"]),
        ok = filelib:ensure_dir(File),
        %% Distinct slots ensure 2,000 separate 1 MiB allocator blocks.
        Map = maps:from_list([{erlang:phash2({analysis, ecai, I}, 16384), I}
                              || I <- lists:seq(1, 4000)]),
        Keys = lists:sublist(maps:values(Map), 2000),
        {ok, Tab} = dets:open_file(make_ref(), [{file, File}, {min_no_slots, 16384}]),
        try
            lists:foreach(fun(I) ->
                ok = dets:insert(Tab, {{analysis, ecai, I}, value(I)}),
                ok = dets:sync(Tab)
            end, Keys)
        after ok = dets:close(Tab) end,
        %% Same on-disk state as an interrupted write just after mark_dirty.
        {ok, F} = file:open(File, [raw, binary, read, write]),
        try
            {ok, <<End:32, 16#abcdef:32>>} = file:pread(F, 0, 8),
            ok = file:pwrite(F, 8, <<0:32>>),
            {ok, End} = file:position(F, End),
            ok = file:truncate(F),
            ok = file:sync(F)
        after ok = file:close(F) end,
        Bytes = filelib:file_size(File),
        ?assert(Bytes > 2097000000),
        ?assertMatch({error, {needs_repair, _}},
            dets:open_file(make_ref(), [{file, File}, {access, read}, {repair, false}])),
        {ok, _} = ecai_learning_store:start_link(#{state_root => Root, segment_bytes => 1048576}),
        try
            #{migration := #{closed := false, rows := 2000}, segments := Count} =
                ecai_learning_store:status(),
            ?assert(Count > 1),
            lists:foreach(fun(I) ->
                {ok, Actual} = ecai_learning_store:get_analysis(ecai, I),
                ?assert(value(I) =:= Actual)
            end, Keys),
            ok = ecai_learning_store:put_log_incident(<<"capacity">>, #{status => learned})
        after ok = ecai_learning_store:stop() end,
        ?assertEqual(Bytes, filelib:file_size(File)),
        ?assertNot(filelib:is_file(File ++ ".TMP")),
        {ok, _} = ecai_learning_store:start_link(#{state_root => Root}),
        try
            ?assertMatch([#{seq := 1}], ecai_learning_store:events(log_incident, <<"capacity">>)),
            ?assertMatch(#{segments := Count2, segment_bytes := 1048576} when Count2 > 1,
                         ecai_learning_store:status())
        after ok = ecai_learning_store:stop() end
    after file:del_dir_r(Root) end.

value(I) ->
    #{module => I, source => binary:copy(<<"sample text for a near-limit fixture\n">>, 28300)}.

%% The previous check exercises the source allocator limit. This one keeps
%% high-entropy payloads so the committed target really crosses 2 GiB.
past_dets_limit_test_() ->
    case os:getenv("ECAI_LARGE_STORE_TEST") of
        "1" -> {timeout, 900, fun past_dets_limit/0};
        _ -> []
    end.

past_dets_limit() ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"),
        "ecai-over-2g-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Root),
    try
        Options = #{state_root => Root},
        {ok, _} = ecai_learning_store:start_link(Options),
        Bytes = crypto:strong_rand_bytes(8 * 1024 * 1024),
        try
            lists:foreach(fun(I) ->
                ok = ecai_learning_store:put_log_incident(integer_to_binary(I),
                    #{level => warning, observed_event => Bytes, ordinal => I})
            end, lists:seq(1, 256)),
            #{segments := Segments, table_info := Stats} = ecai_learning_store:status(),
            ?assert(Segments >= 17),
            ?assert(proplists:get_value(file_size, Stats) > (1 bsl 31))
        after ok = ecai_learning_store:stop() end,
        {ok, _} = ecai_learning_store:start_link(Options),
        try
            lists:foreach(fun(I) ->
                Key = integer_to_binary(I),
                {ok, Incident} = ecai_learning_store:get_log_incident(Key),
                ?assert(maps:get(observed_event, Incident) =:= Bytes),
                ?assertEqual(I, maps:get(ordinal, Incident)),
                ?assertMatch([#{seq := I}], ecai_learning_store:events(log_incident, Key))
            end, [1, 16, 17, 128, 255, 256]),
            ok = ecai_learning_store:put_repair(<<"next">>, <<"v1">>, #{status => queued}),
            ?assertMatch(#{event_seq := 257}, ecai_learning_store:status())
        after ok = ecai_learning_store:stop() end
    after file:del_dir_r(Root) end.
