%% Native owner consent and operator timeline. This module is deliberately not
%% exposed through erm_http's unauthenticated module-action route.
-module(erm_autonomy).
-include_lib("kernel/include/file.hrl").
-export([show/0, start/2, approve/3, revoke/3, preview/1, snapshot/1, export/3]).

%% Current operator view discovers the live grant instead of reusing a stale
%% setup profile. start/2 remains the explicit legacy profile-review window.
show()->erm_ecai_operator:show().

%% Profile and capability are local owner-controlled files, outside the repo.
%% start/2 assumes the authenticated ERM desktop and GTK stack are already up.
start(ProfileFile, OwnerTokenFile) ->
    case {file:consult(ProfileFile), secret(OwnerTokenFile)} of
        {{ok,[Grant]}, {ok,_}} when is_map(Grant) ->
            spawn(fun() -> window(Grant, OwnerTokenFile) end);
        _ -> {error, invalid_owner_profile_or_capability}
    end.

approve(Grant, Parent, OwnerTokenFile) ->
    case preview(Grant) of
        {ok, Text} ->
            case gtkgs:message_dialog(Parent, Text,
                    [{caption,"Enable owner maintenance"}, {style,[yes_no,warning]}]) of
                yes -> with_secret(OwnerTokenFile, fun(Token) ->
                    call(Grant,ecai_autonomy_policy,install,[Grant,Token]) end);
                _ -> {error, consent_not_granted}
            end;
        Error -> Error
    end.

revoke(Grant, Parent, OwnerTokenFile) ->
    case gtkgs:message_dialog(Parent,
            "Revoke this maintenance grant? New actions will stop. An already authorized rollback may finish.",
            [{caption,"Revoke maintenance"},{style,[yes_no,warning]}]) of
        yes -> with_secret(OwnerTokenFile, fun(Token) ->
            call(Grant,ecai_autonomy_policy,revoke,[maps:get(id,Grant),Token]) end);
        _ -> {error, consent_not_granted}
    end.

