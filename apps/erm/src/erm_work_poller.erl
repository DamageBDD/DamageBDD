%% Nonblocking Downloads intake and publication of observer snapshots.
-module(erm_work_poller).
-behaviour(gen_server).
-export([start_link/1,init/1,handle_info/2,handle_call/3,handle_cast/2]).

start_link(Config) -> gen_server:start_link(?MODULE,Config,[]).

init(#{repo:=Repo,home:=Home,owner:=Owner,profile:=Profile}=Config) ->
    process_flag(sensitive,true),
    Ms = erm_work_watch:interval(),
    Dir = erm_work_watch:directory(),
    Home = erm_work_worker:home(Repo),
    {Mark,Queue} = erm_work_store:with(Repo,true,fun(S) ->
        {length(maps:get(events,S)),erm_work_auto:queue(S)}
    end),
    %% Preserve the event cursor across an OTP restart of this child.
    Prior = case erm_work_worker:read(Home) of
        #{<<"instance">>:=Owner}=Prev -> Prev;
        _ ->
            Initial = #{<<"state">>=><<"running">>,<<"instance">>=>Owner,
              <<"pid">>=>list_to_integer(os:getpid()),<<"repository">>=>Repo,
              <<"host">>=><<"erm_sup">>,<<"node">>=>atom_to_binary(node()),<<"uid">>=>erm_work_os:uid(),
              <<"downloads">>=>Dir,<<"poll_ms">>=>Ms,<<"profile">>=>Profile,
              <<"seq">>=>0,<<"frames">>=>[],<<"verification">>=>Queue,
              <<"mark">>=>Mark,<<"last_results">>=>[]},
            case Queue of
                [] -> Initial;
                _ -> append(Initial,#{<<"changed">>=>true,<<"downloads">>=>Dir,
                     <<"message">>=><<"Existing verification queue">>,<<"verification">>=>Queue,
                     <<"replies">>=>[],<<"results">>=>[]})
            end
    end,
    %% Publish the worker VM's own limit, even when the CLI is newer.
    Status = Prior#{<<"release_wall_ms">>=>erm_work_verify:release_wall_ms()},
    ok = erm_work_worker:publish(Home,Status),
    self() ! poll,
    Last = #{repo=>Repo,directory=>Dir,mark=>maps:get(<<"mark">>,Status),
             queue=>maps:get(<<"verification">>,Status)},
    {ok,Config#{cursor=>Last,status=>Status,interval=>Ms}}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info(poll,#{repo:=Repo,home:=Home,owner:=Owner,
                   parent:=Parent,cursor:=Cursor,status:=Old,interval:=Ms}=S) ->
    Drain = erm_work_worker:stopping(Home,Owner) orelse not erm_work_control:enabled(Home),
    try erm_work_auto:service_tick(S,Cursor,Drain) of
        {Report,Next} ->
            Idle = maps:get(worker,Next,undefined) =:= undefined andalso
                (not Drain orelse erm_work_pilot_worker:active(maps:get(supervisor,S)) =:= []),
            Phase = case {Drain,Idle} of
                {true,true} -> <<"stopped">>;
                {true,_} -> <<"stopping">>;
                _ -> <<"running">>
            end,
            Base = maps:remove(<<"paused">>,Old#{<<"state">>:=Phase,
                <<"mark">>:=maps:get(mark,Next),<<"downloads">>:=maps:get(<<"downloads">>,Report),
                <<"verification">>:=maps:get(<<"verification">>,Report),
                <<"pool">>=>maps:get(<<"pool">>,Report,#{})}),
            New = case erm_work_auto:announce(Report,Cursor) of
                true -> append(Base,Report);
                false -> Base
            end,
            save(Home,Old,New),
            case Phase of
                <<"stopped">> -> Parent ! {drained,Owner};
                _ -> erlang:send_after(Ms,self(),poll)
            end,
            {noreply,S#{cursor:=Next,status:=New}}
    catch
        throw:{work_error,Why} ->
            %% Trust is checked before every scan and every ledger mutation.
            %% Revocation ends the service. Brief lock contention is retryable.
            case trusted(Repo) of
                true ->
                    Paused = pause(Old,iolist_to_binary(Why)),
                    save(Home,Old,Paused),
                    erlang:send_after(max(Ms,500),self(),poll),
                    {noreply,S#{status:=Paused}};
                false ->
                    save(Home,Old,Old#{<<"state">>:= <<"stopped">>}),
                    Parent ! {drained,Owner},
                    {noreply,S}
            end
    end;
handle_info(_,S) -> {noreply,S}.

trusted(Repo) ->
    try erm_work_trust:observe(Repo),true catch _:_ -> false end.

save(_,Same,Same) -> ok;
save(Home,_,New) -> erm_work_worker:publish(Home,New).

pause(#{<<"paused">>:=Why}=Old,Why) -> Old;
pause(Old,Why) -> append(Old#{<<"paused">>=>Why},#{<<"paused">>=>Why}).

append(#{<<"seq">>:=Seq,<<"frames">>:=Frames}=S,Report) ->
    N = Seq+1,
    Recent = lists:sublist(lists:reverse(Frames),15),
    Updated = S#{<<"seq">>:=N,<<"frames">>:=lists:reverse(Recent,[Report#{<<"seq">>=>N}])},
    case maps:get(<<"results">>,Report,[]) of
        [] -> Updated;
        Results -> Updated#{<<"last_results">>:=Results}
    end.
