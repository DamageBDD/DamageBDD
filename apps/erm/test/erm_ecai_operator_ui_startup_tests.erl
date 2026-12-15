-module(erm_ecai_operator_ui_startup_tests).
-include_lib("eunit/include/eunit.hrl").

headless_failure_names_stage_without_leaking_detail_test()->with_mocks(fun()->
    meck:expect(erm_sup,start_gtknode4_on_demand,fun()->{error,{display_unavailable,<<"private detail">>}} end),
    Result=run_init(),
    ?assertMatch({stop,{operator_window_unavailable,#{stage:=gtk_start,reason:=display_unavailable}}},Result),
    ?assertEqual(nomatch,binary:match(term_to_binary(Result),<<"private detail">>))
end).

readiness_failure_is_distinct_from_startup_test()->with_mocks(fun()->
    meck:expect(gtknode4,await_ready,fun(_)->{error,timeout} end),
    ?assertMatch({stop,{operator_window_unavailable,#{stage:=gtk_ready,reason:=timeout}}},run_init())
end).

first_widget_error_is_preserved_and_partial_window_cleaned_test()->with_mocks(fun()->
    Parent=self(),
    meck:expect(gtkgs,create,fun(_,_,_)->{error,{create_failed,error,{unsupported_command,<<"secret backend reply">>},[]}} end),
    meck:expect(gtkgs,create,fun(_,Name,_,_)->Name end),
    meck:expect(gtkgs,destroy,fun(Name)->Parent!{destroyed,Name},ok end),
    Result=run_init(),
    ?assertMatch({stop,{operator_window_unavailable,#{stage:=widget_create,type:=frame,reason:=unsupported_command}}},Result),
    ?assertEqual(nomatch,binary:match(term_to_binary(Result),<<"secret backend reply">>)),
    receive {destroyed,ecai_ops_window}->ok after 500->error(partial_window_not_cleaned) end
end).

local_ui_status_never_returns_config_or_native_secrets_test()->
    Old=application:get_env(erm,gtknode4),Secret = <<"do-not-print-native-cookie-or-key">>,
    application:set_env(erm,gtknode4,[{enabled,false},{mode,local_cnode},{port,#{env=>Secret,cookie=>Secret}}]),
    P=spawn(fun()->fake_status(#{alive=>false,args=>Secret,env=>Secret,
        executable=>Secret,last_error=>{cnode_exit_status,Secret}}) end),
    true=register(gtknode4_port,P),
    try
        Status=erm_ecai_operator:ui_status(),
        ?assertMatch(#{boot_enabled:=false,mode:=local_cnode,
            native_port:=#{alive:=false,last_error:=cnode_exit_status}},Status),
        ?assertEqual(nomatch,binary:match(term_to_binary(Status),Secret)),
        ?assert(lists:all(fun is_boolean/1,maps:values(maps:get(display,Status))))
    after
        unregister(gtknode4_port),exit(P,kill),
        case Old of {ok,V}->application:set_env(erm,gtknode4,V);undefined->application:unset_env(erm,gtknode4) end
    end.

fake_status(Value)->receive
    {'$gen_call',From,status}->gen_server:reply(From,Value),fake_status(Value)
end.
run_init()->
    Parent=self(),Ref=make_ref(),spawn(fun()->Parent!{Ref,erm_ecai_operator_ui:init([])} end),
    receive {Ref,Result}->Result after 1000->error(init_did_not_return) end.
with_mocks(F)->
    Ms=[erm_sup,gtkgs,gtknode4],
    [ok=meck:new(M,[non_strict,no_link])||M<-Ms],
    meck:expect(erm_sup,start_gtknode4_on_demand,fun()->{ok,self()} end),
    meck:expect(gtknode4,await_ready,fun(_)->ok end),
    meck:expect(gtkgs,start,fun()->self() end),meck:expect(gtkgs,server,fun()->self() end),
    meck:expect(gtkgs,set_stylesheet,fun(_,_)->ok end),
    meck:expect(gtkgs,remove_stylesheet,fun(_)->ok end),meck:expect(gtkgs,destroy,fun(_)->ok end),
    try F() after [meck:unload(M)||M<-lists:reverse(Ms)] end.
