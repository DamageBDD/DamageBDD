-module(damage_ntfy_config_tests).
-include_lib("eunit/include/eunit.hrl").

cfg(P) -> {ok,C} = damage_ntfy_config:from_term(P), C.
change(J,C) -> damage_ntfy_config:change(J,C).

proplist_defaults_test() ->
    D = damage_ntfy_config:defaults(),
    ?assert(is_list(D)), ?assertEqual(false,proplists:get_value(enabled,D)),
    ?assertEqual([],proplists:get_value(account_topics,D)),
    ?assertEqual(ok,damage_ntfy_config:validate(D)).

nested_round_trip_test() ->
    H = binary:copy(<<"a">>,64),
    P = [{enabled,true},{tokens,[[{sha256,H},{subject,<<"phone">>},
        {read,[<<"account-a">>]},{write,[]},{expires,0}]]},
        {account_topics,[{<<"ak_A">>,<<"account-a">>}]},
        {health_probes,[[{id,<<"backend">>},{category,llm},
            {mfa,{my_health,check,[]}},{interval_ms,60000},{timeout_ms,5000}]]}],
    C = cfg(P), Out = damage_ntfy_config:to_proplist(C),
    ?assertEqual(C,cfg(Out)),
    [T] = proplists:get_value(tokens,Out), ?assert(is_list(T)),
    [Probe] = proplists:get_value(health_probes,Out), ?assert(is_list(Probe)),
    ?assertEqual([{<<"ak_A">>,<<"account-a">>}],proplists:get_value(account_topics,Out)).

legacy_maps_migrate_test() ->
    H = binary:copy(<<"c">>,64),
    Old = #{enabled => true,tokens => [#{sha256 => H,subject => <<"legacy">>}],
            account_topics => #{<<"ak_A">> => <<"a">>}},
    New = damage_ntfy_config:to_proplist(Old),
    ?assert(is_list(New)), ?assertEqual(cfg(Old),cfg(New)),
    [D] = proplists:get_value(tokens,New), ?assert(is_list(D)).

duplicate_unknown_and_malformed_keys_test() ->
    Bad = [[{enabled,true},{enabled,false}], [{typo,1}], [enabled],
        [{tokens,[[{sha256,binary:copy(<<"a">>,64)},{subject,<<"x">>},{secret,<<"no">>}]]}],
        [{account_topics,[{<<"a">>,<<"one">>},{<<"a">>,<<"two">>}]}]],
    [?assertMatch({error,_},damage_ntfy_config:from_term(P)) || P <- Bad].

public_url_validation_test() ->
    Good = [<<>>,<<"https://example.invalid/ntfy">>,<<"https://example.invalid:8443/ntfy">>,
        <<"http://localhost:8080/ntfy">>,<<"http://127.0.0.1/ntfy">>],
    [?assert(damage_ntfy_config:valid_public_url(U)) || U <- Good],
    Bad = [<<"http://example.invalid/ntfy">>,<<"https://example.invalid/ntfy/">>,
        <<"https://u:secret@example.invalid/ntfy">>,<<"https://example.invalid/ntfy?token=x">>,
        <<"https://example.invalid/ntfy#x">>,<<"https://example.invalid/ntfy/topic">>,
        <<"//example.invalid/ntfy">>,<<"javascript:alert(1)">>,<<"https://x/ntfy\n">>],
    [?assertNot(damage_ntfy_config:valid_public_url(U)) || U <- Bad].

invalid_utf8_and_controls_rejected_test() ->
    H = binary:copy(<<"a">>,64),
    [?assertMatch({error,_},damage_ntfy_config:from_term(P)) || P <- [
        [{cache_file,<<255>>}], [{cache_file,<<>>}], [{cache_file,"x\n"}],
        [{tokens,[[{sha256,H},{subject,<<255>>}]]}],
        [{tokens,[[{sha256,H},{subject,<<"x\n">>}]]}],
        [{account_topics,[{<<255>>,<<"a">>}]}]]].

reserved_account_topics_rejected_test() ->
    ?assertMatch({error,_},damage_ntfy_config:from_term([
        {account_topics,[{<<"ak_X">>,<<"damage-system">>}]}])).

