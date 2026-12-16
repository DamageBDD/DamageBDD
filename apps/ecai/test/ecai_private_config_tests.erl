-module(ecai_private_config_tests).
-include_lib("eunit/include/eunit.hrl").

empty_proplist_boot_test() ->
    with_config(fun(Dir) ->
        ok = application:set_env(ecai, private_corpora, []),
        ok = application:set_env(ecai, private_llm_destinations, []),
        {ok, Sup} = ecai_ingest_sup:start_link(Dir),
        try
            {ok, W} = ecai_ingest_sup:writer(Sup),
            ?assertMatch(#{record_count := 0}, ecai_ingest_writer:status(W)),
            ?assert(filelib:is_regular(ecai_wal:wal_path(Dir)))
        after
            ecai_ingest_sup:stop(Sup)
        end,
        ?assertThrow({ecai_private_error, forbidden},
            ecai_private_policy:resolve(<<"a">>, <<"alice">>, read)),
        ?assertThrow({ecai_private_error, llm_destination_unavailable},
            ecai_private_policy:destination(#{llm_destinations => [<<"local">>]}, <<"local">>))
    end).

populated_proplist_test() ->
    with_config(fun(Dir) ->
        Root = filename:join(Dir, "private"),
        Entry = [{base_dir, Root}, {owner, <<"alice">>}, {readers, [<<"bob">>]},
            {writers, []}, {llm_destinations, [<<"local">>]}],
        Options = [{host, "127.0.0.1"}, {port, 11434}],
        Dest = [{trust, local}, {options, Options}],
        ok = application:set_env(ecai, private_corpora, [{<<"a">>, Entry}]),
        ok = application:set_env(ecai, private_llm_destinations, [{<<"local">>, Dest}]),
        ?assertError(private_index_requires_authorized_api,
            ecai_wal:open(filename:join(Root, "child"))),
        ?assertNot(filelib:is_dir(Root)),
        ?assertEqual(ok, ecai_private_store:assert_public(Root ++ "-public")),
        C = ecai_private_policy:resolve(<<"a">>, <<"bob">>, read),
        ?assertEqual(Root, maps:get(base_dir, C)),
        ?assertThrow({ecai_private_error, forbidden},
            ecai_private_policy:resolve(<<"a">>, <<"bob">>, write)),
        ?assertEqual(#{trust => local, options => maps:from_list(Options)},
            ecai_private_policy:destination(C, <<"local">>)),
        ok = application:set_env(ecai, private_corpora, #{<<"a">> => maps:from_list(Entry)}),
        ?assertEqual(C, ecai_private_policy:resolve(<<"a">>, <<"bob">>, read))
    end).

malformed_policy_cannot_open_public_wal_test() ->
    with_config(fun(Dir) ->
        Entry = {<<"a">>, [{base_dir, Dir}]},
        lists:foreach(fun(Bad) ->
            ok = application:set_env(ecai, private_corpora, Bad),
            ?assertError({invalid_ecai_config, private_corpora}, ecai_wal:open(Dir)),
            ?assertNot(filelib:is_dir(filename:join(Dir, "wal")))
        end, [invalid, [bad], [Entry, Entry], [{<<"a">>, []}],
            [{<<"a">>, [{base_dir, Dir}, {base_dir, "/other"}]}]])
    end).

with_config(Fun) ->
    Previous = [{Key, application:get_env(ecai, Key)}
        || Key <- [private_corpora, private_llm_destinations]],
    Dir = ecai_step03_test_support:temp_dir(),
    try Fun(Dir)
    after
        lists:foreach(fun
            ({K, undefined}) -> application:unset_env(ecai, K);
            ({K, {ok, V}}) -> application:set_env(ecai, K, V)
        end, Previous),
        ecai_step03_test_support:cleanup(Dir)
    end.
