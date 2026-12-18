-module(damage_mm_aedex_math_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_aedex_math, [atoms/2, text/2, quote/4]).

deposit(D, A) -> #{damage => text(damage, D), ae => text(ae, A)}.
remove(L) -> #{lp => text(lp, L)}.
pool() -> #{damage => 30000, ae => 20000, supply => 10000}.

units_test() ->
    ?assertEqual(<<"0">>, text(damage, 0)),
    ?assertEqual(1, atoms(damage, <<"0.00000001">>)),
    ?assertEqual(77379840000000, atoms(damage, <<"773798.4">>)),
    ?assertEqual(1, atoms(ae, <<"0.000000000000000001">>)),
    ?assertEqual(1000000000000000000, atoms(lp, <<"1">>)),
    lists:foreach(fun(Asset) ->
        lists:foreach(fun(N) ->
            ?assertEqual(N, atoms(Asset, text(Asset, N)))
        end, [1, 500, 999999999999999999, (1 bsl 180) + 3])
    end, [ae, damage, lp]).

reject_amounts_test() ->
    lists:foreach(fun(Value) ->
        ?assertError(invalid_aedex_amount, atoms(damage, Value))
    end, [0, 1, 0.1, "10", <<"1e2">>, <<"1\n">>, <<"1 ">>, <<"+1">>, <<"-1">>,
          <<>>, <<"0.00">>, <<"0.000000001">>, <<"2.0000000000000000001">>,
          binary:copy(<<"9">>, 80)]),
    ?assertError(invalid_aedex_asset, atoms(usdt, <<"1">>)),
    ?assertError(invalid_aedex_amount, text(ae, -1)).

create_test() ->
    ?assertEqual(#{damage => 100000000, ae => 1000000000000000000,
                   max_damage => 100000000, max_ae => 1000000000000000000,
                   min_damage => 100000000, min_ae => 1000000000000000000,
                   lp => 9999999999000},
                 quote(create, #{damage => <<"1">>, ae => <<"1">>}, absent, 0)),
    lists:foreach(fun({D, A}) ->
        #{lp := L} = quote(create, deposit(D, A), absent, 0),
        S = L + 1000,
        ?assert(S * S =< D * A),
        ?assert((S+1) * (S+1) > D * A)
    end, [{2000, 2001}, {1001, 1001}, {(1 bsl 170)-1, (1 bsl 199)+1}]),
    ?assertError(aedex_liquidity_dust, quote(create, deposit(1000, 1000), absent, 0)),
    ?assertError(aedex_liquidity_dust, quote(create, deposit(1, 5000000), absent, 0)).

add_test() ->
    %% Floor the available counter-side, then the smaller of both LP shares.
    ?assertEqual(#{damage => 301, ae => 200, max_damage => 301, max_ae => 201,
                   min_damage => 298, min_ae => 198, lp => 100},
                 quote(add, deposit(301, 201), pool(), 100)),
    ?assertEqual(#{damage => 301, ae => 201, max_damage => 303, max_ae => 201,
                   min_damage => 300, min_ae => 200, lp => 100},
                 quote(add, deposit(303, 201), pool(), 50)),
    ?assertMatch(#{ae := 200, lp := 100}, quote(add, deposit(300, 202), pool(), 0)),
    ?assertMatch(#{damage := 297, lp := 99}, quote(add, deposit(300, 198), pool(), 0)),
    ?assertError(aedex_ratio_mismatch, quote(add, deposit(300, 203), pool(), 100)),
    ?assertError(aedex_ratio_mismatch, quote(add, deposit(300, 197), pool(), 100)),
    ?assertError(aedex_liquidity_dust,
                 quote(add, deposit(3, 2), (pool())#{supply := 9000}, 0)).

remove_test() ->
    ?assertEqual(#{damage => 303, ae => 202, lp => 101,
                   min_damage => 302, min_ae => 201},
                 quote(remove, remove(101), pool(), 50)),
    ?assertEqual(#{damage => 3, ae => 2, lp => 1, min_damage => 3, min_ae => 2},
                 quote(remove, remove(1), pool(), 100)),
    ?assertError(aedex_lp_exceeds_supply, quote(remove, remove(10001), pool(), 0)),
    ?assertError(aedex_liquidity_dust,
                 quote(remove, remove(1), (pool())#{damage := 10}, 0)).

reject_invalid_requests_test() ->
    Input = deposit(300, 200),
    ?assertError(aedex_pool_exists, quote(create, Input, pool(), 0)),
    ?assertError(aedex_pool_missing, quote(add, Input, absent, 0)),
    ?assertError(aedex_pool_missing, quote(remove, remove(2), absent, 0)),
    ?assertError(invalid_aedex_pool, quote(add, Input, (pool())#{ae := 0}, 0)),
    ?assertError(invalid_aedex_pool, quote(remove, remove(1), (pool())#{supply := -1}, 0)),
    ?assertError(invalid_aedex_request, quote(add, Input#{lp => <<"1">>}, pool(), 0)),
    ?assertError(invalid_aedex_request, quote(remove, (remove(1))#{to => <<>>}, pool(), 0)),
    ?assertError(invalid_aedex_request, quote(create, #{}, absent, 0)),
    ?assertError(invalid_aedex_slippage, quote(create, Input, absent, 1)),
    lists:foreach(fun(Bps) ->
        ?assertError(invalid_aedex_slippage, quote(add, Input, pool(), Bps))
    end, [-1, 101, 0.1, <<"10">>]).
