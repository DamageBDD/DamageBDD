-module(damage_tls_posture_tests).
-include_lib("eunit/include/eunit.hrl").

policy_pass_test() ->
    Report = #{<<"policies">> => #{<<"web_baseline">> => #{
        <<"status">> => <<"pass">>, <<"unsatisfied">> => []}}},
    ?assertEqual(ok, damage_tls_posture:policy_result(Report, "web_baseline")).

policy_unknown_fails_test() ->
    ?assertMatch({error, {unknown_policy, _}}, damage_tls_posture:policy_result(#{}, "made_up")).

policy_unsatisfied_fails_test() ->
    Report = #{<<"policies">> => #{<<"pq_transport">> => #{
        <<"status">> => <<"fail">>, <<"unsatisfied">> => [<<"hybrid_mlkem_key_exchange">>]}}},
    ?assertMatch({error, {policy_unsatisfied, _, [_]}},
                 damage_tls_posture:policy_result(Report, "pq_transport")).

check_unknown_never_passes_test() ->
    Report = #{<<"checks">> => #{<<"hybrid_mlkem_key_exchange">> => #{<<"status">> => <<"unknown">>}}},
    ?assertMatch({error, {check_not_passed, _, <<"unknown">>}},
                 damage_tls_posture:check_result(Report, "hybrid_mlkem_key_exchange")).

check_not_tested_never_passes_test() ->
    Report = #{<<"checks">> => #{<<"certificate_revocation">> => #{<<"status">> => <<"not_tested">>}}},
    ?assertMatch({error, {check_not_passed, _, <<"not_tested">>}},
                 damage_tls_posture:check_result(Report, "certificate_revocation")).

check_pass_test() ->
    Report = #{<<"checks">> => #{<<"modern_tls">> => #{<<"status">> => <<"pass">>}}},
    ?assertEqual(ok, damage_tls_posture:check_result(Report, "modern_tls")).

check_missing_fails_test() ->
    ?assertMatch({error, {unknown_check, _}}, damage_tls_posture:check_result(#{}, "modern_tls")).

dry_run_no_collection_test() ->
    Context = #{sentinel => retained},
    ?assertEqual(Context, steps_tls_posture:step_dry([], Context, <<"When">>, 1,
        ["I collect the low impact TLS assessment"], <<>>)).

dry_run_collection_guard_test() ->
    Context = #{sentinel => retained},
    ?assertEqual(Context, steps_tls_posture:step([{dry_run, true}], Context, <<"When">>, 1,
        ["I collect the low impact TLS assessment"], <<>>)).

dry_run_recognizes_only_its_own_steps_test() ->
    ?assertError(function_clause, steps_tls_posture:step_dry([], #{}, <<"When">>, 1,
        ["I make a GET request to", "/"], <<>>)).

live_recognizes_only_its_own_steps_test() ->
    ?assertError(function_clause, steps_tls_posture:step([], #{}, <<"When">>, 1,
        ["I make a GET request to", "/"], <<>>)).

concurrency_is_rejected_before_io_test() ->
    Out = steps_tls_posture:step([{concurrency, 2}], #{}, <<"When">>, 1,
        ["I collect the low impact TLS assessment"], <<>>),
    ?assertMatch(#{fail := _}, Out).

missing_target_fails_test() ->
    Out = steps_tls_posture:step([], #{}, <<"When">>, 1,
        ["I collect the low impact TLS assessment"], <<>>),
    ?assertMatch(#{fail := _}, Out).

assert_before_collection_fails_test() ->
    Out = steps_tls_posture:step([], #{}, <<"Then">>, 1,
        ["the TLS assessment must satisfy", "pq_transport"], <<>>),
    ?assertMatch(#{fail := _}, Out).

target_change_invalidates_old_evidence_test() ->
    Out = steps_tls_posture:step([], #{tls_assessment => #{old => evidence}}, <<"Given">>, 1,
        ["the TLS assessment target is", "https://fixture.example"], <<>>),
    ?assertNot(maps:is_key(tls_assessment, Out)),
    ?assertEqual("https://fixture.example", maps:get(tls_assessment_target, Out)).

and_keyword_is_supported_test() ->
    Report = #{<<"checks">> => #{<<"modern_tls">> => #{<<"status">> => <<"pass">>}}},
    Context = #{tls_assessment => Report},
    ?assertEqual(Context, steps_tls_posture:step([], Context, <<"And">>, 1,
        ["the TLS check", "modern_tls", "must pass"], <<>>)).
