%% Apache-2.0. Synthetic cache samples and isolated local maker files only.
-module(damage_billing_tests).
-include_lib("eunit/include/eunit.hrl").

-define(DAMAGE, <<"DAMAGEUSDT">>).
-define(BTC, <<"BTCUSDT">>).
-define(RATE, billing_sats_per_damage).
-define(TABLE, price_feed_observations).

isolated(Test) ->
    ?assertEqual(undefined, whereis(price_feed)),
    ?assertEqual(undefined, ets:whereis(?TABLE)),
    Old = [{K, application:get_env(damage, K)} || K <- [mm_state_dir, ?RATE]],
    Dir = filename:join("/tmp", "billing-" ++
        binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Dir),
    try
        ok = file:change_mode(Dir, 8#700),
        ok = application:set_env(damage, mm_state_dir, Dir),
        ok = application:unset_env(damage, ?RATE),
        Test()
    after
        lists:foreach(fun
            ({K, undefined}) -> application:unset_env(damage, K);
            ({K, {ok, V}}) -> application:set_env(damage, K, V)
        end, Old),
        ok = file:del_dir_r(Dir)
    end.

%% Own the same protected ETS proof row as the real process. The actual
%% price_feed quote paths still check its owner, timestamp and maker state.
with_feed(Test) ->
    {Pid, Ref} = spawn_monitor(fun() -> serve({error, not_ready}) end),
    try
        true = register(price_feed, Pid),
        Test(erlang:system_time(millisecond))
    after
        exit(Pid, kill),
        receive {'DOWN', Ref, process, Pid, _} -> ok end
    end.

serve(Prices) ->
    receive
        {'$gen_call', From, {set, Reply, no_storage}} ->
            gen_server:reply(From, ok),
            serve(Reply);
        {'$gen_call', From, {set, Reply, Proof}} ->
            case ets:whereis(?TABLE) of
                undefined -> ets:new(?TABLE, [named_table, protected, set]);
                _ -> ok
            end,
            true = ets:insert(?TABLE, {billing_proof, Proof}),
            gen_server:reply(From, ok),
            serve(Reply);
        {'$gen_call', From, get_prices} ->
            gen_server:reply(From, Prices),
            serve(Prices)
    end.

sample(Time) ->
    #{btc_usdt => 100000.0, damage_usdt => 0.1006, updated_ms => Time}.

cache(Reply, Proof) ->
    ok = gen_server:call(price_feed, {set, Reply, Proof}).

assert_rejected() ->
    ?assertMatch({error, _}, price_feed:damage_to_sats_quote(2, 60000)),
    ?assertMatch({error, _}, price_feed:execution_quote(2, 1)),
    ?assertMatch({error, _}, price_feed:damage_to_sats(2)),
    ?assertMatch({error, _}, price_feed:sats_to_damage(201)).

assert_spot() ->
    ?assertMatch({ok, #{source := <<"coinstore">>, price_side := <<"ask">>, sats := 202}},
        price_feed:damage_to_sats_quote(2, 60000)),
    ?assertMatch({ok, #{sats := 201}}, price_feed:execution_quote(2, 1)),
    ?assertEqual(201, price_feed:damage_to_sats(<<"2.0">>)),
    ?assertEqual(0.1006, ecai_mm_feed:reference(100000.0)),
    ?assertEqual(2, price_feed:sats_to_damage(201)).

fixed_tariff_rounding_test() -> isolated(fun() ->
    %% A live maker cannot influence the operator tariff, even without a feed.
    ok = damage_mm_config:save(?DAMAGE, #{enabled => true, expected_uid => <<"test">>}),
    ok = application:set_env(damage, ?RATE, <<"2.2500">>),
    ?assertMatch(#{source := operator_tariff, isolated := true, sats_per_damage := <<"2.25">>},
        price_feed:billing_status()),
    ?assertMatch({ok, #{source := <<"operator_tariff">>, price_side := <<"fixed">>,
        sats_per_damage := <<"2.25">>, sats := 3}}, price_feed:damage_to_sats_quote(1, 60000)),
    ?assertMatch({ok, #{sats := 2}}, price_feed:execution_quote(1, 0)),
    ?assertMatch({ok, #{sats := 5}}, price_feed:execution_quote(2, 0)),
    ?assertMatch({ok, #{sats := 9}}, price_feed:execution_quote(1, 9)),
    ?assertEqual(null, ecai_mm_feed:reference(100000.0)),
    ?assertEqual(5, price_feed:damage_to_sats(<<"2">>)),
    ?assertEqual(4, price_feed:sats_to_damage(9)),
    ok = application:set_env(damage, ?RATE, 2),
    ?assertEqual(3, price_feed:sats_to_damage(5)),
    ?assertMatch({ok, #{sats := 1}}, price_feed:damage_to_sats_quote(1.0e-8, 60000)),
    ok = application:set_env(damage, ?RATE, 100),
    ?assertEqual({error, below_one_damage}, price_feed:sats_to_damage(1)),
    %% The last digit pushes the ceil across a sat boundary without floats.
    ok = application:set_env(damage, ?RATE, <<"0.100000000000000001">>),
    ?assertMatch({ok, #{sats := 2}}, price_feed:damage_to_sats_quote(10, 60000)),
    ?assertEqual(1, price_feed:damage_to_sats(10)),
    ?assertMatch({error, _}, price_feed:sats_to_damage(0)),
    ?assertMatch({error, _}, price_feed:damage_to_sats(-1))
end).

invalid_tariff_never_falls_back_test() -> isolated(fun() ->
    with_feed(fun(T) ->
        cache({ok, sample(T)}, none),
        assert_spot(),
        lists:foreach(fun(Rate) ->
            ok = application:set_env(damage, ?RATE, Rate),
            ?assertEqual({error, invalid_billing_tariff}, damage_billing:source()),
            assert_rejected()
        end, [0, -1, 1.5, <<"0">>, <<"bad">>, <<"0.0000000000000000001">>, 100000001])
    end)
end).

standalone_sample_validation_test() -> isolated(fun() ->
    ?assertEqual(standalone, damage_billing:stamp()),
    assert_rejected(),
    with_feed(fun(T) ->
        lists:foreach(fun(Reply) ->
            cache(Reply, none),
            assert_rejected()
        end, [{error, not_ready}, unexpected, {ok, #{}},
              {ok, (sample(T))#{btc_usdt => 0.0}},
              {ok, (sample(T))#{damage_usdt => -0.5}},
              {ok, sample(T + 60000)}, {ok, sample(T - 1200001)}]),
        lists:foreach(fun(Proof) ->
            cache({ok, sample(T)}, Proof),
            assert_rejected()
        end, [changed, {T, blocked}, {T, <<"old maker hash">>}, {T - 1, standalone}]),
        cache({ok, sample(T)}, {T, standalone}),
        assert_spot(),
        ?assertEqual({error, below_one_damage}, price_feed:sats_to_damage(1)),
        cache({ok, sample(T)}, none),
        assert_spot(),
        %% A pending cleanup alone rules out standalone operation.
        ok = damage_mm_disk:write(damage_mm_disk:path(?DAMAGE, takeover_pending), #{}),
        ?assertMatch(#{maker_blockers := #{?DAMAGE := [cleanup_pending]}},
                     price_feed:billing_status()),
        ?assertEqual(blocked, damage_billing:stamp()),
        assert_rejected()
    end)
end).

both_symbols_are_checked_without_disclosing_private_state_test() -> isolated(fun() ->
    ok=damage_mm_config:save(?DAMAGE,#{enabled=>false}),
    BTCC=#{enabled=>true,expected_uid=><<"PRIVATE">>},
    ok=damage_mm_config:save(?BTC,BTCC),
    Path=damage_mm_disk:path(?BTC,journal),
    J=damage_mm_cycle:journal(Path,BTCC),
    Id=damage_mm_plan:new_id(?BTC),
    Order=#{client_id=>Id,symbol=>?BTC,side=><<"SELL">>,status=>unknown,filled=>0,quantity=>1},
    Entry=#{original_intent=>Order,hold=>1,exchange_uid=><<"PRIVATE">>,outcome=>unknown,
            decision=>operator_accepted_unknown_outcome},
    ok=damage_mm_disk:write(Path,J#{version=>2,operator_quarantines=>#{Id=>Entry}}),
    {ok,Before}=file:read_file(Path),
    #{source:=unavailable,maker_blockers:=Blocked}=Status=price_feed:billing_status(),
    ?assertEqual(#{?BTC=>[worker_enabled,quarantine_present]},Blocked),
    ?assertEqual(blocked,damage_billing:stamp()),
    ?assertEqual(nomatch,binary:match(term_to_binary(Status),[<<"PRIVATE">>,Id])),
    ?assertEqual({ok,Before},file:read_file(Path)),
    ok=damage_mm_disk:write(damage_mm_disk:path(?DAMAGE,journal),J#{trial_open=>true}),
    ok=file:write_file(Path,<<"corrupt file">>),
    ?assertMatch(#{maker_blockers:=#{?DAMAGE:=[trial_open],?BTC:=[corrupt_state]}},
                 price_feed:billing_status())
end).

previous_clean_hash_is_preserved_test() -> isolated(fun() ->
    ok=damage_mm_config:save(?DAMAGE,#{enabled=>false}),
    C=damage_mm_config:load(?DAMAGE),
    J=damage_mm_cycle:journal(damage_mm_disk:path(?DAMAGE,journal),C),
    Expected=crypto:hash(sha256,term_to_binary([{C,J},absent],[deterministic])),
    ?assertEqual(Expected,damage_billing:stamp()),
    ?assertMatch(#{source:=coinstore_ask},price_feed:billing_status())
end).

live_or_pending_blocks_spot_test() -> isolated(fun() ->
    with_feed(fun(T) ->
        cache({ok, sample(T)}, none),
        lists:foreach(fun(Symbol) ->
            ok = damage_mm_config:save(Symbol, #{enabled => true, expected_uid => <<"test">>}),
            ?assertEqual(blocked, damage_billing:stamp()),
            assert_rejected(),
            ok = damage_mm_config:save(Symbol, #{enabled => false})
        end, [?DAMAGE, ?BTC]),
        Path = damage_mm_disk:path(?DAMAGE, journal),
        J = damage_mm_cycle:journal(Path, damage_mm_config:load(?DAMAGE)),
        lists:foreach(fun(Pending) ->
            ok = damage_mm_disk:write(Path, Pending),
            ?assertEqual(blocked, damage_billing:stamp()),
            assert_rejected()
        end, [J#{trial_open => true}, J#{orders => #{<<"intent">> => #{}}}])
    end)
end).

foreign_cache_owner_test() -> isolated(fun() ->
    ok = damage_mm_config:save(?DAMAGE, #{enabled => false}),
    with_feed(fun(T) ->
        cache({ok, sample(T)}, no_storage),
        ?TABLE = ets:new(?TABLE, [named_table, protected, set]),
        try
            true = ets:insert(?TABLE, {billing_proof, {T, damage_billing:stamp()}}),
            assert_rejected()
        after
            ets:delete(?TABLE)
        end
    end)
end).

paused_requires_matching_proof_test() -> isolated(fun() ->
    ok = damage_mm_config:save(?DAMAGE, #{enabled => false}),
    Path = damage_mm_disk:path(?DAMAGE, journal),
    J = damage_mm_cycle:journal(Path, damage_mm_config:load(?DAMAGE)),
    ok = damage_mm_disk:write(Path, J),
    Hash = damage_billing:stamp(),
    ?assert(is_binary(Hash)),
    with_feed(fun(T) ->
        lists:foreach(fun(Proof) ->
            cache({ok, sample(T)}, Proof),
            ?assertEqual({error, clean_price_refresh_required}, price_feed:sats_to_damage(201)),
            assert_rejected()
        end, [none, {T, blocked}, {T, standalone}, {T - 1, Hash}]),
        cache({ok, sample(T)}, {T, Hash}),
        assert_spot(),
        ok = damage_mm_disk:write(Path, J#{last_quote_ms => T}),
        ?assertEqual({error, clean_price_refresh_required}, price_feed:sats_to_damage(201)),
        assert_rejected(),
        cache({ok, sample(T)}, {T, damage_billing:stamp()}),
        assert_spot(),
        ok = damage_mm_config:save(?BTC, #{enabled => false, levels => 2}),
        assert_rejected(),
        ok = file:write_file(Path, <<"corrupt journal">>),
        ?assertEqual(blocked, damage_billing:stamp()),
        assert_rejected()
    end)
end).
