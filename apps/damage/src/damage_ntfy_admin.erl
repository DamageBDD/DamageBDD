%% Serialized notification administration; Settings owns durable config writes.
-module(damage_ntfy_admin).
-license("Apache-2.0").
-behaviour(gen_server).
-export([start_link/0,view/0,action/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).
start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
view() -> call(view).
action(Action,Version) -> call({action,Action,Version}).
call(Msg) ->
    try gen_server:call(?MODULE,Msg,90000)
    catch exit:_ -> {error,notification_admin_unavailable} end.
init([]) ->
    process_flag(trap_exit,true),
    C = damage_ntfy_config:desired(),
    ok = damage_ntfy_config:activate(C),
    {ok,#{}}.
handle_call(view,_From,S) -> {reply,safe(fun view0/0),S};
handle_call({action,#{<<"action">> := <<"test">>,<<"topic">> := T},_Version},_From,S) ->
    {reply,safe(fun() -> test(T) end),S};
handle_call({action,A,V},_From,S) -> {reply,safe(fun() -> mutate(A,V) end),S};
handle_call(_,_,S) -> {reply,{error,bad_call},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info(_,S) -> {noreply,S}.
%% Leave a dead-owner marker until the replacement controller activates.
%% Erasing it here would expose pending app-env ACLs to an old broker.
terminate(_,_) -> ok.
code_change(_,S,_) -> {ok,S}.
safe(F) ->
    try F() catch _:_ -> {error,notification_admin_failed} end.

view0() ->
    case damage_settings:ntfy_view() of
        {ok,V} ->
            Active = damage_ntfy_config:get(), Desired = damage_ntfy_config:desired(),
            Status = case damage_ntfy:status() of
                M when is_map(M) -> M;
                _ -> #{ready => false}
            end,
            {ok,V#{runtime => Status#{enabled => maps:get(enabled,Active)},
                pending_apply => Active =/= Desired,
                active_public_url => damage_ntfy_config:effective_public_url(Active)}};
        Error -> Error
    end.
mutate(A,V) ->
    case damage_settings:ntfy_save(A,V) of
        {ok,Saved} ->
            {ok,C} = damage_ntfy_config:from_term(maps:get(ntfy_options,Saved)),
            Result = case apply_config(C) of
                ok -> damage_settings:ntfy_applied(maps:get(version,Saved));
                RuntimeError -> RuntimeError
            end,
            Applied = Result =:= ok,
            %% Never falsely report failure as a reverted save. A new token is
            %% returned once after persistence, even if runtime activation failed.
            {ok,maps:merge(maps:with([device_token,device_id],Saved),
                #{saved => true,applied => Applied,version => maps:get(version,Saved),
                  apply_error => case Result of
                      ok -> null;
                      {error,Why} when is_atom(Why) -> atom_to_binary(Why,utf8);
                      _ -> <<"runtime_apply_failed">>
                  end})};
        Error -> Error
    end.
apply_config(C) ->
    %% Stop old subscribers before changing authority. On failure stay closed,
    %% rather than rolling back a credential revocation to the old ACLs.
    case supervisor:terminate_child(damage_ntfy_sup,damage_ntfy_runtime_sup) of
        ok ->
            ok = damage_ntfy_config:activate(C),
            case supervisor:restart_child(damage_ntfy_sup,damage_ntfy_runtime_sup) of
                {ok,_} -> ok;
                {ok,_,_} -> ok;
                _ ->
                    ok = damage_ntfy_config:activate(C#{enabled := false}),
                    {error,runtime_start_failed}
            end;
        _ -> {error,runtime_stop_failed}
    end.
test(T) ->
    C = damage_ntfy_config:get(),
    Topics = [maps:get(system_topic,C),maps:get(llm_topic,C)] ++
        maps:values(maps:get(account_topics,C)) ++
        lists:flatmap(fun(D) -> maps:get(read,D,[]) end,maps:get(tokens,C)),
    case is_binary(T) andalso lists:member(T,Topics) of
        false -> {error,unknown_notification_topic};
        true ->
            case damage_ntfy:publish(T,#{title => <<"DamageBDD connection test">>,
                message => <<"Your DamageBDD notification connection is working.">>,
                priority => 3,tags => [<<"test_tube">>,<<"damagebdd">>]}) of
                {ok,E} -> {ok,#{published => true,id => maps:get(id,E)}};
                Error -> Error
            end
    end.
