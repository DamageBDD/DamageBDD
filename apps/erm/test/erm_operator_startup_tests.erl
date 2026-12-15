%% The parent supervisor is real. Only the native child stack is replaced by
%% an empty supervised fixture, so these tests never open a display or socket.
-module(erm_operator_startup_tests).
-include_lib("eunit/include/eunit.hrl").
-export([init/1]).

current_supervisor_default_and_ui_diagnostic_agree_test()->fixture(fun()->
    Config=#{mode=>fake,allow_headless=>true},
    application:set_env(erm,gtknode4,Config),
    ?assertEqual(run,erm_sup:gtknode4_run_decision(Config)),
    ?assertMatch(#{boot_enabled:=true},erm_ecai_operator:ui_status()),
    {ok,Pid}=erm_sup:sync_gtknode4(),
    ?assertEqual({running,Pid},erm_sup:gtknode4_status()),
    ?assertEqual({ok,Config},application:get_env(erm,gtknode4))
end).

explicit_start_preserves_disabled_boot_config_and_reconcile_test()->fixture(fun()->
    Config=[{enabled,false},{mode,fake},{port,[{test_mode,false}]},
            {gs,[{backend_timeout,3210}]}],
    application:set_env(erm,gtknode4,Config),
    ?assertEqual({error,disabled},erm_sup:start_gtknode4()),
    ?assertEqual(ok,erm_sup:sync_gtknode4()),
    ?assertEqual(stopped,erm_sup:gtknode4_status()),
    {ok,Pid}=erm_sup:start_gtknode4_on_demand(),
    ?assertEqual({ok,Config},application:get_env(erm,gtknode4)),
    ?assert(meck:called(gtknode4_sup,start_link,[maps:remove(enabled,maps:from_list(Config))])),
    ?assertEqual({ok,Pid},erm_sup:sync_gtknode4()),
    ?assertEqual({ok,Pid},erm_sup:start_gtknode4_on_demand()),
    ?assertEqual(1,meck:num_calls(gtknode4_sup,start_link,'_')),
    ?assertEqual(ok,erm_sup:stop_gtknode4()),
    ?assertEqual(ok,erm_sup:sync_gtknode4()),
    ?assertEqual(stopped,erm_sup:gtknode4_status()),
    ?assertEqual({ok,Config},application:get_env(erm,gtknode4))
end).

ordinary_sync_still_stops_unrequested_disabled_stack_test()->fixture(fun()->
    application:set_env(erm,gtknode4,#{enabled=>true,mode=>fake,allow_headless=>true}),
    {ok,_}=erm_sup:start_gtknode4(),
    application:set_env(erm,gtknode4,#{enabled=>false,mode=>fake}),
    ?assertEqual(ok,erm_sup:sync_gtknode4()),
    ?assertEqual(stopped,erm_sup:gtknode4_status())
end).

local_headless_request_does_not_fabricate_display_test()->fixture(fun()->
    Config=#{enabled=>false,mode=>local_cnode},application:set_env(erm,gtknode4,Config),
    ?assertEqual({error,display_unavailable},erm_sup:start_gtknode4_on_demand()),
    ?assertEqual(0,meck:num_calls(gtknode4_sup,start_link,'_')),
    ?assertEqual(stopped,erm_sup:gtknode4_status()),
    ?assertEqual([false,false,false],[os:getenv(K)||K<-display_keys()]),
    ?assertEqual({ok,Config},application:get_env(erm,gtknode4))
end).

explicit_allow_headless_and_external_transport_are_preserved_test()->fixture(fun()->
    Config=#{enabled=>false,mode=>local_cnode,allow_headless=>true,
             port=>#{executable=>"/configured/gtknode4"}},
    application:set_env(erm,gtknode4,Config),
    {ok,Pid}=erm_sup:start_gtknode4_on_demand(),
    ?assertEqual({running,Pid},erm_sup:gtknode4_status()),
    ?assertEqual(ok,erm_sup:stop_gtknode4()),
    External=#{enabled=>true,mode=>external_cnode,
               controller=>#{endpoint=>{gtknode4,'gtk@trusted'}}},
    application:set_env(erm,gtknode4,External),
    {ok,Remote}=erm_sup:start_gtknode4_on_demand(),
    ?assertEqual({ok,Remote},erm_sup:sync_gtknode4()),
    ?assert(meck:called(gtknode4_sup,start_link,[maps:remove(enabled,External)])),
    ?assertEqual({ok,External},application:get_env(erm,gtknode4))
end).

existing_managed_session_is_reused_without_local_display_test()->fixture(fun()->
    application:set_env(erm,gtknode4,#{enabled=>true,allow_headless=>true}),
    {ok,Pid}=erm_sup:start_gtknode4(),
    application:set_env(erm,gtknode4,#{enabled=>false,mode=>local_cnode}),
    ?assertEqual({ok,Pid},erm_sup:start_gtknode4_on_demand()),
    ?assertEqual(1,meck:num_calls(gtknode4_sup,start_link,'_')),
    ?assertEqual({ok,Pid},erm_sup:sync_gtknode4())
end).

on_demand_lease_does_not_cross_supervisor_restart_test()->fixture(fun()->
    application:set_env(erm,gtknode4,#{enabled=>false,mode=>fake}),
    {ok,_}=erm_sup:start_gtknode4_on_demand(),
    gen_server:stop(whereis(erm_sup)),
    {ok,Next}=erm_sup:start_link(),unlink(Next),
    ?assertEqual(ok,erm_sup:sync_gtknode4()),
    ?assertEqual(stopped,erm_sup:gtknode4_status()),
    ?assertEqual(1,meck:num_calls(gtknode4_sup,start_link,'_')),
    {ok,_}=erm_sup:start_gtknode4_on_demand(),
    ?assertEqual(2,meck:num_calls(gtknode4_sup,start_link,'_'))
end).

invalid_mode_and_missing_supervisor_return_clear_errors_test()->fixture(fun()->
    application:set_env(erm,gtknode4,#{enabled=>false,mode=>invalid}),
    ?assertEqual({error,invalid_gtknode4_mode},erm_sup:start_gtknode4_on_demand()),
    gen_server:stop(whereis(erm_sup)),
    ?assertEqual({error,erm_sup_not_running},erm_sup:start_gtknode4_on_demand()),
    ?assertEqual(0,meck:num_calls(gtknode4_sup,start_link,'_'))
end).

reconciliation_does_not_cancel_in_progress_explicit_start_test()->fixture(fun()->
    application:set_env(erm,gtknode4,#{enabled=>false,mode=>fake}),Parent=self(),
    meck:expect(gtknode4_sup,start_link,fun(_)->
        Parent!{child_starting,self()},
        receive continue_start->supervisor:start_link({local,gtknode4_sup},?MODULE,[])
        after 2000->error(test_start_timeout) end
    end),
    Caller=spawn(fun()->Parent!{started,erm_sup:start_gtknode4_on_demand()} end),
    receive {child_starting,Starting}->
        ?assert(is_process_alive(Caller)),
        ?assertEqual(ok,erm_sup:sync_gtknode4()),
        Starting!continue_start
    after 2000->error(test_child_did_not_start) end,
    receive {started,{ok,Pid}}->?assertEqual({ok,Pid},erm_sup:sync_gtknode4())
    after 2000->error(test_start_did_not_complete) end
end).

failed_start_does_not_leave_a_reconciliation_lease_test()->fixture(fun()->
    application:set_env(erm,gtknode4,#{enabled=>false,mode=>fake}),
    meck:expect(gtknode4_sup,start_link,fun(_)->{error,test_child_start_failed} end),
    ?assertMatch({error,_},erm_sup:start_gtknode4_on_demand()),
    ?assertEqual(ok,erm_sup:sync_gtknode4()),
    ?assertEqual(stopped,erm_sup:gtknode4_status()),
    ?assertEqual(undefined,persistent_term:get({erm_sup,gtknode4_on_demand},undefined))
end).

init([])->{ok,{#{strategy=>one_for_one,intensity=>1,period=>5},[]}}.
fixture(F)->
    Env=[{K,application:get_env(erm,K)}||K<-[enabled,gtknode4]],
    Display=[{K,os:getenv(K)}||K<-display_keys()],
    [os:unsetenv(K)||{K,_}<-Display],
    application:set_env(erm,enabled,false),
    ok=meck:new(gtknode4_sup,[non_strict,no_link]),
    meck:expect(gtknode4_sup,start_link,fun(_)->supervisor:start_link({local,gtknode4_sup},?MODULE,[]) end),
    {ok,Sup}=erm_sup:start_link(),unlink(Sup),
    try F()
    after
        erm_sup:stop_gtknode4(),
        case whereis(erm_sup) of undefined->ok;P->gen_server:stop(P) end,
        meck:unload(gtknode4_sup),
        [case V of undefined->application:unset_env(erm,K);{ok,X}->application:set_env(erm,K,X) end||{K,V}<-Env],
        [case V of false->os:unsetenv(K);_->os:putenv(K,V) end||{K,V}<-Display]
    end.
display_keys()->["DISPLAY","WAYLAND_DISPLAY","MIR_SOCKET"].