preview(Grant) ->
    case ecai_autonomy_policy:validate(Grant) of
        {ok, G} ->
            Scope=maps:get(scope,G), Actions=maps:get(actions,G),
            {ok, iolist_to_binary(io_lib:format(
                "Authorize maintenance for ~ts on ~ts?~n~n"
                "Repository: ~ts~nRemote: ~ts~nRelease directory: ~ts~n"
                "Actions: ~p~nLimits: ~p~nRecovery: ~p~n~n"
                "These are standing permissions. Covered work will run without another dialog. "
                "Ambiguous inference retries can consume duplicate provider usage. "
                "Release rollback does not undo data migrations, payments or NFT transactions. "
                "The full profile is shown in the window; changing its scope needs a new grant.",
                [maps:get(owner,G),maps:get(node,Scope),maps:get(repo_root,Scope,<<"none">>),
                 maps:get(remote_url,Scope,<<"none">>),maps:get(release_root,Scope,<<"none">>),
                 [K||{K,true}<-maps:to_list(Actions)],maps:get(limits,G,#{}),maps:get(recovery,G,#{})]))};
        Error -> Error
    end.

snapshot(G) ->
    #{controller=>call(G,ecai_autonomy_controller,status,[]),
      jobs=>call(G,ecai_autonomy_controller,jobs,[]),
      external_revocation=>call(G,ecai_autonomy_delivery,revocation_status,[maps:get(id,G)]),
      journal=>call(G,ecai_workflow_journal,status,[])}.

export(Grant, WorkflowId, Destination) ->
    case call(Grant,ecai_workflow_journal,export,[WorkflowId]) of
        {ok, Bundle} ->
            %% Private evidence is exported locally, never uploaded implicitly.
            file:write_file(Destination,io_lib:format("~tp.~n",[Bundle]),[exclusive]);
        Error -> Error
    end.

window(G,TokenFile) ->
    Server=gtkgs:server(),
    Tree=[{window,autonomy_window,[{title,"ECAI owner maintenance"},{size,{900,720}},
              {orient,vertical}],[
        {label,autonomy_intro,[{label,{text,"Standing owner policy, releases and recovery"}},{border,10}]},
        {editor,autonomy_profile,[{text,io_lib:format("~tp",[G])},{editable,false},{expand,true},{proportion,1}],[]},
        {frame,autonomy_buttons,[{orient,horizontal}],[
            {button,autonomy_enable,[{label,"Authorize profile"},{data,authorize}]},
            {button,autonomy_pause,[{label,"Pause new work"},{data,pause}]},
            {button,autonomy_resume,[{label,"Resume"},{data,resume}]},
            {button,autonomy_revoke,[{label,"Revoke grant"},{data,revoke}]},
            {button,autonomy_refresh,[{label,"Refresh"},{data,refresh}]}]},
        {entry,autonomy_workflow,[{text,"Paste a workflow ID and press Return"},{expand,true}]},
        {editor,autonomy_status,[{text,"Loading status..."},{editable,false},{expand,true},{proportion,2}],[]}
    ]}],
    case gtkgs:create_tree(Server,Tree) of
        {ok,[Window]} -> gtkgs:config(Window,{map,true}), gtkgs:sync(),
                        self() ! refresh, loop(G,TokenFile);
        Error -> logger:error("ERM maintenance window unavailable: ~p",[Error])
    end.

loop(G,TokenFile) ->
    receive
        {gtkgs,autonomy_enable,click,authorize,[]} ->
            show(approve(G,autonomy_window,TokenFile)), loop(G,TokenFile);
        {gtkgs,autonomy_revoke,click,revoke,[]} ->
            show(revoke(G,autonomy_window,TokenFile)), loop(G,TokenFile);
        {gtkgs,autonomy_pause,click,pause,[]} ->
            show(call(G,ecai_autonomy_controller,pause,[])), loop(G,TokenFile);
        {gtkgs,autonomy_resume,click,resume,[]} ->
            show(call(G,ecai_autonomy_setup,resume,[])), loop(G,TokenFile);
        {gtkgs,autonomy_refresh,click,refresh,[]} ->
            show(snapshot(G)), loop(G,TokenFile);
        {gtkgs,autonomy_workflow,keypress,_,['Return',Text]} ->
            show(call(G,ecai_workflow_journal,events,[unicode:characters_to_binary(Text)])),
            inspect_loop(G,TokenFile);
        refresh -> show(snapshot(G)), loop(G,TokenFile);
        {gtkgs,autonomy_window,destroy,_,_} -> ok;
        stop -> gtkgs:destroy(autonomy_window);
        _ -> loop(G,TokenFile)
    after 5000 -> show(snapshot(G)), loop(G,TokenFile)
    end.

%% Keep inspected evidence visible until Refresh, instead of the status timer
%% overwriting it while the owner reads a failed step or rollback receipt.
inspect_loop(G,TokenFile) ->
    receive Msg -> self() ! Msg, loop(G,TokenFile) end.

show(T) -> gtkgs:config(autonomy_status,{text,io_lib:format("~tp",[T])}).
call(G,M,F,Args) ->
    %% Target is an existing configured atom, never created from UI data.
    Target=application:get_env(erm,autonomy_damage_node,node()),
    case atom_to_binary(Target,utf8)=:=maps:get(node,maps:get(scope,G)) of
        true when Target=:=node() -> try apply(M,F,Args) catch _:_->{error,node_unavailable} end;
        true -> try erpc:call(Target,M,F,Args,30000) catch _:_->{error,node_unavailable} end;
        false -> {error,node_scope_mismatch}
    end.
with_secret(File,F) -> case secret(File) of {ok,Token}->F(Token); Error->Error end.
secret(File) ->
    case file:read_link_info(File) of
        {ok,#file_info{type=regular,mode=Mode,size=Size}} when Mode band 8#077 =:= 0,
                                                              Size>=32,Size=<4096 ->
            file:read_file(File);
        _ -> {error,private_owner_capability_file_required}
    end.
