-module(ecai_autonomy_bootstrap_tests).
-include_lib("eunit/include/eunit.hrl").

rejects_unrelated_or_executable_settings_test()->
    ?assertMatch({error,_},ecai_autonomy_bootstrap:validate(#{node_admins=>[<<"attacker">>]})),
    ?assertMatch({error,_},ecai_autonomy_bootstrap:validate(#{autonomy_git=>#{f=>fun()->ok end}})),
    ?assertMatch({error,_},ecai_autonomy_bootstrap:validate(#{autonomy_state_root=>"relative"})),
    ?assertEqual(ok,ecai_autonomy_bootstrap:validate(#{autonomy_recovery_enabled=>true,
        autonomy_git=>#{git_env=>[{"PATH","/usr/bin"}]}})).

private_persistence_and_restart_loading_test()->fixture(fun(Root)->
    ?assertEqual(ok,ecai_autonomy_bootstrap:load()),
    C=#{autonomy_enabled=>false,autonomy_recovery_enabled=>true,autonomy_state_root=>Root},
    ok=ecai_autonomy_bootstrap:save(C),
    ?assertEqual({ok,C},ecai_autonomy_bootstrap:read()),
    ok=ecai_autonomy_bootstrap:load(),
    ?assertEqual({ok,true},application:get_env(ecai,autonomy_recovery_enabled)),
    {ok,File}=ecai_autonomy_bootstrap:path(),
    ok=file:change_mode(File,8#644),
    ?assertEqual({error,unsafe_autonomy_bootstrap_file},ecai_autonomy_bootstrap:load()),
    ?assertMatch({error,_},ecai_autonomy_bootstrap:save(C))
end).

malformed_bootstrap_does_not_apply_partial_changes_test()->fixture(fun(_Root)->
    {ok,File}=ecai_autonomy_bootstrap:path(),
    ok=file:write_file(File,<<"#{autonomy_enabled => true, node_admins => []}.\n">>),
    ok=file:change_mode(File,8#600),
    application:set_env(ecai,autonomy_enabled,false),
    ?assertMatch({error,_},ecai_autonomy_bootstrap:load()),
    ?assertEqual(false,application:get_env(ecai,autonomy_enabled,false))
end).

fixture(F)->
    Root="/tmp/ecai-bootstrap-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    ok=filelib:ensure_dir(filename:join([Root,"runtime","keep"])),
    Old=application:get_all_env(ecai),
    ok=meck:new(ecai_code_paths,[passthrough,no_link]),
    ok=meck:expect(ecai_code_paths,state_root,fun()->{ok,Root} end),
    try F(Root) after meck:unload(ecai_code_paths),
        [application:unset_env(ecai,K)||{K,_}<-application:get_all_env(ecai)],
        [application:set_env(ecai,K,V)||{K,V}<-Old],file:del_dir_r(Root) end.
