-module(erm_ecai_operator_tests).
-include_lib("eunit/include/eunit.hrl").

missing_or_wrong_capability_keeps_ui_read_only_test()->fixture(fun(_Dir,Proof)->
    application:set_env(erm,autonomy_owner_token_file,"/missing/operator-owner.cap"),
    ?assertMatch(#{authorized:=false,available:=false},erm_ecai_operator:owner_status()),
    ?assertEqual({error,private_owner_capability_file_required},erm_ecai_operator:control(run_now)),
    ?assertEqual(0,meck:num_calls(ecai_autonomy_console,control,'_')),
    application:unset_env(erm,autonomy_owner_token_file),
    meck:expect(ecai_autonomy_console,owner_status,fun(P)->
        ?assertEqual(Proof,P),{error,owner_capability_required} end),
    ?assertMatch(#{authorized:=false,available:=true,reason:=owner_capability_required},
        erm_ecai_operator:owner_status())
end).

capability_is_private_and_proof_is_never_returned_test()->fixture(fun(_Dir,Proof)->
    {ok,File}=application:get_env(ecai,autonomy_owner_token_file),
    ok=file:change_mode(File,8#644),
    ?assertMatch(#{authorized:=false,available:=false},erm_ecai_operator:owner_status()),
    ok=file:change_mode(File,8#600),
    meck:expect(ecai_autonomy_console,owner_status,fun(P)->?assertEqual(Proof,P),ok end),
    Status=erm_ecai_operator:owner_status(),
    ?assertMatch(#{authorized:=true},Status),
    ?assertEqual(nomatch,binary:match(term_to_binary(Status),Proof)),
    meck:expect(ecai_autonomy_console,update_budget,fun(Id,Rev,Limits,P)->
        ?assertEqual(Proof,P),?assertEqual(<<"owner">>,Id),?assertEqual(2,Rev),
        ?assertEqual(#{inference_retry_daily=>100},Limits),{ok,#{revision=>3}} end),
    ?assertEqual({ok,#{revision=>3}},erm_ecai_operator:update_budget(
        <<"owner">>,2,#{inference_retry_daily=>100}))
end).

profile_approval_is_bound_to_reviewed_bytes_test()->fixture(fun(Dir,Proof)->
    File=filename:join(Dir,"grant.config"),G=#{id=><<"owner">>,owner=><<"operator">>},
    ok=file:write_file(File,io_lib:format("~tp.~n",[G])),ok=file:change_mode(File,8#600),
    meck:expect(ecai_autonomy_console,preview_grant,fun(Got)->{ok,Got} end),
    {ok,#{grant:=G,sha256:=Hash}}=erm_ecai_operator:preview_profile(File),
    meck:expect(ecai_autonomy_console,approve,fun(Got,Rev,P)->
        ?assertEqual(G,Got),?assertEqual(2,Rev),?assertEqual(Proof,P),{ok,#{revision=>3}} end),
    ?assertEqual({ok,#{revision=>3}},erm_ecai_operator:approve_profile(File,2,Hash)),
    ok=file:write_file(File,io_lib:format("~tp.~n",[G#{owner=><<"changed">>}])),
    ?assertEqual({error,profile_changed_since_preview},erm_ecai_operator:approve_profile(File,2,Hash)),
    ?assertEqual(1,meck:num_calls(ecai_autonomy_console,approve,'_'))
end).

unsupported_target_and_operation_do_not_dispatch_test()->fixture(fun(_Dir,_Proof)->
    ?assertEqual({error,unsupported_operation},erm_ecai_operator:control(install_os_package)),
    application:set_env(erm,autonomy_damage_node,<<"untrusted@input">>),
    ?assertEqual({error,configured_node_atom_required},erm_ecai_operator:snapshot()),
    ?assertEqual([],meck:history(ecai_autonomy_console))
end).

fixture(F)->
    Dir="/tmp/erm-operator-adapter-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    File=filename:join([Dir,"keys","owner.cap"]),Proof=crypto:strong_rand_bytes(32),
    ok=filelib:ensure_dir(File),ok=file:write_file(File,Proof),ok=file:change_mode(File,8#600),
    Env=[{erm,autonomy_damage_node},{erm,autonomy_owner_token_file},{ecai,autonomy_owner_token_file}],
    Old=[{A,K,application:get_env(A,K)}||{A,K}<-Env],
    application:set_env(erm,autonomy_damage_node,node()),
    application:unset_env(erm,autonomy_owner_token_file),
    application:set_env(ecai,autonomy_owner_token_file,File),
    ok=meck:new(ecai_autonomy_console,[non_strict,no_link]),
    try F(Dir,Proof)
    after meck:unload(ecai_autonomy_console),
        lists:foreach(fun({A,K,{ok,V}})->application:set_env(A,K,V);
                         ({A,K,undefined})->application:unset_env(A,K) end,Old),
        file:del_dir_r(Dir)
    end.