partial_edit_preserves_operator_options_test() ->
    Probe = [{id,<<"private-probe">>},{mfa,{my_health,check,[<<"private-argument">>]}}],
    Base = [{health_probes,[Probe]},{watched_processes,[my_worker]},
            {rate_limiter,{my_rate,check,[custom_scope]}}],
    {ok,P,#{}} = change(#{<<"action">> => <<"save">>,
        <<"changes">> => #{<<"enabled">> => true}},Base),
    C = cfg(P), ?assert(maps:get(enabled,C)),
    ?assertEqual([my_worker],maps:get(watched_processes,C)),
    ?assertEqual(maps:get(health_probes,cfg(Base)),maps:get(health_probes,C)),
    ?assertEqual({my_rate,check,[custom_scope]},maps:get(rate_limiter,C)).

callback_edit_and_forged_token_rejected_test() ->
    [?assertMatch({error,_},change(#{<<"action">> => <<"save">>,
        <<"changes">> => #{K => []}},[])) || K <-
        [<<"health_probes">>,<<"watched_processes">>,<<"rate_limiter">>,<<"tokens">>,<<"unknown">>]],
    ?assertMatch({error,_},change((device_action())#{<<"sha256">> => <<"forged">>},[])).

preview_hides_probe_arguments_test() ->
    P = [{health_probes,[[{id,<<"probe">>},
            {mfa,{my_health,check,[<<"DO_NOT_EXPOSE_ME">>]}}]]}],
    Encoded = jsx:encode(damage_ntfy_config:public(P)),
    ?assertEqual(nomatch,binary:match(Encoded,<<"DO_NOT_EXPOSE_ME">>)),
    ?assertEqual(nomatch,binary:match(Encoded,<<"my_health">>)).

create_and_revoke_device_test() ->
    {ok,_} = application:ensure_all_started(crypto),
    {ok,P,#{device_token := Token,device_id := ID}} = change(device_action(),[]),
    C = cfg(P), ?assertEqual(ID,damage_ntfy_auth:digest(Token)),
    ?assertMatch({ok,#{read := [<<"damage-system">>],write := []}},damage_ntfy_auth:device(Token,C)),
    ?assertEqual(nomatch,binary:match(term_to_binary(P),Token)),
    ?assertEqual(nomatch,binary:match(jsx:encode(damage_ntfy_config:public(P)),Token)),
    {ok,Revoked,#{}} = change(#{<<"action">> => <<"revoke_device">>,<<"id">> => ID},P),
    ?assertEqual({error,unauthorized},damage_ntfy_auth:device(Token,cfg(Revoked))).

device_scope_and_expiry_test() ->
    {ok,_} = application:ensure_all_started(crypto),
    Bad = [(device_action())#{<<"write">> => [<<"damage-system">>]},
        (device_action())#{<<"write">> => [<<"damage-llm">>]},
        (device_action())#{<<"read">> => []},
        (device_action())#{<<"expires">> => -1},
        (device_action())#{<<"expires">> => 1},
        (device_action())#{<<"subject">> => <<>>}],
    [?assertMatch({error,_},change(J,[])) || J <- Bad].

settings_schema_uses_dedicated_editor_test() ->
    {ok,F} = damage_settings_schema:field(damage,<<"ntfy">>),
    ?assertEqual(ntfy_config,maps:get(type,F)),
    ?assertMatch({ok,L} when is_list(L),damage_settings_schema:decode_existing(damage,ntfy,[])),
    ?assertMatch({error,{invalid_value,<<"ntfy">>,use_notifications_dashboard}},
        damage_settings_schema:decode_changes(damage,#{<<"ntfy">> => #{}})),
    ?assertEqual({ok,<<"Open Notifications to configure">>},
        damage_settings_schema:public_value(F,[{tokens,[{do_not_return,secret}]}])).

active_generation_is_stable_test() ->
    undefined = whereis(damage_ntfy_admin),
    Old = application:get_env(damage,ntfy), C = cfg([{enabled,false}]),
    try
        ok = damage_ntfy_config:activate(C),
        ok = application:set_env(damage,ntfy,[{enabled,true}]),
        ?assertNot(damage_ntfy_config:enabled()),
        ?assert(maps:get(enabled,damage_ntfy_config:desired())),
        ok = damage_ntfy_config:deactivate(), ?assert(damage_ntfy_config:enabled())
    after
        damage_ntfy_config:deactivate(),
        case Old of undefined -> application:unset_env(damage,ntfy); {ok,V} -> application:set_env(damage,ntfy,V) end
    end.

device_action() -> #{<<"action">> => <<"create_device">>,<<"subject">> => <<"phone">>,
    <<"read">> => [<<"damage-system">>],<<"write">> => [],<<"expires">> => 0}.

controller_death_does_not_expose_pending_acl_test() ->
    undefined = whereis(damage_ntfy_admin),
    OldEnv = application:get_env(damage,ntfy),
    Key = {damage_ntfy_config,active}, OldActive = persistent_term:get(Key,undefined),
    Parent = self(), Ref = make_ref(), C = cfg([{enabled,true}]),
    {Pid,Mon} = spawn_monitor(fun() ->
        ok = damage_ntfy_config:activate(C), Parent ! Ref,
        receive stop -> ok end
    end),
    try
        receive Ref -> ok after 1000 -> error(controller_not_started) end,
        ok = application:set_env(damage,ntfy,[{enabled,true},
            {account_topics,[{<<"pending-account">>,<<"pending-topic">>}]}]),
        Pid ! stop,
        receive {'DOWN',Mon,process,Pid,_} -> ok after 1000 -> error(controller_not_stopped) end,
        Active = damage_ntfy_config:get(),
        ?assertNot(maps:get(enabled,Active)),
        ?assertEqual(#{},maps:get(account_topics,Active)),
        ?assert(maps:get(enabled,damage_ntfy_config:desired()))
    after
        exit(Pid,kill), erlang:demonitor(Mon,[flush]),
        case OldActive of undefined -> persistent_term:erase(Key); _ -> persistent_term:put(Key,OldActive) end,
        case OldEnv of undefined -> application:unset_env(damage,ntfy); {ok,V} -> application:set_env(damage,ntfy,V) end
    end.

public_url_inheritance_test() ->
    Old = application:get_env(damage,api_url),
    try
        ok = application:set_env(damage,api_url,"https://node.example.invalid/"),
        C = cfg([]),
        ?assertEqual(<<"https://node.example.invalid/ntfy">>,
            damage_ntfy_config:effective_public_url(C)),
        ?assertEqual(<<>>,proplists:get_value(public_url,damage_ntfy_config:to_proplist(C))),
        Override = <<"https://other.example.invalid/ntfy">>,
        ?assertEqual(Override,damage_ntfy_config:effective_public_url(cfg([{public_url,Override}]))),
        ok = application:set_env(damage,api_url,<<"https://new.example.invalid">>),
        ?assertEqual(<<"https://new.example.invalid/ntfy">>,damage_ntfy_config:effective_public_url(C)),
        ok = application:unset_env(damage,api_url),
        ?assertEqual(<<>>,damage_ntfy_config:effective_public_url(C))
    after
        case Old of
            {ok,V} -> application:set_env(damage,api_url,V);
            undefined -> application:unset_env(damage,api_url)
        end
    end.
