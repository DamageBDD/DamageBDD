-module(damage_l402_execution_quote_tests).
-include_lib("eunit/include/eunit.hrl").

%% The stub feed has no maker proof. Exercise the standalone spot path in
%% a private directory, independent of the operator's journal and tariff.
with_spot(Test) ->
    ?assertEqual(undefined, whereis(price_feed)),
    Saved = [{K, application:get_env(damage, K)} || K <- [mm_state_dir, billing_sats_per_damage]],
    Dir = filename:join("/tmp", "l402-quote-" ++
        binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok = file:make_dir(Dir),
    try
        ok = file:change_mode(Dir, 8#700),
        ok = application:set_env(damage, mm_state_dir, Dir),
        ok = application:unset_env(damage, billing_sats_per_damage),
        ?assertEqual(standalone, damage_billing:stamp()),
        Test()
    after
        lists:foreach(fun
            ({K, undefined}) -> application:unset_env(damage, K);
            ({K, {ok, V}}) -> application:set_env(damage, K, V)
        end, Saved),
        ok = file:del_dir_r(Dir)
    end.

%% A local process answers only get_prices. No exchange, wallet or node RPC.
nearest_sat_and_provenance_test() -> with_spot(fun() ->
    Timestamp = erlang:system_time(millisecond),
    with_feed(snapshot(0.1006, Timestamp), fun() ->
        {ok, Quote} = price_feed:execution_quote(2, 1),
        ?assertMatch(#{
            sats := 201, damage_amount := 2, source := <<"coinstore">>,
            btc_usdt := 100000.0, damage_usdt := 0.1006, price_side := <<"ask">>,
            damage_rounding := <<"up_to_whole_damage">>, sats_rounding := <<"nearest_sat">>,
            price_updated_ms := Timestamp, minimum_sats := 1, max_age_ms := 1200000
        }, Quote),
        ?assertEqual(maps:get(quoted_at_ms, Quote) - Timestamp, maps:get(price_age_ms, Quote)),
        ?assertMatch({ok, #{sats := 250}}, price_feed:execution_quote(2, 250)),
        %% Other existing strict quote consumers retain upward sat rounding.
        ?assertMatch({ok, #{sats := 202}}, price_feed:damage_to_sats_quote(2, 60000))
    end)
end).

pending_maker_cleanup_blocks_execution_quote_test() -> with_spot(fun() ->
    with_feed(snapshot(0.1006, erlang:system_time(millisecond)), fun() ->
        Path = damage_mm_disk:path(<<"DAMAGEUSDT">>, takeover_pending),
        ok = damage_mm_disk:write(Path, #{}),
        ?assertEqual({error, maker_state_unavailable_or_live}, price_feed:execution_quote(2, 1))
    end)
end).

unusable_prices_have_no_quote_test() -> with_spot(fun() ->
    Now = erlang:system_time(millisecond),
    with_feed(snapshot(0.1, Now - 1200001), fun() ->
        ?assertMatch({error, {stale_price_feed, _}}, price_feed:execution_quote(2, 1))
    end),
    with_feed(snapshot(0.0, Now), fun() ->
        ?assertMatch({error, {invalid_price_feed, _}}, price_feed:execution_quote(2, 1))
    end),
    with_feed({error, not_ready}, fun() ->
        ?assertEqual({error, not_ready}, price_feed:execution_quote(2, 1))
    end),
    ?assertMatch({error, {price_feed_unavailable, _}}, price_feed:execution_quote(2, 1))
end).

payment_survives_missing_price_process_test() -> with_spot(fun() ->
    %% Own private fixture tables in this isolated test VM.
    Tables = [damage_l402_tokens, damage_l402_by_hash, damage_l402_by_inv],
    [?assertEqual(undefined, ets:info(T)) || T <- Tables],
    [ets:new(T, [named_table, public, set]) || T <- Tables],
    try
        Hash = binary:copy(<<"ab">>, 32),
        Mac = <<"fixture">>,
        ets:insert(damage_l402_by_hash, {Hash, Mac}),
        ets:insert(damage_l402_tokens, {Mac, #{paid => false, uses_left => 1, damage_available => 7}}),
        Event = {cln_event, invoice_paid, #{payment_hash => Hash, amount_msat => 201000}},
        ?assertEqual({noreply, fixture}, damage_l402:handle_info(Event, fixture)),
        ?assertMatch([{_, #{paid := true, paid_msat := 201000, sats_paid := 201,
                            damage_available := 7, uses_left := 1}}],
                     ets:lookup(damage_l402_tokens, Mac))
    after
        [ets:delete(T) || T <- Tables]
    end
end).

snapshot(Ask, Timestamp) ->
    {ok, #{btc_usdt => 100000.0, damage_usdt => Ask, updated_ms => Timestamp}}.

with_feed(Reply, Test) ->
    ?assertEqual(undefined, whereis(price_feed)),
    Pid = spawn(fun() -> serve_prices(Reply) end),
    true = register(price_feed, Pid),
    try Test()
    after
        unregister(price_feed),
        Pid ! stop
    end.

serve_prices(Reply) ->
    receive
        {'$gen_call', From, get_prices} ->
            gen_server:reply(From, Reply),
            serve_prices(Reply);
        stop -> ok
    end.
