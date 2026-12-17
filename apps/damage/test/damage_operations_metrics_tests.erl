-module(damage_operations_metrics_tests).
-include_lib("eunit/include/eunit.hrl").

route_groups_reconcile_after_completion_test() ->
    {ok, _} = application:ensure_all_started(prometheus),
    ok = damage_metrics:init(),
    Before = damage_metrics:operations_snapshot(),
    ?assertMatch(#{available := true}, Before),
    lists:foreach(fun(Path) ->
        ok = damage_metrics:l402_challenged(Path),
        ok = damage_metrics:http_finished(#{req => #{path => Path}, resp_status => 402})
    end, [<<"/execute_feature">>, <<"/execute_feature_ipfs">>, <<"/execute_feature_from_ipfs/">>,
          <<"/api/nwc/mint/">>, <<"/other/secret">>]),
    %% An account-authenticated run is not a Lightning payment.
    ok = damage_metrics:http_finished(#{req => #{path => <<"/execute_feature">>}, resp_status => 200}),
    ok = damage_metrics:init(),
    After = damage_metrics:operations_snapshot(),
    ?assertEqual(5, delta(challenges, Before, After)),
    ?assertEqual(0, delta(payments, Before, After)),
    ?assertEqual(0, delta(received_msat, Before, After)),
    ?assertEqual(0, delta(redemptions, Before, After)),
    Counts = #{execute_feature => 3, nwc_mint => 1, metrics => 0, other => 1},
    ?assertEqual(lists:sort(maps:keys(Counts)), lists:sort(maps:keys(maps:get(routes, After)))),
    maps:foreach(fun(Route, Expected) ->
        Start = maps:get(Route, maps:get(routes, Before)),
        End = maps:get(Route, maps:get(routes, After)),
        ?assertEqual(Expected, delta(challenges, Start, End)),
        ?assertEqual(Expected, delta(http_402, Start, End)),
        ?assertEqual(case Route of execute_feature -> 1; _ -> 0 end, delta(http_200, Start, End))
    end, Counts),
    ?assertEqual(nomatch, binary:match(term_to_binary(After), <<"secret">>)),
    ?assertEqual(After, damage_metrics:operations_snapshot()).

delta(Key, Before, After) -> maps:get(Key, After) - maps:get(Key, Before).

%% Exercise the server's state transition with synthetic fetch replies. No
%% network connection, exchange request, invoice or quote is involved.
feed_failure_preserves_timestamp_test() ->
    Initial = {state, undefined, undefined, undefined, 0},
    {ok, Initial} = price_feed:code_change(old, Initial, undefined),
    Started = #{last_attempt_ms => 100, last_failure_ms => null, history => [], refreshing => true},
    {Cached, First} = price_feed:finish_refresh(prices(), 200, Initial, Started),
    ?assertMatch(#{last_success_ms := 200, price_updated_ms := 200, refreshing := false}, First),
    Failure = {error, {http_status, 500, <<"private response body">>}},
    {Cached, Failed} = price_feed:finish_refresh(Failure, 600400, Cached,
        First#{last_attempt_ms := 600200, refreshing := true}),
    ?assertMatch(#{last_success_ms := 200, last_failure_ms := 600400, refreshing := false,
        price_updated_ms := 200, history := [
            #{started_ms := 600200, finished_ms := 600400, outcome := <<"failure">>},
            #{started_ms := 100, finished_ms := 200, outcome := <<"success">>}
        ]}, Failed),
    ?assertEqual(nomatch, binary:match(term_to_binary(Failed), <<"private">>)),
    ?assertMatch(#{status := <<"fresh">>, price_age_ms := 1200000, max_age_ms := 1200000},
        price_feed:snapshot(Failed, 1200200)),
    ?assertMatch(#{status := <<"stale">>, price_age_ms := 1200001},
        price_feed:snapshot(Failed, 1200201)),
    {_, Invalid} = price_feed:finish_refresh({ok, #{btc_usdt => 1.0, damage_usdt => 0.0}},
        1200500, Cached, Failed#{last_attempt_ms := 1200400}),
    ?assertMatch(#{status := <<"unavailable">>, price_age_ms := null,
        last_success_ms := 200, last_failure_ms := 1200500}, price_feed:snapshot(Invalid, 1200600)).

bounded_price_history_test() ->
    Initial = {state, undefined, undefined, undefined, 0},
    {_, Latest} = lists:foldl(fun(I, {State, Info}) ->
        price_feed:finish_refresh(prices(), I, State, Info#{last_attempt_ms => I - 1})
    end, {Initial, #{history => []}}, lists:seq(1, 30)),
    History = maps:get(history, Latest),
    ?assertEqual(lists:seq(30, 15, -1), [T || #{finished_ms := T} <- History]).

upgrade_exports_only_current_cache_time_test() ->
    ?assertEqual(undefined, whereis(price_feed)),
    ?assertEqual(undefined, ets:whereis(price_feed_observations)),
    Timestamp = erlang:system_time(millisecond),
    State = {state, undefined, 44174.29, 0.04453, Timestamp},
    %% Fixture owns the table. No supervisor or exchange connection is started.
    true = register(price_feed, self()),
    try
        {ok, State} = price_feed:code_change(old, State, undefined),
        ?assertMatch(#{status := <<"fresh">>, price_updated_ms := Timestamp,
            last_attempt_ms := null, last_failure_ms := null, history := []},
            price_feed:operations_snapshot())
    after
        unregister(price_feed),
        ets:delete(price_feed_observations)
    end,
    ?assertMatch(#{status := <<"unavailable">>, price_updated_ms := null, history := []},
        price_feed:operations_snapshot()).

prices() -> {ok, #{btc_usdt => 44174.29, damage_usdt => 0.04453}}.
