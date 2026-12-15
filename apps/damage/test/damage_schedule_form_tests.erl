-module(damage_schedule_form_tests).
-include_lib("eunit/include/eunit.hrl").

-define(OWNER, <<"ak_form_tests">>).
-define(FEATURE, <<"@security\nFeature: SSH\n\n  Scenario: Check\n    Then check the jail\n">>).

raw_feature_defaults_test() ->
    ?assertEqual({ok, #{feature => ?FEATURE, cron_spec => <<"0 9 * * *">>,
        timezone => <<"UTC">>, window_days => 7}},
        damage_schedule_form:spec([{<<"feature">>, ?FEATURE}], ?OWNER)).

overrides_test() ->
    Fields = [{<<"feature">>, ?FEATURE}, {<<"cron_spec">>, <<"0\t10   * * *">>},
        {<<"days">>, <<"30">>}, {<<"lock_amount">>, <<"300000000">>},
        {<<"request_id">>, <<"deploy-123">>}],
    ?assertMatch({ok, #{cron_spec := <<"0 10 * * *">>, window_days := 30,
        lock_amount := 300000000, request_id := <<"deploy-123">>}},
        damage_schedule_form:spec(Fields, ?OWNER)).

invalid_fields_test() ->
    F = {<<"feature">>, ?FEATURE},
    lists:foreach(fun(Fields) ->
        ?assertMatch({error, _}, damage_schedule_form:spec(Fields, ?OWNER))
    end, [[], [F,F], [F,{<<"template_id">>,<<"http-uptime">>}],
        [F,{<<"params">>,<<"{}">>}], [{<<"template_id">>,<<>>}], [F,{<<"foo">>,<<"bar">>}],
        [F,{<<"days">>,<<"367">>}], [F,{<<"days">>,<<"-1">>}], [F,{<<"days">>,<<"0">>}],
        [F,{<<"lock_amount">>,<<"1.00">>}], [F,{<<"lock_amount">>,<<"0">>}], [F,{<<"days">>,true}],
        [F,{<<"cron_spec">>,<<"invalid">>}], [F,{<<"request_id">>,binary:copy(<<"x">>, 129)}],
        [{<<"feature">>,<<" \t\n">>}], [{<<"feature">>,<<255>>}],
        [{<<"feature">>,binary:copy(<<"a">>,65537)}]]).

template_authorization_test() ->
    Id = {<<"template_id">>, <<"sshd-fail2ban-daily">>},
    ?assertEqual({error, unknown_schedule_template}, damage_schedule_form:spec([Id], ?OWNER)),
    Http = {<<"template_id">>,<<"http-uptime">>},
    lists:foreach(fun(Raw) ->
        ?assertMatch({error, _}, damage_schedule_form:spec([Http,{<<"params">>,Raw}], ?OWNER))
    end, [<<"{">>, <<"-">>, <<"[]">>, <<"{}">>, <<"{\"target_url\":\"https://example.org/\"}">>]).

template_retry_identity_test() ->
    Id = {<<"template_id">>, <<"http-uptime">>},
    P1 = {<<"params">>, <<"{\"authorized\":true,\"target_url\":\"https://example.org/\"}">>},
    P2 = {<<"params">>, <<"{\"target_url\":\"https://example.org/\",\"authorized\":true}">>},
    {ok, First} = damage_schedule_form:spec([Id,P1,{<<"days">>,<<"07">>}], ?OWNER),
    {ok, Retry} = damage_schedule_form:spec([{<<"days">>,<<"7">>},P2,Id], ?OWNER),
    ?assertEqual(First, Retry),
    #{cron_spec := <<"*/15 * * * *">>, feature := Source, request_id := Key} = First,
    ?assertMatch(<<"Feature:",_/binary>>, Source),
    {ok, OldOp, OldDigest} = damage_schedule_v2_operation:identity(?OWNER, create, First),
    {ok, OldOp, NewDigest} = damage_schedule_v2_operation:identity(?OWNER, create,
        First#{feature => <<Source/binary,"\n# change">>}),
    ?assertNotEqual(OldDigest, NewDigest),
    {ok, #{request_id := Other}} = damage_schedule_form:spec([Id,P1,{<<"days">>,<<"8">>}], ?OWNER),
    ?assertNotEqual(Key, Other),
    ?assertMatch({ok, #{request_id := <<"renewal">>}},
        damage_schedule_form:spec([Id,P1,{<<"request_id">>,<<"renewal">>}], ?OWNER)).
