%% Actual gtkgs/controller protocol with the deterministic nonvisual backend.
%% Only the remote operator adapter is mocked; this does not test GTK pixels.
-module(erm_ecai_operator_protocol_tests).
-behaviour(gtknode4_backend).
-export([init/1,handle_command/2,handle_cast/2,terminate/2]).
-include_lib("eunit/include/eunit.hrl").

native_protocol_operator_window_test_()->{timeout,20,fun window_contract/0}.
native_without_dialog_command_test_()->{timeout,20,fun fallback_contract/0}.
disabled_boot_operator_window_test_()->{timeout,20,fun disabled_boot_window/0}.

disabled_boot_window()->
    Env=[{K,application:get_env(erm,K)}||K<-[log_to_file,enabled,gtknode4]],
    application:set_env(erm,log_to_file,false),application:set_env(erm,enabled,false),
    Config=#{enabled=>false,mode=>fake,gs=>#{test_mode=>true}},
    application:set_env(erm,gtknode4,Config),
    ok=meck:new(erm_ecai_operator,[non_strict,no_link]),
    meck:expect(erm_ecai_operator,default_profile,fun()->"/private/recovery-grant.config" end),
    meck:expect(erm_ecai_operator,snapshot,fun snapshot/0),
    meck:expect(erm_ecai_operator,owner_status,fun()->#{authorized=>false} end),
    {ok,Sup}=erm_sup:start_link(),unlink(Sup),
    try
        ?assertEqual(undefined,whereis(gtknode4)),
        {ok,P}=erm_ecai_operator_ui:start_link(),
        try
            wait(fun()->maps:get(fresh,sys:get_state(P)) end),
            {running,GtkSup}=erm_sup:gtknode4_status(),
            ?assertEqual({ok,GtkSup},erm_sup:sync_gtknode4()),
            ?assertEqual({ok,Config},application:get_env(erm,gtknode4)),
            ?assertEqual(true,gtkgs:read(maps:get(window,sys:get_state(P)),map))
        after gen_server:stop(P) end
    after
        erm_sup:stop_gtknode4(),gen_server:stop(Sup),meck:unload(erm_ecai_operator),
        [case V of {ok,X}->application:set_env(erm,K,X);undefined->application:unset_env(erm,K) end||{K,V}<-Env]
    end.

fallback_contract()->
    OldLog=application:get_env(erm,log_to_file),application:set_env(erm,log_to_file,false),
    ok=meck:new(erm_ecai_operator,[non_strict,no_link]),
    meck:expect(erm_ecai_operator,default_profile,fun()->"/private/recovery-grant.config" end),
    meck:expect(erm_ecai_operator,snapshot,fun snapshot/0),
    meck:expect(erm_ecai_operator,owner_status,fun()->#{authorized=>true} end),
    meck:expect(erm_ecai_operator,update_budget,fun(_,_,_)->{ok,#{revision=>2}} end),
    {ok,Sup}=gtknode4_sup:start_link(#{mode=>fake,backend=>?MODULE,gs=>#{test_mode=>true}}),unlink(Sup),
    try
        {ok,P}=erm_ecai_operator_ui:start_link(),
        try
            wait(fun()->maps:get(fresh,sys:get_state(P)) end),
            Window=maps:get(window,sys:get_state(P)),Refs=collect(Window,#{}),
            ok=gtkgs:config(maps:get(ecai_ops_retry_limit,Refs),{text,<<"100">>}),
            ok=gtkgs:config(maps:get(ecai_ops_action_limit,Refs),{text,<<"200">>}),
            Save=maps:get(ecai_ops_budget_save,Refs),
            ok=gtkgs:inject(Save,click,#{}),
            wait(fun()->named(P,ecai_ops_confirm_cancel)=/=undefined end),
            ?assertNotEqual(nomatch,binary:match(gtkgs:read(named(P,ecai_ops_confirm_text),text),<<"100">>)),
            ok=gtkgs:inject(named(P,ecai_ops_confirm_cancel),click,#{}),
            wait(fun()->named(P,ecai_ops_confirm_window)=:=undefined end),
            ?assertEqual(0,meck:num_calls(erm_ecai_operator,update_budget,'_')),
            ok=gtkgs:inject(Save,click,#{}),
            wait(fun()->named(P,ecai_ops_confirm_approve)=/=undefined end),
            ok=gtkgs:inject(named(P,ecai_ops_confirm_approve),click,#{}),
            wait(fun()->meck:num_calls(erm_ecai_operator,update_budget,'_')=:=1 end),
            wait(fun()->maps:get(action,sys:get_state(P))=:=undefined end),
            ?assertEqual(undefined,named(P,ecai_ops_confirm_window)),
            ?assertEqual(true,gtkgs:read(Window,enable))
        after gen_server:stop(P) end
    after
        gen_server:stop(Sup),meck:unload(erm_ecai_operator),
        case OldLog of {ok,V}->application:set_env(erm,log_to_file,V);undefined->application:unset_env(erm,log_to_file) end
    end.

%% Introspect the real logical registry in tests; names are owner-scoped.
named(Owner,Name)->
    Names=element(6,sys:get_state(gtkgs)),
    case maps:get({Owner,Name},Names,undefined) of
        undefined->undefined;Id->{gtkgs_ref,gtkgs:server(),Id}
    end.

window_contract()->
    OldLog=application:get_env(erm,log_to_file),
    application:set_env(erm,log_to_file,false),
    ok=meck:new(erm_ecai_operator,[non_strict,no_link]),
    meck:expect(erm_ecai_operator,default_profile,fun()->"/private/recovery-grant.config" end),
    meck:expect(erm_ecai_operator,snapshot,fun snapshot/0),
    meck:expect(erm_ecai_operator,owner_status,fun()->#{authorized=>true} end),
    meck:expect(erm_ecai_operator,update_budget,fun(_,_,_)->error(unexpected_mutation) end),
    {ok,Sup}=gtknode4_sup:start_link(#{mode=>fake,gs=>#{test_mode=>true}}),unlink(Sup),
    try
        {ok,P}=erm_ecai_operator_ui:start_link(),
        try
            wait(fun()->maps:get(fresh,sys:get_state(P)) end),
            Window=maps:get(window,sys:get_state(P)),Refs=collect(Window,#{}),
            Ref=fun(N)->maps:get(N,Refs) end,
            ?assertEqual(<<"10">>,gtkgs:read(Ref(ecai_ops_retry_limit),text)),
            ?assertNotEqual(nomatch,binary:match(gtkgs:read(Ref(ecai_ops_budget_card),label),<<"0 remaining">>)),
            ok=gtkgs:inject(Ref(ecai_ops_tab_approvals),click,#{}),
            wait(fun()->maps:get(tab,sys:get_state(P))=:=approvals end),
            ?assertEqual(true,gtkgs:read(Ref(ecai_ops_page_approvals),map)),
            ?assertEqual(false,gtkgs:read(Ref(ecai_ops_page_status),map)),
            ok=gtkgs:inject(Ref(ecai_ops_tab_providers),click,#{}),
            wait(fun()->maps:get(tab,sys:get_state(P))=:=providers end),
            ?assertEqual(true,gtkgs:read(Ref(ecai_ops_page_providers),map)),
            ok=gtkgs:config(Ref(ecai_ops_retry_limit),{text,<<"100">>}),
            ok=gtkgs:config(Ref(ecai_ops_action_limit),{text,<<"200">>}),
            Cursor=gtkgs:event_cursor(),
            ok=gtkgs:inject(Ref(ecai_ops_budget_save),click,#{}),
            {ok,Closed}=gtkgs:await_event(Window,dialog_closed,Cursor,2000),
            ?assertEqual(no,maps:get(response,maps:get(payload,Closed))),
            ?assertEqual(0,meck:num_calls(erm_ecai_operator,update_budget,'_')),
            ok=gtkgs:inject(Ref(ecai_ops_refresh),click,#{}),
            wait(fun()->meck:num_calls(erm_ecai_operator,snapshot,[])>=2 end),
            wait(fun()->maps:get(refresh,sys:get_state(P))=:=undefined end),
            ?assertEqual(<<"100">>,gtkgs:read(Ref(ecai_ops_retry_limit),text)),
            ?assertEqual({error,visual_capture_requires_real_backend},gtkgs:snapshot(Window))
        after gen_server:stop(P) end
    after
        gen_server:stop(Sup),meck:unload(erm_ecai_operator),
        case OldLog of {ok,V}->application:set_env(erm,log_to_file,V);undefined->application:unset_env(erm,log_to_file) end
    end.

collect(Ref,Acc)->
    {ok,#{logical:=Logical}}=gtkgs:inspect(Ref),
    Next=case maps:get(name,Logical,undefined) of undefined->Acc;N->Acc#{N=>Ref} end,
    lists:foldl(fun collect/2,Next,gtkgs:read(Ref,children)).
wait(F)->wait(F,200).
wait(_,0)->error(condition_timeout);
wait(F,N)->case F() of true->ok;_->timer:sleep(10),wait(F,N-1) end.
snapshot()->
    #{node=>node(),grant=>{ok,#{id=><<"owner">>,revision=>1,owner=><<"local-owner">>,
        scope=>#{node=>atom_to_binary(node(),utf8)},actions=>#{inference_retry=>true},
        limits=>#{inference_retry_daily=>10,daily_actions=>100},recovery=>#{}}},
      doctor=>#{services=>#{ecai_autonomy_controller=>true},active_leases=>0,
        enabled_providers=>[],startup_saved=>true,full_automation=>#{ready=>false},
        controller=>#{paused=>false,authorization=>#{budgets=>[#{grant_id=><<"owner">>,
            inference_retry_daily=>#{used=>10,limit=>10,remaining=>0}}]}}},
      providers=>#{revision=>1,connections=>[],pool=>#{}},jobs=>{ok,[]},journal=>#{sequence=>0}}.

%% The attached native C node has widget commands but no message_dialog command.
%% Model exactly that capability gap while retaining the actual GS registry.
init(Opts)->gtknode4_fake:init(Opts).
handle_command({message_dialog,_,_,_,_},S)->{reply,{error,unsupported_command},S};
handle_command(C,S)->gtknode4_fake:handle_command(C,S).
handle_cast(C,S)->gtknode4_fake:handle_cast(C,S).
terminate(R,S)->gtknode4_fake:terminate(R,S).
