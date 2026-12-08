%% Observes registered process liveness and opt-in existing health-check MFAs.
%% Never creates a second provider registry or infers health from an LLM response body.
-module(damage_ntfy_monitor).
-license("Apache-2.0").
-behaviour(gen_server).
-export([start_link/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2,code_change/3]).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
init([]) ->
    process_flag(trap_exit,true), C = damage_ntfy_config:get(),
    case maps:get(supervisor_notifications,C) of
        true -> _ = logger:add_handler(damage_ntfy_system,damage_ntfy_logger,#{level => error});
        false -> ok
    end,
    _ = damage_ntfy_events:system(notification_service_started,#{component => ntfy}),
    T = erlang:send_after(maps:get(startup_grace_ms,C),self(),tick),
    {ok,#{c => C,jobs => #{},due => #{},timer => T}}.
handle_call(_,_,S) -> {reply,{error,bad_call},S}.
handle_cast(_,S) -> {noreply,S}.
handle_info(tick,S) ->
    C = maps:get(c,S),
    lists:foreach(fun(Name) ->
        Status = case whereis(Name) of undefined -> down; _ -> healthy end,
        ID = <<"process:",(atom_to_binary(Name,utf8))/binary>>,
        _ = damage_ntfy:health(system,ID,Status)
    end,maps:get(watched_processes,C)),
    S1 = lists:foldl(fun launch/2,S,maps:get(health_probes,C)),
    T = erlang:send_after(maps:get(monitor_interval_ms,C),self(),tick),
    {noreply,S1#{timer := T}};
handle_info({probe_result,Ref,Status},S) ->
    case maps:get(Ref,maps:get(jobs,S),undefined) of
        undefined -> {noreply,S};
        Job -> observe(Job,Status), {noreply,finish(Ref,S)}
    end;
handle_info({probe_timeout,Ref},S) ->
    case maps:get(Ref,maps:get(jobs,S),undefined) of
        undefined -> {noreply,S};
        Job ->
            observe(Job,down), Pid = maps:get(pid,Job),
            S1 = finish(Ref,S), exit(Pid,kill), {noreply,S1}
    end;
handle_info({'DOWN',Mon,process,_,_},S) ->
    case [{Ref,J} || {Ref,#{monitor := M}=J} <- maps:to_list(maps:get(jobs,S)),M =:= Mon] of
        [{Ref,Job}] -> observe(Job,down), {noreply,finish(Ref,S)};
        [] -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.
launch(#{id := ID,mfa := {M,F,A}}=P,S) ->
    Jobs = maps:get(jobs,S), Due = maps:get(due,S), Now = erlang:monotonic_time(millisecond),
    Busy = lists:any(fun(#{id := X}) -> X =:= ID end,maps:values(Jobs)),
    Ready = case maps:find(ID,Due) of error -> true; {ok,When} -> Now >= When end,
    case not Busy andalso Ready of
        false -> S;
        true ->
            Parent = self(), Ref = make_ref(),
            {Pid,Mon} = spawn_opt(fun() ->
                Status = try damage_ntfy_events:classify(apply(M,F,A)) catch _:_ -> down end,
                Parent ! {probe_result,Ref,Status}
            end,[link,monitor]),
            T = erlang:send_after(maps:get(timeout_ms,P,5000),self(),{probe_timeout,Ref}),
            Job = #{pid => Pid,monitor => Mon,timer => T,id => ID,category => maps:get(category,P,llm)},
            S#{jobs := Jobs#{Ref => Job},due := Due#{ID => Now+maps:get(interval_ms,P,60000)}}
    end.
observe(#{category := Cat,id := ID},Status) -> _ = damage_ntfy:health(Cat,ID,Status), ok.
finish(Ref,#{jobs := Jobs}=S) ->
    case maps:take(Ref,Jobs) of
        error -> S;
        {#{pid := Pid,monitor := Mon,timer := T},Rest} ->
            unlink(Pid), erlang:demonitor(Mon,[flush]), erlang:cancel_timer(T), S#{jobs := Rest}
    end.
terminate(_,S) ->
    erlang:cancel_timer(maps:get(timer,S)),
    lists:foreach(fun(#{pid := Pid}) -> unlink(Pid),exit(Pid,kill) end,maps:values(maps:get(jobs,S))),
    case maps:get(supervisor_notifications,maps:get(c,S)) of
        true -> _ = logger:remove_handler(damage_ntfy_system); false -> ok
    end, ok.
code_change(_,S,_) -> {ok,S}.
