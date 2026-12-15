-module(damage_metrics_tests).
-include_lib("eunit/include/eunit.hrl").

%% Run in a test VM with the normal Prometheus application. Compare deltas so
%% that re-declaration and earlier test cases never reset operator counters.
init() ->
    {ok, _} = application:ensure_all_started(prometheus),
    ok = damage_metrics:init().

unpaid_quotes_count_only_http_and_challenges_test() ->
    init(),
    Before = counts(),
    lists:foreach(fun(_) ->
        Dry = [{dry_run, true}],
        {200, _} = damage_metrics:observe_feature(Dry, fun() ->
            lists:foreach(fun(_) ->
                #{} = damage_metrics:observe_step(Dry, <<"payer">>, fun() -> #{} end)
            end, [one, two]),
            {200, #{status => <<"ok">>}}
        end),
        ok = damage_metrics:l402_challenged(),
        ok = finished(<<"/execute_feature/">>, 402)
    end, [one, two]),
    ?assertEqual(Before#{http_402 := maps:get(http_402, Before) + 2,
        challenges := maps:get(challenges, Before) + 2}, counts()),
    ok = damage_metrics:init(),
    ?assertEqual(maps:get(http_402, Before) + 2, maps:get(http_402, counts())).

paid_failed_stream_keeps_all_outcomes_distinct_test() ->
    init(),
    Before = counts(),
    ok = damage_metrics:l402_paid(202000),
    ok = damage_metrics:l402_redeemed(),
    {200, _} = damage_metrics:observe_feature([], fun() ->
        #{fail := _} = damage_metrics:observe_step([], <<"payer">>,
            fun() -> #{fail => assertion_failed} end),
        {200, #{status => <<"notok">>}}
    end),
    ok = finished(<<"/execute_feature">>, 200),
    ?assertEqual(Before#{
        http_200 := maps:get(http_200, Before) + 1,
        notok := maps:get(notok, Before) + 1, fail := maps:get(fail, Before) + 1,
        paid := maps:get(paid, Before) + 1, msat := maps:get(msat, Before) + 202000,
        redeemed := maps:get(redeemed, Before) + 1
    }, counts()).

readiness_scrapes_and_missing_routes_are_separate_test() ->
    init(),
    Before = counts(),
    Mint = http(nwc_mint, "503"),
    Scrape = http(metrics, "200"),
    Other = http(other, "404"),
    ok = finished(<<"/api/nwc/mint/">>, 503),
    ok = finished(<<"/metrics">>, 200),
    ok = damage_metrics:http_finished(#{partial_req => #{}, resp_status => <<"404 Not Found">>}),
    ?assertEqual({Mint + 1, Scrape + 1, Other + 1},
        {http(nwc_mint, "503"), http(metrics, "200"), http(other, "404")}),
    ?assertEqual(Before, counts()).

step_and_runner_error_labels_preserve_exceptions_test() ->
    init(),
    Before = counts(),
    Account = <<"all">>,
    #{} = damage_metrics:observe_step([], Account, fun() -> #{} end),
    _ = damage_metrics:observe_step([], Account, fun() -> #{fail => {step_not_found, given, 7}} end),
    ?assertError(boom, damage_metrics:observe_feature([], fun() ->
        damage_metrics:observe_step([], Account, fun() -> error(boom) end)
    end)),
    ?assertEqual(Before#{success := maps:get(success, Before) + 1,
        notfound := maps:get(notfound, Before) + 1, error := maps:get(error, Before) + 1,
        runner_error := maps:get(runner_error, Before) + 1}, counts()).

duplicate_invoice_events_do_not_count_as_new_payments_test() ->
    init(),
    Before = counts(),
    Tables = [damage_l402_tokens, damage_l402_by_hash, damage_l402_by_inv],
    [?assertEqual(undefined, ets:whereis(T)) || T <- Tables],
    [ets:new(T, [named_table, public, set]) || T <- Tables],
    try
        Proof = crypto:strong_rand_bytes(32),
        Hash = string:lowercase(binary:encode_hex(crypto:hash(sha256, Proof))),
        Token = <<"metrics-fixture">>,
        Auth = <<"L402 ", Token/binary, ":", (binary:encode_hex(Proof))/binary>>,
        Meta = #{expires_at => erlang:system_time(second) + 60, paid => false,
            payment_hash_hex => Hash, uses_left => 1},
        true = ets:insert(damage_l402_tokens, {Token, Meta}),
        true = ets:insert(damage_l402_by_hash, {Hash, Token}),
        ?assertEqual({error, unpaid}, damage_l402:verify_authorization(Auth, #{})),
        Event = {cln_event, invoice_paid, #{payment_hash => Hash, amount_msat => 201000, amount_received_msat => 202000}},
        {noreply, state} = damage_l402:handle_info(Event, state),
        {noreply, state} = damage_l402:handle_info(Event, state),
        ?assertMatch({ok, #{paid := true}}, damage_l402:verify_authorization(Auth, #{})),
        ?assertEqual({error, exhausted}, damage_l402:verify_authorization(Auth, #{})),
        ?assertEqual(Before#{paid := maps:get(paid, Before) + 1,
            msat := maps:get(msat, Before) + 202000,
            redeemed := maps:get(redeemed, Before) + 1}, counts())
    after
        [ets:delete(T) || T <- Tables]
    end.

finished(Path, Status) ->
    damage_metrics:http_finished(#{req => #{path => Path}, resp_status => Status}).

http(Route, Status) ->
    prometheus_counter:value(damage_http_requests_total, [Route, Status]).

counts() ->
    #{
        http_402 => http(execute_feature, "402"), http_200 => http(execute_feature, "200"),
        challenges => prometheus_counter:value(damage_l402_challenges_total),
        paid => prometheus_counter:value(damage_l402_payments_total),
        msat => prometheus_counter:value(damage_l402_received_msat_total),
        redeemed => prometheus_counter:value(damage_l402_redemptions_total),
        success => prometheus_gauge:value(success, ["all"]),
        fail => prometheus_gauge:value(fail, ["all"]),
        error => prometheus_gauge:value(error, ["all"]),
        notfound => prometheus_gauge:value(notfound, ["all"]),
        ok => prometheus_counter:value(damage_feature_executions_total, [ok]),
        notok => prometheus_counter:value(damage_feature_executions_total, [notok]),
        runner_error => prometheus_counter:value(damage_feature_executions_total, [error])
    }.
