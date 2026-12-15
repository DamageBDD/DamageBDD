-module(damage_schedule_form_http_tests).
-include_lib("eunit/include/eunit.hrl").

form_negotiation_test() ->
    Form = {{<<"application">>, <<"x-www-form-urlencoded">>, '*'}, from_form},
    Json = {{<<"application">>, <<"json">>, '*'}, from_json},
    lists:foreach(fun(Action) ->
        {Types, _, _} = damage_schedule_v2_http:content_types_accepted(#{}, #{action => Action}),
        ?assert(lists:member(Json, Types)),
        ?assertEqual(lists:member(Action, [schedules, preview]), lists:member(Form, Types))
    end, [schedules, preview, render_template, setup, submit_tx, run_now]).

curl_upload_preview_test() ->
    with_http(fun() ->
        ok = meck:expect(damage_schedule_v2, preview, fun(Owner, Spec) ->
            ?assertEqual(<<"ak_owner">>, Owner),
            ?assertEqual(<<"Feature: A+B\r\n\r\n  Scenario: one & two\r\n">>, maps:get(feature, Spec)),
            ?assertEqual(<<"0 9 * * *">>, maps:get(cron_spec, Spec)),
            ?assertEqual(3, maps:get(window_days, Spec)),
            {ok, #{budget => #{recommended_lock => 100}}}
        end),
        %% Split in the middle of a percent escape, just as network chunks can arrive.
        Req = request([<<"feature=Feature%3A+A%2">>, <<"BB%0D%0A%0D%0A++Scenario%3A+one+%26+two%0D%0A&days=3">>]),
        {stop, Reply, _} = damage_schedule_v2_http:from_form(Req, state(preview)),
        ?assertEqual(200, maps:get(code, Reply)),
        ?assertEqual(100, maps:get(<<"recommended_lock">>, maps:get(<<"budget">>, maps:get(json, Reply)))),
        ?assertEqual(0, meck:num_calls(damage_schedule_v2, create, 2))
    end).

create_and_replay_include_operation_location_test() ->
    with_http(fun() ->
        Path = <<"/api/schedules/v2/operations/sop_fixture">>,
        lists:foreach(fun({Status, HttpCode}) ->
            ok = meck:expect(damage_schedule_v2, create, fun(<<"ak_owner">>, Spec) ->
                ?assertEqual(<<"ssh-week">>, maps:get(request_id, Spec)),
                {ok, #{operation_id => <<"sop_fixture">>, status => Status}}
            end),
            Req = request([<<"feature=Feature%3A+fixture&request_id=ssh-week">>]),
            {stop, Reply, _} = damage_schedule_v2_http:from_form(Req, state(schedules)),
            ?assertEqual(HttpCode, maps:get(code, Reply)),
            ?assertEqual(Path, maps:get(<<"location">>, maps:get(headers, Reply)))
        end, [{running, 202}, {complete, 200}])
    end).

cookie_only_form_is_rejected_test() ->
    with_http(fun() ->
        Req = (request([<<"feature=Feature%3A+fixture">>]))#{authorization => <<>>},
        {stop, Reply, _} = damage_schedule_v2_http:from_form(Req, state(schedules)),
        ?assert(lists:member(maps:get(code, Reply), [401, 403])),
        ?assertEqual(0, meck:num_calls(damage_schedule_v2, create, 2))
    end).

template_creation_uses_authenticated_owner_test() ->
    with_http(fun() ->
        ok = meck:new(damage_schedule_templates, [no_link, non_strict]),
        try
            ok = meck:expect(damage_schedule_templates, render,
                fun(<<"sshd-fail2ban-daily">>, #{}, <<"ak_owner">>) ->
                    {error, unknown_schedule_template}
                end),
            Req = request([<<"template_id=sshd-fail2ban-daily">>]),
            {stop, Reply, _} = damage_schedule_v2_http:from_form(Req, state(schedules)),
            ?assert(lists:member(maps:get(code, Reply), [400, 404])),
            ?assert(meck:called(damage_schedule_templates, render,
                [<<"sshd-fail2ban-daily">>, #{}, <<"ak_owner">>])),
            ?assertEqual(0, meck:num_calls(damage_schedule_v2, create, 2))
        after
            meck:unload(damage_schedule_templates)
        end
    end).

invalid_and_oversize_forms_do_not_schedule_test() ->
    with_http(fun() ->
        lists:foreach(fun(Body) ->
            {stop, Bad, _} = damage_schedule_v2_http:from_form(request([Body]), state(schedules)),
            ?assertEqual(400, maps:get(code, Bad))
        end, [<<"feature=Feature%3A+fixture&days=0">>, <<"feature=Feature%ZZ">>]),
        Chunk = binary:copy(<<"a">>, 131072),
        Oversize = request([<<"feature=", Chunk/binary>>, Chunk]),
        {stop, TooLarge, _} = damage_schedule_v2_http:from_form(Oversize, state(schedules)),
        ?assertEqual(413, maps:get(code, TooLarge)),
        ?assertEqual(0, meck:num_calls(damage_schedule_v2, create, 2))
    end).

state(Action) ->
    #{action => Action, public_key => <<"ak_owner">>, authenticated => true, access_token => <<"test-token">>}.
request(Chunks) ->
    #{chunks => Chunks, authorization => <<"Bearer test-token">>}.

with_http(Fun) ->
    Mods = [cowboy_req, damage_schedule_v2],
    ok = meck:new(Mods, [no_link, non_strict]),
    try
        ok = meck:expect(cowboy_req, header, fun
            (<<"authorization">>, Req, Default) -> maps:get(authorization, Req, Default);
            (_, _, Default) -> Default
        end),
        ok = meck:expect(cowboy_req, read_body, fun
            (#{chunks := [Chunk]} = Req, _) -> {ok, Chunk, Req#{chunks := []}};
            (#{chunks := [Chunk | Rest]} = Req, _) -> {more, Chunk, Req#{chunks := Rest}}
        end),
        ok = meck:expect(cowboy_req, set_resp_header, fun(Name, Value, Req) ->
            Req#{headers => maps:put(Name, Value, maps:get(headers, Req, #{}))}
        end),
        ok = meck:expect(cowboy_req, reply, fun(Code, Headers, Body, Req) ->
            Req#{code => Code, headers => maps:merge(maps:get(headers, Req, #{}), Headers),
                json => jsx:decode(Body, [return_maps])}
        end),
        Fun()
    after
        meck:unload(Mods)
    end.
