%% One read/planning loop per EUnit lease. Each action is an independent
%% temporary OTP child. Slow turns never run on the poller or the GTK loop.
-module(erm_work_pilot_worker).
-behaviour(gen_server).
-export([start_link/1,init/1,handle_info/2,handle_call/3,handle_cast/2,
         active/1,start_task/4,task/4]).
-import(erm_work_pilot,[load/1,update/2,edit/3,find/2,view/1,allowed/2,plan/3]).
-import(erm_work_os,[require/2]).

start_link(Config) -> gen_server:start_link(?MODULE,Config,[]).
init(C) ->
    process_flag(sensitive,true),
    self() ! tick,
    {ok,C}.
handle_call(_,_,C) -> {reply,{error,unsupported},C}.
handle_cast(_,C) -> {noreply,C}.
handle_info(tick,#{repo:=Repo,home:=Home,owner:=Owner}=Config) ->
    Delay=try
        case erm_work_worker:can_claim(Home,Owner) of
            true ->
                C=erm_work_pilot:context(Repo),
                case load(C) of
                    #{mode:= <<"observer">>} -> 2000;
                    #{jobs:=[]} -> 2000;
                    Q -> schedule(Config,C,Q), 1000
                end;
            false -> 2000
        end
    catch _:_ -> 5000 end,
    erlang:send_after(Delay,self(),tick), {noreply,Config};
handle_info(_,S) -> {noreply,S}.

active(Sup) ->
    [{Id,A} || {{pilot_task,Id,A},Pid,worker,_} <- supervisor:which_children(Sup),
               is_pid(Pid),is_process_alive(Pid)].

schedule(#{supervisor:=Sup}=Config,C,Q=#{mode:=Mode,jobs:=Jobs}) ->
    Running=active(Sup),
    Free=4-length(Running),
    case Free>0 andalso lists:any(fun(#{done:=D})->not D end,Jobs) of
        false -> ok;
        true ->
            V=view(C),
            Ready=[{rank(A),J,A} || J=#{id:=Id,done:=false} <- Jobs,
                not lists:keymember(Id,1,Running),
                A <- [next(J,Q,V)], allowed(Mode,A) orelse A=:=recover orelse A=:=done],
            Ordered=lists:keysort(1,Ready),
            %% Stop admitting new turns once publication is ready. Otherwise
            %% this worker could move main under its own in-flight repairs.
            Selected=case {lists:any(fun({_,A})->single(A) end,Running),Ordered} of
                {true,_} -> [];
                {_,[{Rank,_,_}=One|_]} when Rank=<3 ->
                    case Running=:=[] andalso erm_work_service:active_jobs(Sup)=:=[] of
                        true -> [One];
                        false -> []
                    end;
                _ -> lists:sublist(Ordered,Free)
            end,
            lists:foreach(fun({_,#{id:=Id},A}) ->
                %% Child specs can appear in supervisor reports. No prompt,
                %% ledger or candidate bytes cross this boundary.
                Args=[Config,C,{Id,A,maps:get(epoch,Q)},maps:get(main,V)],
                Spec=#{id=>{pilot_task,Id,A},start=>{?MODULE,start_task,Args},
                       restart=>temporary,shutdown=>5000,type=>worker,modules=>[?MODULE]},
                _=supervisor:start_child(Sup,Spec)
            end,Selected)
    end.

%% Only an inactive reservation can be recovered. The job-specific lock
%% also fences an earlier process in another BEAM or supervisor generation.
next(#{lease:=Lease},_,_) when is_map(Lease) -> recover;
next(J,Q,V) -> element(1,plan(J,Q,V)).
single(A) -> lists:member(A,[accept,queue,merge,conflict]).
rank(merge)->0;
rank(queue)->1;
rank(accept)->2;
rank(conflict)->3;
rank(repair)->4;
rank(dispatch)->5;
rank(_)->6.

start_task(Config,C,Step,V) -> proc_lib:start_link(?MODULE,task,[Config,C,Step,V]).
task(Config,#{dir:=Dir}=C,{Id,Action,Epoch},Main) ->
    process_flag(sensitive,true),
    proc_lib:init_ack({ok,self()}),
    try
        erm_work_os:try_lock(filename:join(Dir,<<Id/binary,".lock">>),fun() ->
            case live(Config,C) of
                true ->
                    #{epoch:=Epoch}=Q=load(C),
                    Job=find(Q,Id),
                    #{main:=Main}=V=view(C),
                    Action=next(Job,Q,V),
                    perform(Config,C,Job,Action,Epoch,V);
                false -> ok
            end
        end)
    catch _:_ -> ok end.

live(#{home:=Home,owner:=Owner,profile:= <<"eunit">>},#{repo:=Repo}=C) ->
    erm_work_worker:can_claim(Home,Owner) andalso erm_work_pilot:context(Repo)=:=C;
live(_,_) -> false.

perform(_,C,J=#{id:=Id},A,E,_) when A=:=recover; A=:=done ->
    update(C,fun(Q=#{epoch:=Epoch}) ->
        true=E=:=Epoch, true=find(Q,Id)=:=J,
        edit(Q,Id,fun
            (Row) when A=:=done -> Row#{done:=true};
            (Row=#{lease:=#{action:= <<"create">>}}) -> Row#{lease:=null};
            (Row=#{lease:=L,attempts:=Log}) ->
                Row#{lease:=null,attempts:=Log++[L#{<<"result">>=><<"interrupted">>}],
                     blocked:= <<"Interrupted action. Check Git, chat and item history before continuing manually.">>}
        end)
    end);
perform(Config,C,J=#{id:=Id,item:=Item,rev:=Rev},A,E,#{main:=Main,items:=Index}) ->
    I=maps:get(Item,Index,#{}),
    L=#{action=>atom_to_binary(A),input=>erm_work_pilot:input(A,I,Main),
        <<"key">>=>erm_work_os:key(),<<"at">>=>erlang:system_time(second),<<"main">>=>Main},
    update(C,fun(Q) ->
        true=maps:get(epoch,Q)=:=E andalso allowed(maps:get(mode,Q),A) andalso find(Q,Id)=:=J,
        edit(Q,Id,fun(Row)->Row#{lease:=L} end)
    end),
    Guard=fun() ->
        try
            Q=load(C), #{lease:=L,rev:=Rev,paused:=false}=find(Q,Id),
            maps:get(epoch,Q)=:=E andalso allowed(maps:get(mode,Q),A) andalso live(Config,C)
        catch _:_ -> false end
    end,
    Outcome=try
        case Guard() of
            true -> execute(C,J,A,I,Main,Guard);
            false -> busy
        end
    catch
        throw:{work_error,<<"Workbench is busy.",_/binary>>} when A=:=create -> busy;
        throw:{work_error,Why} -> {error,Why};
        _:_ -> {error,<<"Interrupted action. Inspect the local history.">>}
    end,
    update(C,fun(Q) ->
        edit(Q,Id,fun(#{lease:=Current}=Row) ->
            true=Current=:=L,
            complete(Row#{lease:=null},L,Outcome)
        end)
    end).

execute(#{repo:=R},#{id:=Id,scope:=Scope,prompt:=Prompt},create,_,_,Guard) ->
    %% keyed/8 can resume a partial reservation without duplicating a branch.
    With=fun(F)->erm_work_store:with(R,true,fun(S)->
        require(Guard(),"Queue paused before session creation"),F(S)
    end) end,
    Result=erm_work_flow:keyed(R,With,<<"pilot">>,Prompt,Scope,null,<<"pilot-",Id/binary>>,true),
    case Result of
        #{<<"id">>:=Item,<<"state">>:= <<"exported">>,<<"token">>:=Token,<<"intent">>:=Prompt,<<"pilot_id">>:=Id}
          when is_binary(Token) -> {created,Item,Token};
        _ -> {error,<<"Unexpected session state. Inspect work history.">>}
    end;
execute(#{repo:=R}=C,#{item:=Id,token:=Token},A,I,M,Guard)
  when A=:=dispatch; A=:=repair; A=:=conflict ->
    case erm_work_pilot_codex:run(R,I,M,A,Guard) of
        ok ->
            #{items:=Index}=view(C),
            case maps:get(Id,Index) of
                #{<<"token">>:=Token,<<"codex_token">>:=Token,<<"candidate">>:=Cand}
                  when is_binary(Cand) ->
                    require(A=:=conflict orelse Cand=/=maps:get(<<"candidate">>,I),
                            "Codex returned no changed candidate. Inspect the conversation."),
                    {submitted,Cand};
                _ -> {error,<<"Codex submission unconfirmed. Inspect the original thread.">>}
            end;
        Other -> Other
    end;
execute(#{repo:=R},_,A,I,M,Guard) when A=:=accept;A=:=queue;A=:=merge ->
    erm_work_pilot_merge:run(R,I,M,A,Guard).

complete(J,_,busy) -> J;
complete(J=#{attempts:=Old},L,Result) ->
    Status=case Result of
        {created,I,T} -> J#{item:=I,token:=T};
        {submitted,C} -> J#{candidate:=C};
        ok -> J;
        {error,Reason} -> J#{blocked:=erm_work_info:display(Reason,280)}
    end,
    Log=L#{<<"result">>=>case maps:get(blocked,Status) of null-> <<"ok">>; B-> B end},
    Status#{attempts:=Old++[Log]}.
