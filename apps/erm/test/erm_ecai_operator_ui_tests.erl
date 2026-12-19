-module(erm_ecai_operator_ui_tests).
-include_lib("eunit/include/eunit.hrl").

budget_and_provider_inputs_are_bounded_test()->
    ?assertEqual({ok,#{inference_retry_daily=>100,daily_actions=>200}},
        erm_ecai_operator_ui:parse_budget(#{inference_retry_daily=><<"100">>,daily_actions=><<"200">>})),
    ?assertMatch({error,_},erm_ecai_operator_ui:parse_budget(
        #{inference_retry_daily=><<"200">>,daily_actions=><<"100">>})),
    ?assertMatch({error,_},erm_ecai_operator_ui:parse_budget(
        #{inference_retry_daily=><<"-1">>,daily_actions=><<"100">>})),
    F=#{<<"enabled">>=>true,<<"default_model">>=><<"model">>,<<"models">>=><<"all">>,
        <<"roles">>=><<"patch, audit">>,<<"max_inflight">>=><<"3">>,<<"weight">>=><<"1">>,
        <<"timeout_ms">>=><<"600000">>,<<"connect_timeout_ms">>=><<"10000">>},
    ?assertMatch({ok,#{<<"roles">>:=[<<"audit">>,<<"patch">>]}},erm_ecai_operator_ui:parse_provider(F)),
    ?assertMatch({error,_},erm_ecai_operator_ui:parse_provider(F#{<<"roles">>=><<"anything">>})),
    ?assertMatch({error,_},erm_ecai_operator_ui:parse_provider(F#{<<"max_inflight">>=><<"1000">>})).

missing_doctor_does_not_claim_running_controller_test()->
    Text=erm_ecai_operator_ui:status_text(#{doctor=>{error,service_unavailable}}),
    ?assertNotEqual(nomatch,binary:match(Text,<<"Doctor unavailable">>)),
    ?assertNotEqual(nomatch,binary:match(Text,<<"Controller: unknown">>)),
    ?assertEqual(nomatch,binary:match(Text,<<"Controller: running">>)).

refresh_is_coalesced_and_does_not_block_window_test()->fixture(fun(T,P)->
    putv(T,snapshot_wait,true),P!poll,
    receive {snapshot_wait,Worker}->
        [P!poll||_<-lists:seq(1,5)],
        ?assertEqual(ok,gen_server:call(P,show,500)),
        ?assertEqual(2,count(T,snapshot)),
        Worker!continue,putv(T,snapshot_wait,false),wait_refresh(P)
    after 1000->error(snapshot_did_not_start) end
end).

budget_draft_survives_refresh_and_stale_revision_is_blocked_test()->fixture(fun(T,P)->
    settext(T,ecai_ops_retry_limit,<<"100">>),settext(T,ecai_ops_action_limit,<<"200">>),
    S0=getv(T,snapshot),{ok,G}=maps:get(grant,S0),putv(T,snapshot,S0#{grant=>{ok,G#{revision=>2}}}),
    refresh(P),
    ?assertEqual(<<"100">>,gettext(T,ecai_ops_retry_limit)),
    ?assertEqual(true,maps:get(budget_stale,sys:get_state(P))),
    click(P,ecai_ops_budget_save),sync(P),
    ?assertEqual(0,count(T,dialog)),?assertEqual(0,count(T,budget)),
    click(P,ecai_ops_budget_reload),sync(P),
    ?assertEqual(<<"10">>,gettext(T,ecai_ops_retry_limit)),
    ?assertEqual(false,maps:get(budget_stale,sys:get_state(P)))
end).

budget_review_is_once_and_preserves_authorization_notice_test()->fixture(fun(T,P)->
    settext(T,ecai_ops_retry_limit,<<"100">>),settext(T,ecai_ops_action_limit,<<"200">>),
    click(P,ecai_ops_budget_save),wait(fun()->count(T,budget)=:=1 end),wait_action(P),wait_refresh(P),
    ?assertEqual(1,count(T,dialog)),
    ?assertMatch({<<"owner">>,1,#{inference_retry_daily:=100,daily_actions:=200}},getv(T,budget_args)),
    ?assertEqual(true,maps:get(external_warning,sys:get_state(P))),
    ?assertNotEqual(<<>>,gettext(T,ecai_ops_external_notice)),
    refresh(P),?assertNotEqual(<<>>,gettext(T,ecai_ops_external_notice)),
    click(P,ecai_ops_budget_save),sync(P),
    ?assertEqual(1,count(T,budget)),?assertEqual(1,count(T,dialog))
end).

old_refresh_cannot_reload_pre_mutation_budget_test()->fixture(fun(T,P)->
    putv(T,snapshot_wait,true),P!poll,
    receive {snapshot_wait,OldWorker}->
        putv(T,snapshot_wait,false),
        settext(T,ecai_ops_retry_limit,<<"100">>),settext(T,ecai_ops_action_limit,<<"200">>),
        click(P,ecai_ops_budget_save),wait(fun()->count(T,budget)=:=1 end),wait_action(P),wait_refresh(P),
        ?assertEqual(false,is_process_alive(OldWorker)),
        ?assertEqual(<<"100">>,gettext(T,ecai_ops_retry_limit)),
        ?assertMatch(#{revision:=2},maps:get(budget_base,sys:get_state(P)))
    after 1000->error(snapshot_did_not_start) end
end).

unknown_mutation_outcome_disables_edits_until_new_snapshot_test()->fixture(fun(T,P)->
    putv(T,budget_outcome,unknown),
    settext(T,ecai_ops_retry_limit,<<"100">>),settext(T,ecai_ops_action_limit,<<"200">>),
    click(P,ecai_ops_budget_save),
    receive {snapshot_wait,Worker}->
        ?assertEqual(false,maps:get(fresh,sys:get_state(P))),
        click(P,ecai_ops_budget_save),sync(P),
        ?assertEqual(1,count(T,budget)),?assertEqual(1,count(T,dialog)),
        putv(T,snapshot_wait,false),Worker!continue,wait_refresh(P)
    after 1000->error(post_action_snapshot_did_not_start) end
end).

read_only_owner_cannot_invoke_mutations_test()->fixture(fun(T,P)->
    putv(T,owner,#{authorized=>false,reason=>owner_capability_required}),refresh(P),
    [click(P,N)||N<-[ecai_ops_pause,ecai_ops_run,ecai_ops_resume,ecai_ops_revoke,
                      ecai_ops_budget_save,ecai_ops_provider_add,ecai_ops_provider_remove,ecai_ops_provider_apply,ecai_ops_provider_probe]],
    sync(P),?assertEqual(0,count(T,dialog)),?assertEqual(0,count(T,budget)),
    ?assertEqual(0,count(T,control)),?assertEqual(0,count(T,provider)),?assertEqual(0,count(T,probe))
end).

pool_removal_preserves_connection_test()->fixture(fun(T,P)->
    click(P,ecai_ops_provider_remove),
    wait(fun()->count(T,provider)=:=1 end),wait_action(P),
    {<<"ollama_pro">>,1,Edits}=getv(T,provider_args),
    ?assertEqual(false,maps:get(<<"enabled">>,Edits)),
    ?assertNot(maps:is_key(<<"host">>,Edits)),
    ?assertEqual(1,count(T,dialog))
end).

add_to_pool_reviews_scope_test()->fixture(fun(T,P)->
    Snap=getv(T,snapshot),Registry=maps:get(providers,Snap),
    Disabled=(provider())#{<<"enabled">>=>false},
    putv(T,snapshot,Snap#{providers=>Registry#{connections=>[Disabled],revision=>2}}),
    refresh(P),click(P,ecai_ops_provider_reload),sync(P),
    settext(T,ecai_ops_roles,<<"chat">>),
    click(P,ecai_ops_provider_add),
    wait(fun()->count(T,provider)=:=1 end),wait_action(P),
    ?assertMatch({<<"ollama_pro">>,2,#{<<"enabled">>:=true,<<"roles">>:=[<<"chat">>]}},
                 getv(T,provider_args)),
    ?assertEqual(1,count(T,dialog))
end).

provider_unchanged_has_no_dialog_and_stale_draft_is_retained_test()->fixture(fun(T,P)->
    click(P,ecai_ops_provider_apply),sync(P),
    ?assertEqual(0,count(T,dialog)),?assertEqual(0,count(T,provider)),
    settext(T,ecai_ops_timeout,<<"700000">>),
    S0=getv(T,snapshot),Ps=maps:get(providers,S0),putv(T,snapshot,S0#{providers=>Ps#{revision=>2}}),
    refresh(P),?assertEqual(<<"700000">>,gettext(T,ecai_ops_timeout)),
    click(P,ecai_ops_provider_apply),sync(P),
    ?assertEqual(0,count(T,dialog)),?assertEqual(0,count(T,provider)),
    ?assertEqual(true,maps:get(provider_stale,sys:get_state(P)))
end).

provider_edit_is_reviewed_and_only_editable_values_cross_adapter_test()->fixture(fun(T,P)->
    settext(T,ecai_ops_timeout,<<"700000">>),click(P,ecai_ops_provider_apply),
    wait(fun()->count(T,provider)=:=1 end),wait_action(P),
    {<<"ollama_pro">>,1,Edits}=getv(T,provider_args),
    ?assertEqual(700000,maps:get(<<"timeout_ms">>,Edits)),
    ?assertEqual(false,maps:is_key(<<"credential_ref">>,Edits)),
    ?assertEqual(false,maps:is_key(<<"host">>,Edits)),
    ?assertEqual(1,count(T,dialog))
end).

profile_approval_is_bound_to_preview_bytes_and_existing_revision_test()->fixture(fun(T,P)->
    S0=getv(T,snapshot),D=maps:get(doctor,S0),C=maps:get(controller,D),A=maps:get(authorization,C),
    putv(T,snapshot,S0#{grant=>{error,no_active_grant},doctor=>D#{controller=>C#{authorization=>A#{
        grants=>[#{id=><<"owner">>,revision=>4,enabled=>false}]}}}}),refresh(P),
    settext(T,ecai_ops_profile_file,<<"/private/profile.config">>),click(P,ecai_ops_profile_preview),
    wait(fun()->maps:get(preview,sys:get_state(P))=/=undefined end),wait_action(P),
    click(P,ecai_ops_profile_approve),wait(fun()->count(T,approve)=:=1 end),wait_action(P),
    ?assertMatch({<<"/private/profile.config">>,4,<<_:512>>},getv(T,approve_args)),
    ?assertEqual(1,count(T,dialog))
end).

profile_review_displays_every_normalized_field_test()->fixture(fun(T,P)->
    G=(grant())#{enabled=>true,expires_at_ms=>1797206400000,protected_paths=>[<<"apps/ecai/src/protected.erl">>],
        build=>#{recipe_sha256=><<"recipe-digest">>,run_ct=>true},git=>#{},
        deployment=>#{environment=><<"local-development">>,allow_anchor_pending=>false},
        nft=>#{publish_public=>true,max_fee_aettos=>12345}},
    putv(T,preview_grant,G),click(P,ecai_ops_profile_preview),
    wait(fun()->maps:get(preview,sys:get_state(P))=/=undefined end),wait_action(P),
    Text=gettext(T,ecai_ops_profile_text),
    [ ?assertNotEqual(nomatch,binary:match(Text,Needle)) || Needle<-
        [<<"enabled:">>,<<"1797206400000">>,<<"protected.erl">>,<<"recipe-digest">>,
         <<"git:">>,<<"local-development">>,<<"publish_public">>,<<"12345">>,<<"Current limits:">>] ],
    click(P,ecai_ops_profile_approve),wait(fun()->count(T,approve)=:=1 end),wait_action(P),
    ?assertEqual(Text,getv(T,dialog_text))
end).

unchanged_profile_does_not_request_approval_again_test()->fixture(fun(T,P)->
    click(P,ecai_ops_profile_preview),
    wait(fun()->maps:get(preview,sys:get_state(P))=/=undefined end),wait_action(P),
    click(P,ecai_ops_profile_approve),sync(P),
    ?assertEqual(0,count(T,dialog)),?assertEqual(0,count(T,approve))
end).

cancellation_does_not_submit_budget_test()->fixture(fun(T,P)->
    putv(T,dialog_response,no),settext(T,ecai_ops_retry_limit,<<"100">>),
    settext(T,ecai_ops_action_limit,<<"200">>),click(P,ecai_ops_budget_save),sync(P),
    ?assertEqual(1,count(T,dialog)),?assertEqual(0,count(T,budget))
end).

fixture(F)->
    T=ets:new(ecai_operator_ui_test,[set,public]),Parent=self(),
    putv(T,snapshot,snapshot()),putv(T,owner,#{authorized=>true,reason=>authorized}),
    putv(T,snapshot_wait,false),putv(T,dialog_response,yes),putv(T,preview_grant,grant()),putv(T,budget_outcome,ok),
    Mocks=[gtkgs,gtknode4,erm_sup,erm_ecai_operator],
    [ok=meck:new(M,[non_strict,no_link])||M<-Mocks],
    meck:expect(erm_sup,start_gtknode4_on_demand,fun()->{ok,self()} end),
    meck:expect(gtknode4,await_ready,fun(_)->ok end),
    meck:expect(gtkgs,start,fun()->self() end),meck:expect(gtkgs,server,fun()->self() end),
    meck:expect(gtkgs,set_stylesheet,fun(_,_)->ok end),meck:expect(gtkgs,remove_stylesheet,fun(_)->ok end),
    meck:expect(gtkgs,create,fun(_Type,_Parent,Opts)->N=make_ref(),configure(T,N,Opts),N end),
    meck:expect(gtkgs,create,fun(_Type,N0,_Parent,Opts)->N=case N0 of undefined->make_ref();_->N0 end,configure(T,N,Opts),N end),
    meck:expect(gtkgs,config,fun(N,Opts)->configure(T,N,Opts),ok end),
    meck:expect(gtkgs,read,fun(N,K)->case ets:lookup(T,{widget,N,K}) of [{_,V}]->V;_-><<>> end end),
    meck:expect(gtkgs,destroy,fun(_)->ok end),
    meck:expect(gtkgs,message_dialog,fun(_,Message,_)->inc(T,dialog),putv(T,dialog_text,Message),getv(T,dialog_response) end),
    meck:expect(erm_ecai_operator,default_profile,fun()->"/private/profile.config" end),
    meck:expect(erm_ecai_operator,owner_status,fun()->getv(T,owner) end),
    meck:expect(erm_ecai_operator,snapshot,fun()->
        Captured=getv(T,snapshot),
        inc(T,snapshot),case getv(T,snapshot_wait) of true->Parent!{snapshot_wait,self()},receive continue->ok after 2000->error(test_snapshot_timeout) end;_->ok end,
        Captured
    end),
    meck:expect(erm_ecai_operator,update_budget,fun(Id,Rev,Values)->
        inc(T,budget),putv(T,budget_args,{Id,Rev,Values}),
        case getv(T,budget_outcome) of
            unknown->putv(T,snapshot_wait,true),{error,operation_outcome_unknown};
            ok->
                S=getv(T,snapshot),{ok,G}=maps:get(grant,S),
                putv(T,snapshot,S#{grant=>{ok,G#{revision=>Rev+1,limits=>maps:merge(maps:get(limits,G),Values)}}}),
                {ok,#{revision=>Rev+1,external_authorization_refresh_required=>true}}
        end
    end),
    meck:expect(erm_ecai_operator,update_provider,fun(Id,Rev,Edits)->
        inc(T,provider),putv(T,provider_args,{Id,Rev,Edits}),
        {ok,#{revision=>Rev+1}}
    end),
    meck:expect(erm_ecai_operator,control,fun(_)->inc(T,control),ok end),
    meck:expect(erm_ecai_operator,revoke,fun(_,_)->inc(T,revoke),{ok,#{}} end),
    meck:expect(erm_ecai_operator,probe_provider,fun(_,_)->inc(T,probe),{ok,#{generation_tested=>false}} end),
    meck:expect(erm_ecai_operator,workflow,fun(_)->{ok,[]} end),
    meck:expect(erm_ecai_operator,preview_profile,fun(_)->{ok,#{grant=>getv(T,preview_grant),sha256=>binary:copy(<<"a">>,64)}} end),
    meck:expect(erm_ecai_operator,approve_profile,fun(File,Rev,Hash)->inc(T,approve),putv(T,approve_args,{File,Rev,Hash}),{ok,#{}} end),
    try
        {ok,P}=erm_ecai_operator_ui:start_link(),
        try wait(fun()->maps:get(fresh,sys:get_state(P)) end),wait_refresh(P),F(T,P)
        after case is_process_alive(P) of true->gen_server:stop(P);false->ok end end
    after [meck:unload(M)||M<-lists:reverse(Mocks)],ets:delete(T) end.

snapshot()->
    G=grant(),
    #{node=>node(),grant=>{ok,G},doctor=>#{node=>node(),active_leases=>0,startup_saved=>true,
        enabled_providers=>[#{id=><<"ollama_pro">>,health=>healthy,inflight=>0}],
        services=>#{ecai_autonomy_controller=>true,ecai_autonomy_policy=>true,ecai_ollama_pool=>true},
        full_automation=>#{ready=>false,git_configured=>false},
        controller=>#{paused=>false,last_recovery=>#{status=>blocked,approved=>0,blocked=>5,filtered=>0,
            blocked_reasons=>#{budget_exhausted=>5},filtered_reasons=>#{},results=>[]},
            authorization=>#{grants=>[#{id=><<"owner">>,revision=>1,enabled=>true}],budgets=>[
                #{grant_id=><<"owner">>,revision=>1,next_reset_at=><<"2026-12-13T00:00:00Z">>,
                  inference_retry_daily=>#{used=>10,limit=>10,remaining=>0},daily_actions=>#{used=>11,limit=>100,remaining=>89}}]}}},
      providers=>#{revision=>1,connections=>[provider()],runtime=>#{},pool=>#{nodes=>[
          #{id=><<"ollama_pro">>,health=>healthy,inflight=>0}]}},jobs=>{ok,[]},journal=>#{events=>12}}.
grant()->#{id=><<"owner">>,revision=>1,owner=><<"local-owner">>,scope=>#{node=>atom_to_binary(node(),utf8)},
    actions=>#{inference_retry=>true,inference_drain=>true},
    limits=>#{inference_retry_daily=>10,daily_actions=>100,inference_retry_per_incident=>1},
    recovery=>#{max_attempts_per_receipt=>2}}.
provider()->#{<<"id">>=><<"ollama_pro">>,<<"provider">>=><<"ollama">>,<<"enabled">>=>true,
    <<"host">>=><<"ollama.com">>,<<"port">>=>443,<<"transport">>=><<"tls">>,
    <<"default_model">>=><<"kimi-k2.7-code">>,<<"models">>=><<"all">>,
    <<"roles">>=>[<<"patch">>,<<"audit">>],<<"max_inflight">>=>3,<<"weight">>=>3,
    <<"timeout_ms">>=>600000,<<"connect_timeout_ms">>=>10000,<<"auth_type">>=><<"inherited">>}.
configure(T,N,Options)->
    L=case Options of O when is_tuple(O)->[O];O->O end,
    [ets:insert(T,{{widget,N,K},case K of text->unicode:characters_to_binary(V);label->unicode:characters_to_binary(V);_->V end})||{K,V}<-L],ok.
settext(T,N,V)->configure(T,N,{text,V}).
gettext(T,N)->case ets:lookup(T,{widget,N,text}) of [{_,V}]->V;_->case ets:lookup(T,{widget,N,label}) of [{_,L}]->L;_-><<>> end end.
putv(T,K,V)->ets:insert(T,{K,V}),ok.
getv(T,K)->[{_,V}]=ets:lookup(T,K),V.
inc(T,K)->ets:update_counter(T,{count,K},{2,1},{{count,K},0}).
count(T,K)->case ets:lookup(T,{count,K}) of [{_,N}]->N;_->0 end.
click(P,N)->P!{gtkgs,N,click,[],[]},ok.
sync(P)->_=gen_server:call(P,show),ok.
refresh(P)->P!poll,wait_refresh_started(P).
wait_refresh_started(P)->timer:sleep(15),wait_refresh(P).
wait_refresh(P)->wait(fun()->maps:get(refresh,sys:get_state(P))=:=undefined end).
wait_action(P)->wait(fun()->maps:get(action,sys:get_state(P))=:=undefined end).
wait(F)->wait(F,150).
wait(_,0)->error(condition_timeout);
wait(F,N)->case F() of true->ok;_->timer:sleep(10),wait(F,N-1) end.
