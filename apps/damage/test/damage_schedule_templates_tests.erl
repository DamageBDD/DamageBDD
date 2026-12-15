-module(damage_schedule_templates_tests).
-include_lib("eunit/include/eunit.hrl").

catalog_test() ->
    Ts = damage_schedule_templates:catalog(),
    Ids = [maps:get(id, T) || T <- Ts],
    ?assertEqual(9, length(Ts)),
    ?assertEqual(Ids -- lists:usort(Ids), []),
    lists:foreach(fun(T) ->
        ?assertEqual(7, maps:get(window_days, T)),
        ?assertMatch({ok, _}, damage_schedule_v2_cron:parse(maps:get(cron_spec, T)))
    end, Ts).

local_ssh_template_test() ->
    Admin = <<"ak_template_test_admin">>,
    Other = <<"ak_template_test_nonadmin">>,
    Id = <<"sshd-fail2ban-daily">>,
    Filename = "sshd-fail2ban.feature",
    Root = filename:join(code:priv_dir(damage), "features/verification"),
    {ok, Source} = file:read_file(filename:join(Root, Filename)),
    PreviousDir = application:get_env(damage, verification_feature_dir),
    PreviousAdmins = application:get_env(damage, node_admins),
    try
        ok = application:set_env(damage, verification_feature_dir, Root),
        ok = application:set_env(damage, node_admins, [Admin]),
        Public = damage_schedule_templates:catalog(),
        ?assertEqual(Public, damage_schedule_templates:catalog(Other)),
        ?assertEqual({error, unknown_schedule_template}, damage_schedule_templates:render(Id, #{})),
        ?assertEqual({error, unknown_schedule_template}, damage_schedule_templates:render(Id, #{}, Other)),
        [Local] = damage_schedule_templates:catalog(Admin) -- Public,
        ?assertMatch(#{id := Id, kind := <<"local_feature">>, fields := [], consent_required := false}, Local),
        {ok, Draft} = damage_schedule_templates:render(Id, #{}, Admin),
        ?assertMatch(#{feature := Source, cron_spec := <<"0 9 * * *">>, timezone := <<"UTC">>,
            window_days := 7}, Draft),
        ?assertEqual({error, invalid_template_parameters},
            damage_schedule_templates:render(Id, #{<<"target_url">> => <<"https://example.org">>}, Admin)),
        ok = application:set_env(damage, verification_feature_dir, filename:join(Root, "missing")),
        ?assertEqual(Public, damage_schedule_templates:catalog(Admin)),
        ?assertEqual({error, unknown_schedule_template}, damage_schedule_templates:render(Id, #{}, Admin))
    after
        restore_env(verification_feature_dir, PreviousDir),
        restore_env(node_admins, PreviousAdmins)
    end.

restore_env(Key, undefined) -> application:unset_env(damage, Key);
restore_env(Key, {ok, Value}) -> application:set_env(damage, Key, Value).

all_templates_render_test() ->
    lists:foreach(fun(T) ->
        Id = maps:get(id, T),
        {ok, Draft} = damage_schedule_templates:render(Id, params(Id)),
        Feature = maps:get(feature, Draft),
        ?assertMatch(<<"Feature:", _/binary>>, Feature),
        ?assert(binary:match(Feature, <<"Then the monitor check must pass">>) =/= nomatch),
        ?assertEqual(Id, maps:get(template_id, Draft)),
        ?assertEqual(7, maps:get(window_days, Draft))
    end, damage_schedule_templates:catalog()).

%% Exercise real deployed parser/catalog signatures, not an invented validator.
all_templates_match_step_catalog_test() ->
    {module, steps_monitor} = code:ensure_loaded(steps_monitor),
    {steps_monitor, Beam, _} = code:get_object_code(steps_monitor),
    {ok, {steps_monitor, [{abstract_code, {raw_abstract_v1, Forms}}]}} =
        beam_lib:chunks(Beam, [abstract_code]),
    Steps = damage_bdd_catalog:from_forms(<<"steps_monitor">>, <<0:128>>, Forms),
    Catalog = #{revision => <<"test">>, steps => Steps},
    lists:foreach(fun(T) ->
        Id = maps:get(id, T),
        {ok, #{feature := F}} = damage_schedule_templates:render(Id, params(Id)),
        Validation = damage_bdd_validator:validate(F, Catalog),
        ?assertEqual(true, maps:get(valid, Validation)),
        ?assertEqual(3, maps:get(step_count, Validation))
    end, damage_schedule_templates:catalog()).

consent_and_unknown_fields_test() ->
    P = params(<<"http-uptime">>),
    ?assertMatch({error, _}, damage_schedule_templates:render(<<"http-uptime">>, maps:remove(<<"authorized">>, P))),
    ?assertMatch({error, _}, damage_schedule_templates:render(<<"http-uptime">>, P#{<<"authorized">> => <<"true">>})),
    ?assertMatch({error, _}, damage_schedule_templates:render(<<"http-uptime">>, P#{<<"private_network">> => true})),
    ?assertEqual({error, unknown_schedule_template}, damage_schedule_templates:render(<<"shell">>, P)).

input_validation_test() ->
    P = params(<<"http-uptime">>),
    lists:foreach(fun(Url) ->
        ?assertMatch({error, _}, damage_schedule_templates:render(<<"http-uptime">>, P#{<<"target_url">> => Url}))
    end, [<<"file:///etc/passwd">>, <<"https://u:p@node.example.com/">>,
        <<"https://node.example.com/?secret=x">>, <<"https://node.example.com/#x">>,
        <<"https://node.example.com/\"\nThen injected">>, <<"https://{{secret}}/">>]),
    ?assertMatch({error, _}, damage_schedule_templates:render(<<"http-uptime">>, P#{<<"max_ms">> => 0})),
    ?assertMatch({error, _}, damage_schedule_templates:render(<<"http-uptime">>, P#{<<"max_ms">> => <<"3000">>})),
    ?assertMatch({error, _}, damage_schedule_templates:render(<<"tls-expiry">>, #{
        <<"authorized">> => true, <<"target_url">> => <<"http://node.example.com/">>})),
    ?assertMatch({error, _}, damage_schedule_templates:render(<<"node-exposure">>, P#{<<"target_url">> => <<"https://node.example.com/subpath">>})).

params(<<"ipfs-content">>) -> #{<<"authorized">> => true,
    <<"target_url">> => <<"https://gateway.example.com/ipfs/QmYwAPJzv5CZsnAzt8auVZRnGiRAxgaXj1uCAYY97HCUwM">>};
params(<<"content-canary">>) -> #{<<"authorized">> => true,
    <<"target_url">> => <<"https://node.example.com/">>, <<"contains">> => <<"Healthy">>};
params(_) -> #{<<"authorized">> => true, <<"target_url">> => <<"https://node.example.com/">>}.
