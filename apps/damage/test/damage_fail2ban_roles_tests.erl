-module(damage_fail2ban_roles_tests).

-include_lib("eunit/include/eunit.hrl").

fail2ban_module_roles_test() ->
    %% Discover all installed Fail2ban adapters and the journal monitor they use.
    Modules = [M || M <- damage_utils:loaded_steps(),
                    M =:= steps_journald orelse lists:prefix("steps_fail2ban", atom_to_list(M))],
    Required = [steps_fail2ban, steps_fail2ban_es, steps_fail2ban_zh, steps_fail2ban_sshd, steps_journald],
    ?assertEqual([], Required -- Modules),
    Admin = <<"ak_test_fail2ban_admin">>,
    User = <<"ak_test_fail2ban_user">>,
    Previous = application:get_env(damage, node_admins),
    try
        ok = application:set_env(damage, node_admins, [Admin]),
        lists:foreach(fun(Module) ->
            ?assertEqual({Module, [node_admin]}, {Module, steps_utils:step_module_roles(Module)}),
            ?assert(steps_utils:step_module_allowed(Module, #{public_key => Admin})),
            ?assertNot(steps_utils:step_module_allowed(Module, #{})),
            ?assertNot(steps_utils:step_module_allowed(Module, #{public_key => <<>>})),
            ?assertNot(steps_utils:step_module_allowed(Module, #{public_key => User})),
            ?assertNot(steps_utils:step_module_allowed(Module, #{
                public_key => User, roles => [node_admin], node_admin => true
            }))
        end, Modules),
        ok = application:set_env(damage, node_admins, []),
        lists:foreach(fun(Module) ->
            ?assertNot(steps_utils:step_module_allowed(Module, #{public_key => Admin})),
            ?assertNot(steps_utils:step_module_allowed(Module, #{public_key => <<>>, roles => [node_admin]})),
            ?assertNot(steps_utils:step_module_allowed(Module, #{roles => [node_admin]}))
        end, Modules)
    after
        case Previous of
            undefined -> application:unset_env(damage, node_admins);
            {ok, Existing} -> application:set_env(damage, node_admins, Existing)
        end
    end.

missing_module_attributes_fail_closed_test() ->
    Fixture = damage_roles_test_fixture,
    Forms = [{attribute, 1, module, Fixture}, {attribute, 2, damage_roles, [node_admin]}],
    {ok, Fixture, Beam} = compile:forms(Forms, [binary]),
    {ok, {Fixture, Stripped}} = beam_lib:strip(Beam),
    try
        {module, Fixture} = code:load_binary(Fixture, "damage_roles_test_fixture.beam", Stripped),
        ?assertEqual([], Fixture:module_info(attributes)),
        ?assertEqual(unavailable, steps_utils:step_module_roles(Fixture)),
        ?assertNot(steps_utils:step_module_allowed(Fixture, #{})),
        ?assertEqual([], steps_utils:step_module_roles(steps_utils)),
        ?assert(steps_utils:step_module_allowed(steps_utils, #{}))
    after
        code:delete(Fixture),
        code:purge(Fixture)
    end.
