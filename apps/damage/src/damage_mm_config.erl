%% Apache-2.0. Explicit live activation; a legacy market_rules entry never authorizes trading.
-module(damage_mm_config).
-export([defaults/0, validate/1, load/1, save/2, symbols/0]).
-import(damage_mm_math, [dec/1]).
%% No invented fixed-dollar exchange minimum or reserve. Explicit saved values
%% are preserved; the planner still enforces metadata, fees and inventory caps.
defaults() ->
    #{enabled => false, expected_uid => undefined,
      strategy => market_making, treasury => undefined,
      refresh_ms => 15000, max_backoff_ms => 300000, cycle_timeout_ms => 180000,
      max_feed_age_ms => 20000, quote_lifetime_ms => 3600000,
      levels => 3, half_spread_bps => 50, level_step_bps => 25,
      reprice_bps => 20, max_spread_bps => 1000, max_reference_move_bps => 2500,
      reference_price => book_mid,
      buy_budget_usdt => <<"25">>, sell_budget_base => <<"400">>,
      max_order_usdt => <<"10">>, max_daily_submitted_usdt => <<"1000">>,
      min_notional_usdt => <<"0">>, reserve_usdt => <<"0">>, reserve_base => <<"0">>,
      max_base_inventory => <<"1000000">>, fee_buffer_bps => 20}.
validate(C0) when is_map(C0) ->
    try
        [] = maps:keys(maps:without([native_policy,depth_policy|maps:keys(defaults())], C0)),
        C = maps:merge(defaults(), C0),
        true = is_boolean(maps:get(enabled, C)),
        lists:foreach(fun({K, Lo, Hi}) ->
            V = maps:get(K, C), true = is_integer(V) andalso V >= Lo andalso V =< Hi
        end, [{refresh_ms, 2000, 300000}, {max_backoff_ms, 5000, 3600000},
              {cycle_timeout_ms, 10000, 600000}, {max_feed_age_ms, 1000, 60000},
              {quote_lifetime_ms, 10000, 3600000}, {levels, 1, 8},
              {half_spread_bps, 1, 2000}, {level_step_bps, 1, 1000},
              {reprice_bps, 1, 1000}, {max_spread_bps, 1, 20000},
              {max_reference_move_bps, 1, 10000}, {fee_buffer_bps, 0, 250}]),
        lists:foreach(fun(K) -> _ = dec(maps:get(K, C)) end,
            [buy_budget_usdt, sell_budget_base, max_order_usdt, max_daily_submitted_usdt,
             min_notional_usdt, reserve_usdt, reserve_base, max_base_inventory]),
        true = dec(maps:get(max_order_usdt, C)) > 0,
        true = dec(maps:get(max_daily_submitted_usdt, C)) > 0,
        true = dec(maps:get(min_notional_usdt, C)) =< dec(maps:get(max_order_usdt, C)),
        true = maps:get(max_backoff_ms, C) >= maps:get(refresh_ms, C),
        case maps:get(reference_price, C) of book_mid -> ok; independent -> ok; R -> true = dec(R) > 0 end,
        case maps:get(expected_uid, C) of
            undefined -> false = maps:get(enabled, C);
            U -> true = is_binary(U) andalso byte_size(U) > 0 andalso byte_size(U) =< 40
        end,
        ok = damage_mm_funding:validate_config(C),
        ok = damage_mm_depth:validate(C),
        ok = damage_mm_risk:validate(C),
        {ok,lists:foldl(fun(Key,M)->
            case maps:get(Key,M,off) of off->maps:remove(Key,M); _->M end
        end,C,[depth_policy,native_policy])}
    catch _:_ -> {error, invalid_market_maker_config} end;
validate(_) -> {error, invalid_market_maker_config}.
load(S) ->
    ok=damage_mm_risk:load_modules(),
    C = damage_mm_disk:read(damage_mm_disk:path(S, config), defaults()),
    case validate(C) of
        {ok, Safe} ->
            case maps:is_key(native_policy,Safe) of
                true -> <<"DAMAGEUSDT">> = damage_mm_math:symbol(S);
                false -> ok
            end,
            case maps:get(strategy, Safe) of
                replenish_usdt -> <<"BTCUSDT">> = damage_mm_math:symbol(S);
                market_making -> ok
            end, Safe;
        _ -> error(invalid_market_maker_config)
    end.
save(S, C) ->
    case validate(C) of
        {ok, Safe} -> damage_mm_disk:write(damage_mm_disk:path(S, config), Safe);
        E -> E
    end.
symbols() -> [<<"DAMAGEUSDT">>, <<"BTCUSDT">>].
