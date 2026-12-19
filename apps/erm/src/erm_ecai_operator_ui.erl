%% Native ECAI operations console. Remote calls run in monitored workers;
%% gtkgs widgets and dialogs remain owned by this process. No capability bytes
%% are stored in UI state, widget values, messages or status formatting.
-module(erm_ecai_operator_ui).
-behaviour(gen_server).
-export([show/0,start_link/0,stop/0,diagnostics/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
-ifdef(TEST).
-export([parse_budget/1,parse_provider/1,status_text/1]).
-endif.
-define(POLL,5000).
-define(DEADLINE,65000).

show()->case whereis(?MODULE) of
    undefined->gen_server:start({local,?MODULE},?MODULE,[],[]);
    P->gen_server:call(P,show)
end.
start_link()->gen_server:start_link({local,?MODULE},?MODULE,[],[]).
stop()->case whereis(?MODULE) of undefined->ok;P->gen_server:stop(P) end.

init([])->
    process_flag(sensitive,true),
    try
        stage(gtk_start,fun()->
            case {whereis(erm_sup),whereis(gtknode4)} of
                {undefined,Existing} when is_pid(Existing)->ok;
                _->{ok,_}=erm_sup:start_gtknode4_on_demand()
            end
        end),
        stage(gtk_ready,fun()->ok=gtknode4:await_ready(15000) end),
        stage(widget_registry,fun()->P=gtkgs:start(),true=is_pid(P) end),
        _=gtkgs:set_stylesheet(ecai_operator_style,css()),
        Window=stage(build_window,fun build/0),
        stage(show_window,fun()->ok=gtkgs:config(Window,{map,true}) end),
        self()!poll,
        {ok,#{window=>Window,tab=>status,snapshot=>undefined,owner=>#{authorized=>false},
            refresh=>undefined,action=>undefined,timer=>undefined,observed_at=>undefined,
            fresh=>false,budget_base=>undefined,provider_base=>undefined,
            selected_provider=>undefined,connections=>[],provider_ids=>[],pool_enabled=>false,
            budget_stale=>false,provider_stale=>false,preview=>undefined,preview_file=><<>>,
            job_ids=>[],jobs=>[],external_warning=>false}}
    catch
        throw:{operator_window_error,Detail}->
            startup_cleanup(),{stop,{operator_window_unavailable,Detail}};
        Class:Reason:Stack->
            startup_cleanup(),{stop,{operator_window_unavailable,
                failure(#{stage=>initialize},Class,Reason,Stack)}}
    end.


%% Startup diagnostics are deliberately bounded and do not include environment
%% values, cookies, argv, capability bytes, connection credentials or raw errors.
diagnostics()->
    C=try case application:get_env(erm,gtknode4,#{}) of
        M when is_map(M)->M;L when is_list(L)->maps:from_list(L)
    end catch _:_ -> #{} end,
    #{node=>node(),boot_enabled=>maps:get(enabled,C,true)=:=true,
      mode=>case maps:get(mode,C,local_cnode) of
          local_cnode->local_cnode;external_cnode->external_cnode;
          fake->fake;_->invalid end,
      display=>#{x11=>env_present("DISPLAY"),wayland=>env_present("WAYLAND_DISPLAY"),
                 mir=>env_present("MIR_SOCKET")},
      processes=>maps:from_list([{N,is_pid(whereis(N))}||N<-
          [erm_sup,gtknode4_sup,gtknode4,gtknode4_port,gtkgs,?MODULE]]),
      controller=>diagnostic_status(gtknode4,[ready,protocol_version,pending_calls]),
      native_port=>diagnostic_status(gtknode4_port,
          [alive,handshake_pending,retry_pending,restart_count,ever_ready])}.
env_present(N)->case os:getenv(N) of false->false;""->false;_->true end.
diagnostic_status(Name,Keys)->case whereis(Name) of
    undefined->#{status=>not_started};
    _->try gen_server:call(Name,status,1000) of
        M when is_map(M)->(maps:filter(fun(_,V)->is_boolean(V) orelse is_integer(V) end,
            maps:with(Keys,M)))#{last_error=>reason_tag(maps:get(last_error,M,undefined))};
        _->#{status=>invalid_status}
    catch _:_ -> #{status=>unavailable} end
end.

stage(Name,F) when is_atom(Name)->stage(#{stage=>Name},F);
stage(Context,F)->try F() catch
    throw:{operator_window_error,_}=E->throw(E);
    Class:Reason:Stack->throw({operator_window_error,failure(Context,Class,Reason,Stack)})
end.
failure(Context,Class,Reason,Stack)->
    Context#{class=>Class,reason=>reason_tag(Reason),location=>location(Stack)}.
location([{M,F,A,Info}|_]) when is_atom(M),is_atom(F)->
    #{module=>M,function=>F,arity=>case A of N when is_integer(N)->N;L when is_list(L)->length(L);_->0 end,
      line=>case proplists:get_value(line,Info,0) of N when is_integer(N)->N;_->0 end};
location(_)->unavailable.
reason_tag({badmatch,R})->reason_tag(R);
reason_tag({error,R})->reason_tag(R);
reason_tag({shutdown,R})->reason_tag(R);
reason_tag({failed_to_start_child,_,R})->reason_tag(R);
reason_tag({create_failed,_,R,_})->reason_tag(R);
reason_tag({config_failed,_,R,_})->reason_tag(R);
reason_tag({R,_})->reason_tag(R);
reason_tag({R,_,_})->reason_tag(R);
reason_tag(R) when is_atom(R)->case lists:member(R,
    [undefined,disabled,display_unavailable,erm_sup_not_running,timeout,noproc,
     undef,badarg,badmatch,unsupported_command,not_connected,not_ready,
     erlang_distribution_not_started,cnode_executable_not_found,cnode_exit_status,
     cnode_port_exit,cnode_handshake_timeout,handshake_pending,transport_disconnected,
     enoent,eacces,eperm,already_present,unmanaged_process_already_started,
     invalid_gtknode4_mode,
     gtkgs_start_failed,create_failed,config_failed,bad_parent,bad_window_parent,
     bad_object_reference,name_already_exists,invalid_options,invalid_config,
     backend_error,invalid_widget_reference]) of true->R;false->backend_error end;
reason_tag(_)->backend_error.
startup_cleanup()->
    try gtkgs:destroy(ecai_ops_window) catch _:_ ->ok end,
    try gtkgs:remove_stylesheet(ecai_operator_style) catch _:_ ->ok end,ok.
widget(Type,Parent,Options)->widget_call(Type,undefined,fun()->gtkgs:create(Type,Parent,Options) end).
widget(Type,Name,Parent,Options)->widget_call(Type,Name,fun()->gtkgs:create(Type,Name,Parent,Options) end).
widget_call(Type,Name,F)->stage(#{stage=>widget_create,widget=>Name,type=>Type},fun()->
    case F() of
        {error,Why}->error(Why);
        {gtkgs_ref,P,Id}=Ref when is_pid(P),is_integer(Id)->Ref;
        %% Legacy/mocked GS implementations use named or reference handles.
        Ref when is_reference(Ref);is_atom(Ref)->Ref;
        _->error(invalid_widget_reference)
    end
end).

build()->
    W=widget(window,ecai_ops_window,gtkgs:server(),[
        {title,"ERM · ECAI operator"},{width,1120},{height,830},
        {class,"ecai_ops"},{wm_class,"erm_ecai_operator"},{wm_instance,"erm_ecai_operator"}]),
    Root=widget(frame,W,[{orient,vertical},{spacing,12},{margin,18},{expand,true}]),
    Header=row(Root),
    label(Header,ecai_ops_title,"ECAI / OPERATOR",[{class,"ops_title"},{hexpand,true},{vexpand,false}]),
    button(Header,ecai_ops_refresh,"Refresh"),
    label(Root,ecai_ops_connection,"Connecting to the configured Damage node…",[{class,"ops_muted"}]),
    Cards=row(Root),
    card(Cards,ecai_ops_pool_card,"PROVIDER POOL","Loading…"),
    card(Cards,ecai_ops_budget_card,"RETRY ALLOWANCE","Loading…"),
    card(Cards,ecai_ops_recovery_card,"RECOVERY","Loading…"),
    card(Cards,ecai_ops_mode_card,"LOCAL RELEASES","Loading…"),
    Nav=row(Root),
    [button(Nav,N,L)||{_,N,L,_}<-tabs()],
    Pages=widget(frame,Root,[{orient,vertical},{expand,true}]),
    status_page(Pages),approval_page(Pages),provider_page(Pages),workflow_page(Pages),
    label(Root,ecai_ops_external_notice,"",[{wrap,true},{class,"ops_notice"}]),
    label(Root,ecai_ops_result,"Read-only status is available before an owner capability is configured.",
          [{wrap,true},{class,"ops_notice"}]),
    W.

tabs()->[{status,ecai_ops_tab_status,"Status",ecai_ops_page_status},
         {approvals,ecai_ops_tab_approvals,"Approvals",ecai_ops_page_approvals},
         {providers,ecai_ops_tab_providers,"LLM settings",ecai_ops_page_providers},
         {workflow,ecai_ops_tab_workflow,"Workflow",ecai_ops_page_workflow}].
page(Parent,Name,Visible)->widget(scrolled,Name,Parent,[{orient,vertical},{spacing,12},
    {expand,true},{map,Visible},{vscroll,automatic}]).
status_page(P)->
    Page=page(P,ecai_ops_page_status,true),
    label(Page,ecai_ops_status_heading,"Doctor status",[{class,"ops_heading"}]),
    label(Page,ecai_ops_health,"Waiting for the first snapshot.",[{wrap,true},{selectable,true}]),
    Controls=row(Page),button(Controls,ecai_ops_run,"Run recovery check"),
    button(Controls,ecai_ops_pause,"Pause new work"),button(Controls,ecai_ops_resume,"Resume"),
    label(Page,ecai_ops_pause_hint,"Pause stops new controller work. Already admitted work may finish; revoke withdraws future authority.",
          [{class,"ops_muted"},{wrap,true}]),
    label(Page,ecai_ops_receipts,"Receipt history",[{class,"ops_heading"}]),
    editor(Page,ecai_ops_recovery_detail,"No recovery batch yet.",220),
    label(Page,ecai_ops_release_heading,"Local release readiness",[{class,"ops_heading"}]),
    label(Page,ecai_ops_release_detail,"Recovery can run independently of build and deployment services.",[{wrap,true}]).
approval_page(P)->
    Page=page(P,ecai_ops_page_approvals,false),
    label(Page,ecai_ops_authority_heading,"Standing operator approval",[{class,"ops_heading"}]),
    label(Page,ecai_ops_owner,"Checking owner capability…",[{wrap,true},{class,"ops_muted"}]),
    label(Page,ecai_ops_grant,"No grant loaded.",[{wrap,true},{selectable,true}]),
    button(Page,ecai_ops_revoke,"Revoke standing grant"),
    label(Page,ecai_ops_profile_heading,"Approve a prepared profile",[{class,"ops_heading"}]),
    label(Page,ecai_ops_profile_hint,"Optional: review a local owner-prepared profile before replacing standing permissions.",[{wrap,true}]),
    PR=row(Page),entry(PR,ecai_ops_profile_file,erm_ecai_operator:default_profile()),
    button(PR,ecai_ops_profile_preview,"Load preview"),
    editor(Page,ecai_ops_profile_text,"No prepared profile selected. The active grant above is authoritative.",180),
    button(Page,ecai_ops_profile_approve,"Review and authorize this profile").
provider_page(P)->
    Page=page(P,ecai_ops_page_providers,false),
    label(Page,ecai_ops_provider_heading,"LLM provider pool",[{class,"ops_heading"}]),
    label(Page,ecai_ops_provider_hint,"Select a configured connection. Pool changes affect future routing. Provision new endpoints in the compute dashboard.",[{wrap,true},{class,"ops_muted"}]),
    widget(listbox,ecai_ops_provider_list,Page,[{items,[]},{min_height,125}]),
    label(Page,ecai_ops_provider_endpoint,"Select a provider.",[{wrap,true},{selectable,true}]),
    label(Page,ecai_ops_provider_health,"Live health unavailable.",[{wrap,true},{selectable,true},{class,"ops_muted"}]),
    label(Page,ecai_ops_scope_heading,"Provider scope and request limits",[{class,"ops_heading"}]),
    R1=row(Page),field(R1,ecai_ops_model_label,"Default model",ecai_ops_model,""),
    field(R1,ecai_ops_models_label,"Allowed models: all or comma separated",ecai_ops_models,"all"),
    R2=row(Page),field(R2,ecai_ops_roles_label,"Roles: audit, learning, patch, chat, bdd, synthesis",ecai_ops_roles,""),
    R3=row(Page),field(R3,ecai_ops_inflight_label,"Concurrent requests",ecai_ops_inflight,"1"),
    field(R3,ecai_ops_weight_label,"Routing weight",ecai_ops_weight,"1"),
    R4=row(Page),field(R4,ecai_ops_timeout_label,"Request timeout (ms)",ecai_ops_timeout,"600000"),
    field(R4,ecai_ops_connect_timeout_label,"Connect timeout (ms)",ecai_ops_connect_timeout,"10000"),
    Pool=row(Page),button(Pool,ecai_ops_provider_add,"Add to pool"),
    button(Pool,ecai_ops_provider_remove,"Remove from pool"),
    button(Pool,ecai_ops_provider_apply,"Review scope and limits"),
    PA=row(Page),
    button(PA,ecai_ops_provider_reload,"Reload live values"),button(PA,ecai_ops_provider_probe,"Probe discovery"),
    label(Page,ecai_ops_provider_stale,"",[{wrap,true},{class,"ops_notice"}]),
    label(Page,ecai_ops_provider_result,"",[{wrap,true}]),
    label(Page,ecai_ops_provider_security,"Adding includes your scope and limit edits. Removing preserves the endpoint and credentials. Discovery probes do not send a generation request.",
        [{wrap,true},{class,"ops_muted"}]),
    label(Page,ecai_ops_budget_heading,"Shared daily recovery budget",[{class,"ops_heading"}]),
    label(Page,ecai_ops_budget_usage,"Usage unavailable.",[{wrap,true}]),
    B=row(Page),field(B,ecai_ops_retry_limit_label,"Retry reservations / UTC day",ecai_ops_retry_limit,""),
    field(B,ecai_ops_action_limit_label,"All action reservations / UTC day",ecai_ops_action_limit,""),
    BA=row(Page),button(BA,ecai_ops_budget_save,"Review budget change"),button(BA,ecai_ops_budget_reload,"Reload live values"),
    label(Page,ecai_ops_budget_hint,"These limits apply across the active grant. Changes preserve usage and per-receipt limits. Review permissions in Approvals.",
        [{wrap,true},{class,"ops_muted"}]),
    label(Page,ecai_ops_budget_stale,"",[{wrap,true},{class,"ops_notice"}]).
workflow_page(P)->
    Page=page(P,ecai_ops_page_workflow,false),
    label(Page,ecai_ops_workflow_heading,"Traceable work",[{class,"ops_heading"}]),
    label(Page,ecai_ops_workflow_hint,"Standing approval covers only its listed actions. Human patch-review rules remain separate.",[{wrap,true},{class,"ops_muted"}]),
    widget(listbox,ecai_ops_jobs,Page,[{items,[]},{min_height,130}]),
    WR=row(Page),entry(WR,ecai_ops_workflow_id,""),button(WR,ecai_ops_workflow_load,"Load evidence"),
    editor(Page,ecai_ops_workflow_text,"Select a workflow or enter its ID to inspect recorded decisions.",310),
    label(Page,ecai_ops_journal,"Journal status unavailable.",[{wrap,true},{class,"ops_muted"}]).

handle_call(show,_,S)->{reply,gtkgs:config(maps:get(window,S),{map,true}),S};
handle_call(_,_,S)->{reply,{error,unsupported_request},S}.
handle_cast(_,S)->{noreply,S}.
handle_info(poll,S)->
    T=erlang:send_after(?POLL,self(),poll),
    {noreply,start_refresh(S#{timer:=T})};
handle_info({ops_result,Ref,Kind,Result},S)->
    case maps:get(Kind,S,undefined) of
        #{ref:=Ref,monitor:=Mon,timer:=Timer}->
            erlang:demonitor(Mon,[flush]),erlang:cancel_timer(Timer),
            S1=S#{Kind:=undefined},
            {noreply,case Kind of refresh->refresh_result(Result,S1);action->action_result(Result,S1) end};
        _->{noreply,S}
    end;
handle_info({ops_timeout,Ref,Kind},S)->
    case maps:get(Kind,S,undefined) of
        #{ref:=Ref,pid:=Pid,monitor:=Mon}->
            exit(Pid,kill),erlang:demonitor(Mon,[flush]),
            S1=S#{Kind:=undefined,fresh:=false},
            notice(case Kind of refresh->"Status timed out. Last values are stale; editing is disabled.";
                action->"Operation outcome is unknown. Refresh before trying again; no automatic retry was sent." end),
            {noreply,gate(S1)};
        _->{noreply,S}
    end;
handle_info({'DOWN',Mon,process,_,_},S)->
    case [K||K<-[refresh,action],is_map(maps:get(K,S)),maps:get(monitor,maps:get(K,S))=:=Mon] of
        [Kind]->
            erlang:cancel_timer(maps:get(timer,maps:get(Kind,S))),
            notice("The background operation stopped. Refresh before making another change."),
            {noreply,gate(S#{Kind:=undefined,fresh:=false})};
        _->{noreply,S}
    end;
handle_info({gtkgs,ecai_ops_window,destroy,_,_},S)->{stop,normal,S};
handle_info({gtkgs,ecai_ops_refresh,click,_,_},S)->{noreply,start_refresh(S)};
handle_info({gtkgs,N,click,_,_},S)->
    case lists:keyfind(N,2,tabs()) of
        {Tab,_,_,_}->{noreply,set_tab(Tab,S)};
        false->{noreply,click(N,S)}
    end;
handle_info({gtkgs,ecai_ops_provider_list,select,_,[I|_]},S)->{noreply,select_provider(I,S)};
handle_info({gtkgs,ecai_ops_jobs,select,_,[I|_]},S)->{noreply,select_job(I,S)};
handle_info({gtkgs,ecai_ops_workflow_id,keypress,_,['Return'|_]},S)->{noreply,load_workflow(S)};
handle_info(_,S)->{noreply,S}.
terminate(_,S)->
    cancel(maps:get(timer,S,undefined)),
    lists:foreach(fun(K)->case maps:get(K,S,undefined) of
        #{pid:=P,timer:=T}->cancel(T),exit(P,kill);_->ok end end,[refresh,action]),
    try gtkgs:destroy(maps:get(window,S)) catch _:_ ->ok end,
    try gtkgs:remove_stylesheet(ecai_operator_style) catch _:_ ->ok end,ok.
code_change(_,S,_)->{ok,S}.
cancel(undefined)->ok;cancel(T)->erlang:cancel_timer(T),ok.

start_refresh(#{refresh:=undefined}=S)->
    worker(refresh,fun()->{erm_ecai_operator:snapshot(),erm_ecai_operator:owner_status()} end,S);
start_refresh(S)->S.
restart_refresh(S)->
    %% A read begun before a committed write must not reload an old revision
    %% into an editor whose base was just cleared by the successful mutation.
    case maps:get(refresh,S,undefined) of
        #{pid:=P,monitor:=M,timer:=T}->
            exit(P,kill),erlang:demonitor(M,[flush]),cancel(T);
        _->ok
    end,
    start_refresh(S#{refresh:=undefined,fresh:=false}).
worker(Kind,Fun,S)->
    Parent=self(),Ref=make_ref(),
    {Pid,Mon}=spawn_monitor(fun()->process_flag(sensitive,true),
        Result=try Fun() catch _:_->{error,operation_unavailable} end,
        Parent!{ops_result,Ref,Kind,Result}
    end),
    Timer=erlang:send_after(?DEADLINE,self(),{ops_timeout,Ref,Kind}),
    gate(S#{Kind:=#{pid=>Pid,ref=>Ref,monitor=>Mon,timer=>Timer}}).
action(Tag,Fun,#{action:=undefined}=S)->
    notice("Working… status refresh remains available."),worker(action,fun()->{Tag,Fun()} end,S);
action(_,_,S)->notice("An operator action is already in progress."),S.
refresh_result({Snapshot,Owner},S) when is_map(Snapshot),is_map(Owner)->
    render(Snapshot,S#{owner:=Owner,fresh:=true,observed_at:=erlang:system_time(second)});
refresh_result(_,S)->
    notice("The node did not return a status snapshot. Existing values are stale; no change was applied."),
    gate(S#{fresh:=false}).
action_result({{preview,File},{ok,P}},S) when is_map(P)->
    text(ecai_ops_profile_text,profile_text(maps:get(grant,P,#{}),S)),
    notice("Profile loaded. Review its scope and limits before authorizing."),
    gate(S#{preview:=P,preview_file:=File});
action_result({workflow,{ok,Events}},S)->text(ecai_ops_workflow_text,evidence(Events)),gate(S);
action_result({probe,{ok,R}},S)->
    label(ecai_ops_provider_result,format("Discovery: ~p\nGeneration tested: ~p",[R,maps:get(generation_tested,R,false)])),
    notice("Discovery probe finished. No generation request was sent."),start_refresh(gate(S));
action_result({Tag,{ok,Reply}},S)->
    notice(success(Tag)),
    S0=external_warning(Reply,S),
    S1=case Tag of budget->S0#{budget_base:=undefined};provider->S0#{provider_base:=undefined};
        approve->S0#{preview:=undefined};_->S0 end,
    restart_refresh(gate(S1));
action_result({_Tag,ok},S)->notice("Operator action accepted."),restart_refresh(gate(S));
action_result({_Tag,{error,Why}},S)->
    notice(error_text(Why)),restart_refresh(gate(S));
action_result(_,S)->notice("Unexpected response. Refresh and inspect the node before retrying."),start_refresh(gate(S#{fresh:=false})).
external_warning(#{external_authorization_refresh_required:=true},S)->
    label(ecai_ops_external_notice,"External deployment authorization needs the new grant revision. Regenerate and install the maintenance authorization before resuming releases."),
    S#{external_warning:=true};
external_warning(_,S)->S.
success(budget)->"Budget saved. Existing usage and per-receipt limits were preserved.";
success(provider)->"Provider settings saved. Existing credentials were preserved.";
success(approve)->"Standing profile approved. Review current grant and deployment readiness below.";
success(revoke)->"Grant revoked locally. Check the node's external revocation acknowledgement for queued deployments.";
success(_)->"Operator action accepted.".

click(ecai_ops_budget_reload,S)->reload_budget(S);
click(ecai_ops_provider_reload,S)->reload_provider(S);
click(ecai_ops_provider_add,S)->change_membership(true,S);
click(ecai_ops_provider_remove,S)->change_membership(false,S);
click(ecai_ops_profile_preview,S)->
    File=read_text(ecai_ops_profile_file),
    case byte_size(File)>0 of
        true->action({preview,File},fun()->erm_ecai_operator:preview_profile(File) end,S#{preview:=undefined});
        false->notice("Enter the local prepared profile path first."),S
    end;
click(ecai_ops_profile_approve,S)->approve_profile(S);
click(ecai_ops_budget_save,S)->save_budget(S);
click(ecai_ops_provider_apply,S)->save_provider(S);
click(ecai_ops_provider_probe,S)->
    case {editable_provider(S),maps:get(provider_base,S)} of
        {true,#{id:=Id,revision:=Rev}}->action(probe,fun()->erm_ecai_operator:probe_provider(Id,Rev) end,S);
        _->notice("Select a current provider and configure the local owner capability first."),S
    end;
click(ecai_ops_revoke,S)->
    with_grant(S,fun(G)->
        case confirm("Revoke standing grant?","New action boundaries will be denied. Already admitted recovery or rollback cleanup may finish.") of
            true->action(revoke,fun()->erm_ecai_operator:revoke(maps:get(id,G),maps:get(revision,G)) end,S);
            false->S end
    end);
click(ecai_ops_pause,S)->control(pause,S);
click(ecai_ops_resume,S)->control(resume,S);
click(ecai_ops_run,S)->control(run_now,S);
click(ecai_ops_workflow_load,S)->load_workflow(S);
click(_,S)->S.
control(Action,S)->case can_edit(S) of
    true->case confirm("Confirm controller action",control_text(Action)) of
        true->action(Action,fun()->erm_ecai_operator:control(Action) end,S);
        false->S end;
    false->notice("Fresh node status and a matching local owner capability are required."),S end.
control_text(pause)->"Pause admission of new controller work? Already admitted operations may finish.";
control_text(resume)->"Resume controller work under the current standing grant and remaining budgets?";
control_text(run_now)->"Run a recovery check now under the current standing grant? Eligible retries can use the remaining allowance and incur duplicate provider usage.".
with_grant(S,F)->case {can_edit(S),grant(maps:get(snapshot,S))} of
    {true,{ok,G}}->F(G);
    _->notice("No editable active grant. Refresh status and check the owner capability."),S end.

save_budget(S)->
    case {can_edit(S),maps:get(budget_stale,S),maps:get(budget_base,S)} of
        {true,false,#{id:=Id,revision:=Rev,values:=Base}}->
            case parse_budget(budget_form()) of
                {ok,Base}->notice("The budget already matches the live values."),S;
                {ok,New}->
                    Message=format("Retry reservations per UTC day: ~B → ~B\nAll action reservations per UTC day: ~B → ~B\n\nExisting usage remains charged. An uncertain retry may incur duplicate provider usage. Per-receipt limits stay unchanged.",
                        [maps:get(inference_retry_daily,Base),maps:get(inference_retry_daily,New),
                         maps:get(daily_actions,Base),maps:get(daily_actions,New)]),
                    case confirm("Approve budget change",Message) of
                        true->action(budget,fun()->erm_ecai_operator:update_budget(Id,Rev,New) end,S);
                        false->S end;
                {error,Why}->notice(error_text(Why)),S
            end;
        _->notice("Budget values are stale or read-only. Reload live values before applying."),S
    end.
change_membership(Enabled,S)->
    case editable_provider(S) andalso Enabled=/=maps:get(pool_enabled,S) of
        false->notice("Select a current connection with the appropriate pool status."),S;
        true when Enabled->save_provider(S,true);
        true->
            case provider_dirty(S) of
                true->notice("Review or reload your scope and limit edits before removing this provider."),S;
                false->save_provider(S,false)
            end
    end.

save_provider(S)->save_provider(S,maps:get(pool_enabled,S)).
save_provider(S,Enabled)->
    case {can_edit(S),maps:get(provider_stale,S),maps:get(provider_base,S)} of
        {true,false,#{id:=Id,revision:=Rev,values:=Base}}->
            case parse_provider((provider_form(S))#{<<"enabled">>=>Enabled}) of
                {ok,Base}->notice("Provider settings are unchanged."),S;
                {ok,New}->
                    Message=format("Connection: ~ts\n~ts\n\nThis changes future routing. It does not cancel requests already in flight. Existing endpoint and credentials are preserved.",
                        [Id,provider_diff(Base,New)]),
                    Title=case {maps:get(<<"enabled">>,Base),Enabled} of
                        {false,true}->"Add provider to pool";
                        {true,false}->"Remove provider from pool";
                        _->"Apply provider settings"
                    end,
                    case confirm(Title,Message) of
                        true->action(provider,fun()->erm_ecai_operator:update_provider(Id,Rev,New) end,S);
                        false->S end;
                {error,Why}->notice(error_text(Why)),S
            end;
        _->notice("Provider values are stale or read-only. Reload live values before applying."),S
    end.
approve_profile(S)->
    File=read_text(ecai_ops_profile_file),
    case {can_edit(S),maps:get(preview,S),File=:=maps:get(preview_file,S)} of
        {true,#{grant:=G,sha256:=Hash},true}->
            case profile_matches_live(G,S) of
                true->notice("This prepared profile already matches the active standing grant."),S;
                false->
                    Rev=expected_revision(maps:get(id,G),maps:get(snapshot,S)),
                    Message=profile_text(G,S),
                    case confirm("Authorize the reviewed standing profile",Message) of
                        true->action(approve,fun()->erm_ecai_operator:approve_profile(File,Rev,Hash) end,S);
                        false->S end
            end;
        _->notice("Load a current profile preview and configure owner access before authorizing."),S
    end.
load_workflow(S)->
    Id=read_text(ecai_ops_workflow_id),
    case byte_size(Id)>0 andalso byte_size(Id)=<2048 of
        true->action(workflow,fun()->erm_ecai_operator:workflow(Id) end,S);
        false->notice("Enter a workflow ID, or select one from the list."),S end.
confirm(Title,Message)->
    case gtkgs:message_dialog(ecai_ops_window,Message,
        [{caption,Title},{style,[yes_no,warning]},{default_response,no},{cancel_response,no}]) of
        yes->true;
        {error,unsupported_command}->confirm_window(Title,Message);
        {error,{unsupported_command,_}}->confirm_window(Title,Message);
        _->false
    end.
%% The shipped GTK C backend predates the message_dialog protocol. Keep the
%% fallback entirely on supported native widgets, owned by this UI process.
%% Closing the window, timing out or any construction failure denies consent.
confirm_window(Title,Message)->
    try
        ok=enable(ecai_ops_window,false),
        W=widget(window,ecai_ops_confirm_window,gtkgs:server(),[
            {title,Title},{width,850},{height,650},{class,"ecai_ops"},
            {modal,true},{transient_for_class,"ecai_ops"}]),
        R=widget(frame,W,[{orient,vertical},{spacing,12},{margin,18},{expand,true}]),
        label(R,undefined,Title,[{class,"ops_heading"},{wrap,true}]),
        Sc=widget(scrolled,R,[{orient,vertical},{expand,true},{vscroll,automatic}]),
        editor(Sc,ecai_ops_confirm_text,Message,360),
        label(R,undefined,"Review the complete change above. Closing this window or waiting 60 seconds cancels it.",
            [{wrap,true},{class,"ops_muted"}]),
        Buttons=row(R),button(Buttons,ecai_ops_confirm_cancel,"Cancel"),
        button(Buttons,ecai_ops_confirm_approve,"Approve"),
        ok=gtkgs:config(W,{map,true}),
        ok=gtkgs:config(ecai_ops_confirm_cancel,{setfocus,true}),
        receive
            {gtkgs,ecai_ops_confirm_approve,click,_,_}->true;
            {gtkgs,ecai_ops_confirm_cancel,click,_,_}->false;
            {gtkgs,ecai_ops_confirm_window,hidden,_,_}->false;
            {gtkgs,ecai_ops_confirm_window,destroy,_,_}->false;
            {gtkgs,ecai_ops_confirm_window,keypress,_,['Escape'|_]}->false
        after 60000->notice("Confirmation expired. No action was submitted."),false
        end
    catch _:_ ->notice("The confirmation window could not open. No action was submitted."),false
    after
        try gtkgs:destroy(ecai_ops_confirm_window) catch _:_ ->ok end,
        try enable(ecai_ops_window,true) catch _:_ ->ok end
    end.

render(Snap,S0)->
    S=S0#{snapshot:=Snap},D=doctor(Snap),C=controller(D),
    Node=maps:get(node,Snap,unknown),
    label(ecai_ops_connection,format("~p  ·  updated ~ts UTC  ·  refresh every 5 seconds",[Node,time_text(maps:get(observed_at,S))])),
    label(ecai_ops_pool_card,pool_card(D)),label(ecai_ops_budget_card,budget_card(Snap)),
    label(ecai_ops_recovery_card,recovery_card(C)),label(ecai_ops_mode_card,mode_card(D)),
    label(ecai_ops_health,status_text(Snap)),text(ecai_ops_recovery_detail,recovery_detail(D)),
    label(ecai_ops_receipts,receipts_title(Snap)),
    label(ecai_ops_release_detail,release_text(D)),
    label(ecai_ops_owner,owner_text(maps:get(owner,S))),
    label(ecai_ops_grant,grant_text(grant(Snap))),
    label(ecai_ops_budget_usage,budget_usage(Snap)),
    label(ecai_ops_journal,journal_text(maps:get(journal,Snap,{error,unavailable}))),
    S1=render_budget(S),S2=render_providers(S1),S3=render_jobs(S2),gate(S3).
render_budget(S)->case grant(maps:get(snapshot,S)) of
    {ok,G}->
        Rev=maps:get(revision,G),GrantId=maps:get(id,G),
        case maps:get(budget_base,S) of
            undefined->load_budget(G,S);
            #{revision:=Rev,id:=GrantId}->
                label(ecai_ops_budget_stale,""),S#{budget_stale:=false};
            _->
                label(ecai_ops_budget_stale,"The grant changed while this form was open. Your draft is preserved; reload live values before applying."),
                S#{budget_stale:=true}
        end;
    _->label(ecai_ops_budget_stale,"No active grant available. Check Approvals before editing the budget."),S#{budget_stale:=true}
end.
reload_budget(S)->case grant(maps:get(snapshot,S)) of
    {ok,G}->notice("Loaded the current budget."),gate(load_budget(G,S));
    _->notice("No active grant is available."),S end.
load_budget(G,S)->
    Values=maps:with([inference_retry_daily,daily_actions],maps:get(limits,G,#{})),
    text(ecai_ops_retry_limit,integer_to_binary(maps:get(inference_retry_daily,Values,0))),
    text(ecai_ops_action_limit,integer_to_binary(maps:get(daily_actions,Values,0))),
    label(ecai_ops_budget_stale,""),
    S#{budget_base:=#{id=>maps:get(id,G),revision=>maps:get(revision,G),values=>Values},budget_stale:=false}.
render_providers(S)->case providers(maps:get(snapshot,S)) of
    #{connections:=Rows,revision:=Rev,pool:=Pool}->
        Ids=[maps:get(<<"id">>,R)||R<-Rows],
        Labels=[provider_row(R,Pool)||R<-Rows],
        _=gtkgs:config(ecai_ops_provider_list,{items,Labels}),
        Selected=maps:get(selected_provider,S),
        S1=S#{connections:=Rows,provider_ids:=Ids},
        case maps:get(provider_base,S1) of
            undefined->case find_provider(Selected,Rows) of
                {ok,R}->load_provider(R,Rev,S1);
                _->case Rows of [First|_]->load_provider(First,Rev,S1);[]->label(ecai_ops_provider_endpoint,"No configured providers. Add a connection in the compute dashboard."),S1 end
            end;
            #{revision:=Rev,id:=Id}->case find_provider(Id,Rows) of
                {ok,_}->provider_health(Id,Pool),select_index(Id,Ids),label(ecai_ops_provider_stale,""),S1#{provider_stale:=false};
                _->mark_provider_stale(S1)
            end;
            _->mark_provider_stale(S1)
        end;
    _->label(ecai_ops_provider_stale,"Provider registry unavailable. Editing is disabled."),S#{provider_stale:=true}
end.
mark_provider_stale(S)->
    case providers(maps:get(snapshot,S)) of
        #{pool:=Pool}->provider_health(maps:get(selected_provider,S),Pool);_->ok end,
    select_index(maps:get(selected_provider,S),maps:get(provider_ids,S)),
    label(ecai_ops_provider_stale,"Provider settings changed. Your draft is preserved; reload live values before applying."),
    S#{provider_stale:=true}.
select_provider(I,S) when is_integer(I),I>=0 ->
    Rows=maps:get(connections,S),
    case I<length(Rows) of
        true->R=lists:nth(I+1,Rows),Id=maps:get(<<"id">>,R),
            case Id=:=maps:get(selected_provider,S) of
                true->S;
                false->case provider_dirty(S) andalso not confirm("Discard provider draft?","Switching connections discards the unsaved provider draft.") of
                    true->select_index(maps:get(selected_provider,S),maps:get(provider_ids,S)),S;
                    false->case providers(maps:get(snapshot,S)) of
                        #{revision:=Rev}->gate(load_provider(R,Rev,S));_->S end
                end
            end;
        false->S
    end;
select_provider(_,S)->S.
reload_provider(S)->case providers(maps:get(snapshot,S)) of
    #{connections:=Rows,revision:=Rev}->case find_provider(maps:get(selected_provider,S),Rows) of
        {ok,R}->notice("Loaded the current provider settings."),gate(load_provider(R,Rev,S));
        _->notice("Select a provider first."),S end;
    _->notice("Provider registry unavailable."),S end.
load_provider(R,Rev,S)->
    Id=maps:get(<<"id">>,R),Values=provider_values(R),
    label(ecai_ops_provider_endpoint,format("~ts  ·  ~ts://~ts:~B  ·  credentials: ~ts",[
        Id,maps:get(<<"transport">>,R,<<>>),maps:get(<<"host">>,R,<<>>),maps:get(<<"port">>,R,0),maps:get(<<"auth_type">>,R,<<"configured">>)])),
    case providers(maps:get(snapshot,S)) of #{pool:=Pool}->provider_health(Id,Pool);_->ok end,
    text(ecai_ops_model,maps:get(<<"default_model">>,R,<<>>)),
    text(ecai_ops_models,csv_text(maps:get(<<"models">>,R,<<"all">>))),
    text(ecai_ops_roles,csv_text(maps:get(<<"roles">>,R,[]))),
    [text(W,integer_to_binary(maps:get(K,R,Default)))||{W,K,Default}<-
        [{ecai_ops_inflight,<<"max_inflight">>,1},{ecai_ops_weight,<<"weight">>,1},
         {ecai_ops_timeout,<<"timeout_ms">>,600000},{ecai_ops_connect_timeout,<<"connect_timeout_ms">>,10000}]],
    label(ecai_ops_provider_stale,""),select_index(Id,maps:get(provider_ids,S)),
    S#{selected_provider:=Id,pool_enabled:=maps:get(<<"enabled">>,R,false),
       provider_base:=#{id=>Id,revision=>Rev,values=>Values},provider_stale:=false}.
find_provider(Id,Rows)->case [R||R<-Rows,maps:get(<<"id">>,R,undefined)=:=Id] of [R]->{ok,R};_->{error,not_found} end.
select_index(Id,Ids)->_=gtkgs:config(ecai_ops_provider_list,{selected_index,index(Id,Ids,0)}),ok.
index(_,[],_)->-1;index(X,[X|_],N)->N;index(X,[_|T],N)->index(X,T,N+1).
provider_dirty(#{provider_base:=undefined})->false;
provider_dirty(S)->case parse_provider(provider_form(S)) of
    {ok,V}->V=/=maps:get(values,maps:get(provider_base,S));_->true end.
render_jobs(S)->
    Rows=case maps:get(jobs,maps:get(snapshot,S),undefined) of {ok,L} when is_list(L)->lists:sublist(L,200);_->[] end,
    Labels=[format("~ts  ·  ~p",[maps:get(id,J,<<"unknown">>),maps:get(state,J,unknown)])||J<-Rows],
    _=gtkgs:config(ecai_ops_jobs,{items,Labels}),S#{jobs:=Rows,job_ids:=[maps:get(id,J)||J<-Rows,maps:is_key(id,J)]}.
select_job(I,S) when is_integer(I),I>=0->
    Ids=maps:get(job_ids,S),case I<length(Ids) of
        true->text(ecai_ops_workflow_id,lists:nth(I+1,Ids)),load_workflow(S);
        false->S end;
select_job(_,S)->S.
set_tab(Tab,S)->
    [gtkgs:config(Page,{map,T=:=Tab})||{T,_,_,Page}<-tabs()],
    S#{tab:=Tab}.

gate(S)->
    Edit=can_edit(S),Budget=Edit andalso maps:get(budget_base,S)=/=undefined andalso not maps:get(budget_stale,S),
    Provider=editable_provider(S),
    [enable(N,Edit)||N<-[ecai_ops_pause,ecai_ops_resume,ecai_ops_run]],
    enable(ecai_ops_revoke,Edit andalso is_tuple(grant(maps:get(snapshot,S))) andalso element(1,grant(maps:get(snapshot,S)))=:=ok),
    enable(ecai_ops_budget_save,Budget),
    enable(ecai_ops_provider_add,Provider andalso not maps:get(pool_enabled,S)),
    enable(ecai_ops_provider_remove,Provider andalso maps:get(pool_enabled,S)),
    [enable(N,Provider)||N<-[ecai_ops_provider_apply,ecai_ops_provider_probe]],
    enable(ecai_ops_profile_approve,Edit andalso is_map(maps:get(preview,S))),S.
can_edit(S)->maps:get(fresh,S,false) andalso maps:get(action,S,undefined)=:=undefined andalso
    maps:get(authorized,maps:get(owner,S,#{}),false).
editable_provider(S)->can_edit(S) andalso maps:get(provider_base,S)=/=undefined andalso not maps:get(provider_stale,S).

grant(S) when is_map(S)->maps:get(grant,S,{error,unavailable});grant(_)->{error,unavailable}.
providers(S) when is_map(S)->maps:get(providers,S,{error,unavailable});providers(_)->{error,unavailable}.
doctor(S)->case maps:get(doctor,S,#{}) of D when is_map(D)->D;_->#{} end.
controller(D)->case maps:get(controller,D,#{}) of C when is_map(C)->C;_->#{} end.
budgets(Snap)->maps:get(budgets,maps:get(authorization,controller(doctor(Snap)),#{}),[]).
active_budget(Snap)->case grant(Snap) of {ok,G}->case [B||B<-budgets(Snap),maps:get(grant_id,B,undefined)=:=maps:get(id,G)] of [B|_]->B;_->#{} end;_->#{} end.
expected_revision(Id,Snap)->
    A=maps:get(authorization,controller(doctor(Snap)),#{}),
    case [maps:get(revision,G)||G<-maps:get(grants,A,[]),maps:get(id,G,undefined)=:=Id] of [R|_]->R;_->0 end.

status_text(Snap)->
    D=doctor(Snap),Services=maps:get(services,D,#{}),C=controller(D),
    Lines=[format("~ts  ~ts",[case V of true->"Running";_->"Unavailable" end,service_name(K)])||{K,V}<-lists:sort(maps:to_list(Services))],
    format("~ts\n\nActive inference leases: ~ts   ·   Controller: ~ts\nStartup configuration: ~ts",[
        case Lines of []->doctor_unavailable(Snap);_->join(Lines,"\n") end,
        value(maps:get(active_leases,D,unknown)),
        case maps:get(paused,C,unknown) of true->"paused";false->"running";_->"unknown" end,
        case maps:get(startup_saved,D,false) of true->"saved";false->"not saved / unavailable" end]).
doctor_unavailable(Snap)->case maps:get(doctor,Snap,undefined) of
    {error,Reason} when is_atom(Reason)->format("Doctor unavailable: ~p",[Reason]);
    _->"Doctor unavailable: no service status returned"
end.
service_name(ecai_autonomy_controller)->"Recovery and release controller";
service_name(ecai_autonomy_policy)->"Owner authorization";
service_name(ecai_code_security_sup)->"Code security supervisor";
service_name(ecai_ollama_pool)->"Inference pool";
service_name(ecai_workflow_journal)->"Workflow journal";
service_name(K)->value(K).
pool_card(D)->
    Ns=maps:get(enabled_providers,D,[]),Healthy=length([ok||#{health:=healthy}<-Ns]),
    format("~B / ~B healthy\n~ts active leases",[Healthy,length(Ns),value(maps:get(active_leases,D,unknown))]).
budget_card(Snap)->case maps:get(inference_retry_daily,active_budget(Snap),undefined) of
    #{used:=U,limit:=L,remaining:=R}->format("~B / ~B reserved\n~B remaining today",[U,L,R]);
    _->"Usage unavailable\nNo counter was inferred" end.
recovery_card(C)->case maps:get(last_recovery,C,undefined) of
    #{status:=Status}=R->format("~ts\n~B approved · ~B blocked",[upper(Status),maps:get(approved,R,0),maps:get(blocked,R,0)]);
    ok->"Legacy status\nDetailed status update needed";
    _->"Waiting\nNo recovery batch yet" end.
mode_card(D)->case maps:get(full_automation,D,#{}) of #{ready:=true}->"Ready\nLocal release checks passed";_->"Recovery only / setup needed\nBuild and release checks separate" end.
recovery_detail(D)->
    C=controller(D),R=maps:get(last_recovery,C,undefined),
    case R of
        M when is_map(M)->
            Head=format("Last batch: ~ts\nApproved: ~B   Blocked: ~B   Filtered: ~B\nBlocking reasons: ~ts\nFiltered reasons: ~ts\n",
                [value(maps:get(status,M,unknown)),maps:get(approved,M,0),maps:get(blocked,M,0),maps:get(filtered,M,0),
                 reason_counts(maps:get(blocked_reasons,M,#{})),reason_counts(maps:get(filtered_reasons,M,#{}))]),
            Rows=[format("~ts  ·  attempt ~B  ·  ~ts",[maps:get(receipt_id,X,<<>>),maps:get(attempt,X,0),value(maps:get(reason,X,unknown))])||X<-maps:get(results,M,[])],
            [Head,"\n",join(Rows,"\n"),"\n\nHistorical receipts are retained. Idle leases do not mean the backlog is empty."];
        _->"No detailed recovery batch is available yet. Status does not consume retry budget."
    end.
release_text(D)->
    F=maps:get(full_automation,D,#{}),
    Missing=[value(K)||{K,V}<-lists:sort(maps:to_list(maps:remove(ready,F))),V=/=true],
    case Missing of
        [] when map_size(F)>0->"Local release prerequisite checks passed. The installer still enforces its protected authorization.";
        []->"Release readiness unavailable.";
        _->["Not ready for local release activation. Recovery can still run.\nMissing: ",join(Missing,", ")]
    end.
owner_text(#{authorized:=true})->"Owner capability verified. Changes require a fresh scope/revision check on the node.";
owner_text(O)->format("Read-only · ~ts. Configure erm.autonomy_owner_token_file on this desktop to enable owner actions.",[value(maps:get(reason,O,owner_capability_unavailable))]).
grant_text({ok,G})->
    Sc=maps:get(scope,G,#{}),Actions=[value(K)||{K,true}<-lists:sort(maps:to_list(maps:get(actions,G,#{})))],
    format("~ts  ·  revision ~B  ·  owner ~ts\nNode: ~ts\nAllowed actions: ~ts\nPer-receipt retry allowance: ~ts · attempt ceiling: ~ts",[
        maps:get(id,G),maps:get(revision,G,0),maps:get(owner,G,<<>>),maps:get(node,Sc,<<>>),join(Actions,", "),
        value(maps:get(inference_retry_per_incident,maps:get(limits,G,#{}),unknown)),
        value(maps:get(max_attempts_per_receipt,maps:get(recovery,G,#{}),unknown))]);
grant_text(_)->"No active standing grant. Load an owner-prepared profile to review approval; status remains available.".
budget_usage(Snap)->
    B=active_budget(Snap),
    format("Retries: ~ts   ·   All actions: ~ts\nNext daily reset: ~ts\nCounters are reservations, not provider invoices or completed requests.",[
        quota(maps:get(inference_retry_daily,B,#{})),quota(maps:get(daily_actions,B,#{})),maps:get(next_reset_at,B,<<"unavailable">>)]).
quota(#{used:=U,limit:=L,remaining:=R})->format("~B / ~B used, ~B remaining",[U,L,R]);quota(_)->"unavailable".
provider_row(R,Pool)->
    Id=maps:get(<<"id">>,R),Health=case [N||N<-maps:get(nodes,Pool,[]),maps:get(id,N,undefined)=:=Id] of
        [N|_]->value(maps:get(health,N,unknown));_->"unknown" end,
    format("~ts  ·  ~ts  ·  ~ts  ·  ~ts",[Id,case maps:get(<<"enabled">>,R) of true->"enabled";false->"disabled" end,Health,maps:get(<<"default_model">>,R,<<>>)]).
provider_health(Id,Pool)->
    N=case [R||R<-maps:get(nodes,Pool,[]),maps:get(id,R,undefined)=:=Id] of [R|_]->R;_->#{} end,
    label(ecai_ops_provider_health,format("Health: ~ts · in flight: ~ts · free slots: ~ts · oldest lease: ~ts ms\nLast request error: ~tp\nLast health check: ~ts",[
        value(maps:get(health,N,unknown)),value(maps:get(inflight,N,unknown)),value(maps:get(available_slots,N,unknown)),
        value(maps:get(oldest_inflight_ms,N,unknown)),maps:get(last_request_error,N,undefined),value(maps:get(last_checked_at,N,unknown))])).
receipts_title(Snap)->
    P=case providers(Snap) of #{pool:=Pool}->Pool;_->#{} end,
    case maps:get(inference_receipts,P,undefined) of
        #{statuses:=Counts}->format("Receipt history · ~ts",[reason_counts(Counts)]);
        _->"Receipt history · totals unavailable"
    end.
profile_text(G,S)->
    Current=case grant(maps:get(snapshot,S)) of {ok,A}->A;_->#{} end,
    Fields=[format("~ts:\n~tp",[profile_heading(K),V])||{K,V}<-lists:sort(maps:to_list(G))],
    format("Current actions: ~tp\nCurrent limits: ~tp\n\nPREPARED PROFILE — all normalized fields\n~ts\n\nThese are standing permissions. Covered work can run without individual dialogs. Expiry 0 means no time expiry. Uncertain retries can incur duplicate provider usage. Publishing or minting can make package evidence public and spend the configured NFT fee allowance. Release activation requires external maintenance authorization for the new grant revision. Rollback does not undo data writes or transactions.",[
        maps:get(actions,Current,#{}),maps:get(limits,Current,#{}),join(Fields,"\n\n")]).
profile_heading(id)->"Grant ID";
profile_heading(expires_at_ms)->"Expiry (Unix milliseconds; 0 = no time expiry)";
profile_heading(protected_paths)->"Protected paths";
profile_heading(K)->value(K).
profile_matches_live(G,S)->case grant(maps:get(snapshot,S)) of
    {ok,Live}->profile_values(G)=:=profile_values(Live);
    _->false end.
profile_values(G)->maps:without([revision,authorized_at_ms,revoked_at_ms,policy_digest,external_revocation,audit_status],G).
journal_text(J) when is_map(J)->format("Workflow journal: ~p",[maps:with([events,last_sequence,sequence,head,entries,checkpoint,signing_enabled],J)]);
journal_text(_)->"Workflow journal unavailable.".
evidence(Events)->clip(format("~tp",[Events]),65536).
reason_counts(M) when is_map(M),map_size(M)>0->join([format("~p (~B)",[K,V])||{K,V}<-lists:sort(maps:to_list(M))],", ");
reason_counts(_)->"none reported".

budget_form()->#{inference_retry_daily=>read_text(ecai_ops_retry_limit),daily_actions=>read_text(ecai_ops_action_limit)}.
parse_budget(F)->try
    R=number(maps:get(inference_retry_daily,F),0,1000000),A=number(maps:get(daily_actions,F),0,1000000),
    true=R=<A,{ok,#{inference_retry_daily=>R,daily_actions=>A}}
catch _:_->{error,invalid_daily_budget} end.
provider_values(R)->
    V=maps:with(provider_keys(),R),
    lists:foldl(fun(K,A)->case maps:get(K,A,undefined) of L when is_list(L)->A#{K=>lists:usort(L)};_->A end end,V,[<<"roles">>,<<"models">>]).
provider_keys()->[<<"enabled">>,<<"default_model">>,<<"models">>,<<"roles">>,<<"max_inflight">>,<<"weight">>,<<"timeout_ms">>,<<"connect_timeout_ms">>].
provider_form(S)->#{<<"enabled">>=>maps:get(pool_enabled,S),<<"default_model">>=>read_text(ecai_ops_model),
    <<"models">>=>read_text(ecai_ops_models),<<"roles">>=>read_text(ecai_ops_roles),
    <<"max_inflight">>=>read_text(ecai_ops_inflight),<<"weight">>=>read_text(ecai_ops_weight),
    <<"timeout_ms">>=>read_text(ecai_ops_timeout),<<"connect_timeout_ms">>=>read_text(ecai_ops_connect_timeout)}.
parse_provider(F)->try
    Enabled=maps:get(<<"enabled">>,F),true=is_boolean(Enabled),Model=trim(maps:get(<<"default_model">>,F)),
    true=byte_size(Model)=<256,true=(not Enabled orelse byte_size(Model)>0),
    Models=case trim(maps:get(<<"models">>,F)) of <<"all">>-><<"all">>;V->csv(V,256,256) end,
    true=(not Enabled orelse Models=:=<<"all">> orelse lists:member(Model,Models)),
    Roles=csv(maps:get(<<"roles">>,F),6,32),
    true=lists:all(fun(X)->lists:member(X,[<<"audit">>,<<"learning">>,<<"patch">>,<<"chat">>,<<"bdd">>,<<"synthesis">>]) end,Roles),
    {ok,#{<<"enabled">>=>Enabled,<<"default_model">>=>Model,<<"models">>=>Models,<<"roles">>=>Roles,
        <<"max_inflight">>=>number(maps:get(<<"max_inflight">>,F),1,64),
        <<"weight">>=>number(maps:get(<<"weight">>,F),1,100),
        <<"timeout_ms">>=>number(maps:get(<<"timeout_ms">>,F),1000,1800000),
        <<"connect_timeout_ms">>=>number(maps:get(<<"connect_timeout_ms">>,F),100,30000)}}
catch _:_->{error,invalid_provider_form} end.
number(V,Min,Max)->N=binary_to_integer(trim(V)),true=N>=Min andalso N=<Max,N.
csv(V,Max,Length)->L=[trim(X)||X<-binary:split(trim(V),<<",">>,[global])],
    true=length(L)>0 andalso length(L)=<Max,
    true=lists:all(fun(X)->byte_size(X)>0 andalso byte_size(X)=<Length andalso binary:match(X,<<0>>)=:=nomatch end,L),
    lists:usort(L).
provider_diff(Base,New)->join([format("~ts: ~ts → ~ts",[K,value(maps:get(K,Base,undefined)),value(V)])
    ||{K,V}<-lists:sort(maps:to_list(New)),maps:get(K,Base,undefined)=/=V],"\n").

error_text(stale_revision)->"Settings changed on the node. Refresh, reload live values and review the change again.";
error_text(stale_grant_revision)->"The grant revision changed. Reload live values before approving a change.";
error_text(recovery_in_progress)->"A recovery drain is in progress. Wait for it to finish, then reload provider settings.";
error_text(recovery_restoration_pending)->"A previous recovery drain still needs restoration. Inspect recovery status before changing provider settings.";
error_text(provider_change_committed_audit_pending)->"Provider settings were committed, but the audit acknowledgement is pending. Refresh and inspect the live revision; do not repeat the write blindly.";
error_text(operation_outcome_unknown)->"The action outcome is unknown. Refresh and inspect the live state before retrying; no automatic retry was sent.";
error_text(invalid_daily_budget)->"Use whole numbers from 0 to 1,000,000. The total-action allowance must cover the retry allowance.";
error_text(invalid_provider_form)->"Check model/roles, concurrent requests (1–64), weight (1–100), request timeout (1000–1800000 ms), and connect timeout (100–30000 ms).";
error_text(owner_capability_required)->"A matching private owner capability is required for this action.";
error_text(Why) when is_atom(Why)->format("The node declined the action: ~p. Refresh status before retrying.",[Why]);
error_text(_)->"The operation did not complete. Refresh status before retrying.".

row(P)->widget(frame,P,[{orient,horizontal},{spacing,10},{hexpand,true},{vexpand,false}]).
card(P,Name,Title,Value)->C=widget(frame,P,[{orient,vertical},{spacing,5},{margin,12},{class,"ops_card"},{hexpand,true},{vexpand,false}]),
    label(C,undefined,Title,[{class,"ops_kicker"}]),label(C,Name,Value,[{class,"ops_metric"},{wrap,true}]).
label(P,N,T)->label(P,N,T,[]).
label(P,N,T,Opts)->widget(label,N,P,[{label,T},{align,fill}|Opts]).
label(N,T)->gtkgs:config(N,{label,unicode:characters_to_binary(T)}).
entry(P,N,T)->widget(entry,N,P,[{text,T},{hexpand,true},{vexpand,false}]).
button(P,N,T)->widget(button,N,P,[{label,T}]).
field(P,L,T,N,V)->C=widget(frame,P,[{orient,vertical},{spacing,4},{hexpand,true},{vexpand,false}]),label(C,L,T),entry(C,N,V).
editor(P,N,T,H)->widget(editor,N,P,[{text,T},{editable,false},{min_height,H},{expand,true},{wrap,true}]).
text(N,T)->gtkgs:config(N,{text,unicode:characters_to_binary(T)}).
enable(N,B)->gtkgs:config(N,{enable,B}).
read_text(N)->case gtkgs:read(N,text) of B when is_binary(B)->trim(B);L when is_list(L)->trim(unicode:characters_to_binary(L));_-><<>> end.
notice(T)->label(ecai_ops_result,T).
trim(V) when is_binary(V)->unicode:characters_to_binary(string:trim(V));trim(V) when is_list(V)->trim(unicode:characters_to_binary(V)).
format(F,A)->unicode:characters_to_binary(io_lib:format(F,A)).
value(B) when is_binary(B)->B;value(L) when is_list(L)->format("~tp",[L]);value(V)->format("~p",[V]).
upper(A)->string:uppercase(value(A)).
join(L,Sep)->iolist_to_binary(lists:join(Sep,L)).
csv_text(B) when is_binary(B)->B;csv_text(L) when is_list(L)->join(L,", ").
time_text(T)->unicode:characters_to_binary(calendar:system_time_to_rfc3339(T,[{unit,second},{offset,"Z"}])).
clip(B,N) when byte_size(B)=<N->B;
clip(B,N)->
    Prefix=case unicode:characters_to_binary(binary:part(B,0,N)) of
        {incomplete,Good,_}->Good;{error,Good,_}->Good;Good->Good end,
    <<Prefix/binary,"\n[truncated]">>.
css()-> <<".ecai_ops { background: #101923; color: #e9f0f5; }\n"
".ecai_ops label { color: #e9f0f5; }\n"
".ecai_ops .ops_title { font-size: 21px; font-weight: 700; letter-spacing: 1px; }\n"
".ecai_ops .ops_heading { font-size: 17px; font-weight: 600; color: #9cddd8; }\n"
".ecai_ops .ops_card { background: #1a2b38; border: 1px solid #304958; border-radius: 10px; }\n"
".ecai_ops .ops_kicker { font-size: 10px; font-weight: 700; color: #9aafbd; }\n"
".ecai_ops .ops_metric { font-size: 15px; font-weight: 600; }\n"
".ecai_ops .ops_muted { color: #a7b8c5; font-size: 12px; }\n"
".ecai_ops .ops_notice { color: #e5cb89; padding: 6px; }\n"
".ecai_ops button { padding: 8px 12px; background: #d8e5ec; background-image: none; color: #152433; border: 1px solid #9bb2c1; }\n"
".ecai_ops button:hover { background: #edf4f8; }\n"
".ecai_ops button:active { background: #b7d4df; }\n"
".ecai_ops button:disabled { background: #293947; border-color: #405462; }\n"
".ecai_ops button label { color: #152433; }\n"
".ecai_ops button:disabled label { color: #a5b5c2; }\n"
".ecai_ops entry { min-height: 30px; background: #172631; color: #e9f0f5; border: 1px solid #527083; caret-color: #9cddd8; }\n"
".ecai_ops list, .ecai_ops textview, .ecai_ops textview text { background: #172631; color: #e9f0f5; }\n"
".ecai_ops row:selected { background: #315269; }\n">>.
