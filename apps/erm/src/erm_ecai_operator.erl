%% Native-desktop adapter. The owner capability stays in a local private file,
%% is read only for the selected operation, and is never returned to the UI.
%% No caller-controlled module/function names and no public HTTP entry point.
-module(erm_ecai_operator).
-include_lib("kernel/include/file.hrl").
-export([show/0,target/0,ui_status/0,snapshot/0,owner_status/0,default_profile/0,
         preview_profile/1,approve_profile/3,update_budget/3,revoke/2,
         control/1,update_provider/3,probe_provider/2,workflow/1]).

show()->erm_ecai_operator_ui:show().
ui_status()->erm_ecai_operator_ui:diagnostics().
target()->application:get_env(erm,autonomy_damage_node,node()).
snapshot()->rpc(snapshot,[],read).
workflow(Id)->rpc(workflow,[Id],read).

owner_status()->
    File=capability_file(),
    case private_bytes(File,32,4096) of
        {ok,Proof}->case rpc(owner_status,[Proof],read) of
            ok->#{authorized=>true,available=>true,owner_token_file=>File,reason=>authorized};
            {error,Reason}->#{authorized=>false,available=>true,owner_token_file=>File,reason=>Reason};
            _->#{authorized=>false,available=>true,owner_token_file=>File,reason=>owner_check_failed}
        end;
        {error,Reason}->#{authorized=>false,available=>false,owner_token_file=>File,reason=>Reason}
    end.

default_profile()->case application:get_env(erm,autonomy_profile_file) of
    {ok,P}->P;
    _->filename:join(filename:dirname(filename:dirname(capability_file())),"recovery-grant.config")
end.

preview_profile(File)->
    case profile_bytes(File) of
        {ok,G,Hash}->case rpc(preview_grant,[G],read) of
            {ok,Grant}->{ok,#{grant=>Grant,sha256=>Hash}};
            Error->Error
        end;
        Error->Error
    end.

approve_profile(File,ExpectedRevision,ExpectedHash) when is_binary(ExpectedHash),byte_size(ExpectedHash)=:=64->
    %% Parse exactly the bytes which were hashed, then bind approval to those
    %% same bytes. A file changed after its preview needs a fresh review.
    case profile_bytes(File) of
        {ok,G,ExpectedHash}->with_owner(approve,[G,ExpectedRevision]);
        {ok,_,_}->{error,profile_changed_since_preview};
        Error->Error
    end;
approve_profile(_,_,_)->{error,profile_preview_required}.

update_budget(Id,Revision,Limits)->with_owner(update_budget,[Id,Revision,Limits]).
revoke(Id,Revision)->with_owner(revoke,[Id,Revision]).
control(Action) when Action=:=pause;Action=:=resume;Action=:=run_now->
    with_owner(control,[Action]);
control(_)->{error,unsupported_operation}.
update_provider(Id,Revision,Edits)->with_owner(update_provider,[Id,Revision,Edits]).
probe_provider(Id,Revision)->with_owner(probe_provider,[Id,Revision]).

with_owner(Function,Args)->case private_bytes(capability_file(),32,4096) of
    {ok,Proof}->rpc(Function,Args++[Proof],mutation);
    Error->Error
end.

capability_file()->case application:get_env(erm,autonomy_owner_token_file) of
    {ok,P} when is_binary(P);is_list(P)->P;
    _->case target()=:=node() of
        true->application:get_env(ecai,autonomy_owner_token_file,
                    "/var/lib/damage/autonomy/setup/keys/owner.cap");
        false->"/var/lib/damage/autonomy/setup/keys/owner.cap"
    end
end.

profile_bytes(File)->
    case private_bytes(File,1,262144) of
        {ok,B}->try
            {ok,Tokens,_}=erl_scan:string(unicode:characters_to_list(B)),
            {ok,G}=erl_parse:parse_term(Tokens),true=is_map(G),
            {ok,G,string:lowercase(binary:encode_hex(crypto:hash(sha256,B)))}
        catch _:_->{error,invalid_profile_file} end;
        {error,_}->{error,private_profile_file_required}
    end.

private_bytes(P,Min,Max) when is_binary(P);is_list(P)->
    case file:read_link_info(P) of
        {ok,#file_info{type=regular,mode=Mode,size=N}} when Mode band 8#077=:=0,N>=Min,N=<Max->
            case file:read_file(P) of
                {ok,B} when byte_size(B)>=Min,byte_size(B)=<Max->{ok,B};
                _->{error,private_owner_capability_file_required}
            end;
        _->{error,private_owner_capability_file_required}
    end;
private_bytes(_,_,_)->{error,private_owner_capability_file_required}.

%% Bound local calls too: a settings write may outlive its acknowledgement.
%% Timeouts are reported as uncertain for mutations, never as proof of failure.
rpc(Function,Args,Kind)->
    case target() of
        Target when is_atom(Target)->
            Parent=self(),Ref=make_ref(),Timeout=timeout(Kind),
            {Pid,Monitor}=spawn_monitor(fun()->
                process_flag(sensitive,true),
                Parent!{Ref,invoke(Target,Function,Args,Timeout,Kind)}
            end),
            receive
                {Ref,Reply}->erlang:demonitor(Monitor,[flush]),Reply;
                {'DOWN',Monitor,process,Pid,_}->{error,operation_outcome(Kind)}
            after Timeout->
                exit(Pid,kill),
                receive {'DOWN',Monitor,process,Pid,_}->ok after 1000->ok end,
                receive {Ref,_}->ok after 0->ok end,
                {error,operation_outcome(Kind)}
            end;
        _->{error,configured_node_atom_required}
    end.
timeout(read)->20000;
timeout(mutation)->45000.
operation_outcome(read)->node_unavailable;
operation_outcome(mutation)->operation_outcome_unknown.
invoke(Target,Function,Args,Timeout,Kind)->
    try
        case Target=:=node() of
            true->case code:ensure_loaded(ecai_autonomy_console) of
                {module,_}->case erlang:function_exported(ecai_autonomy_console,Function,length(Args)) of
                    true->apply(ecai_autonomy_console,Function,Args);
                    false->{error,operator_backend_update_required}
                end;
                _->{error,operator_backend_update_required}
            end;
            false->erpc:call(Target,ecai_autonomy_console,Function,Args,Timeout)
        end
    catch
        error:{erpc,noconnection}->{error,operation_outcome(Kind)};
        error:{erpc,timeout}->{error,operation_outcome(Kind)};
        _:_->{error,operation_outcome(Kind)}
    end.
