%% Optional per-checkout prompt spool. Separate from native.lock, the work
%% ledger and the Downloads inbox. Never infer ownership from titles.
-module(erm_work_pilot).
-include_lib("kernel/include/file.hrl").
-import(erm_work_os,[require/2,digest/1,key/0]).
-export([command/4,enqueue/4,enqueue/5,status/1,context/1,load/1,update/2,find/2,edit/3,
         plan/3,allowed/2,view/1,proposed/2,managed/1,input/3]).
-define(MAX, 33554432).

command(R,<<"pilot">>,_,_) -> status(R);
command(R,<<"pilot-add">>,Prompt,Opts) ->
    add(R,Prompt,maps:get(<<"--scope">>,Opts),maps:get(<<"--request-id">>,Opts,key()),
        maps:get(<<"--after">>,Opts,null),any);
command(R,<<"pilot-mode">>,Mode,Opts) ->
    C=context(R),
    update(C,fun(Q) ->
        case Mode of
            <<"observer">> -> ok;
            _ ->
                Pins=pins(C,Q,head(C)),
                require(maps:is_key(Mode,Pins) andalso maps:get(Mode,Pins) =:= maps:get(<<"--confirm">>,Opts,null),
                    "Review pilot --json and confirm the current pin for this mode.")
        end,
        Q#{mode:=Mode,epoch:=key()}
    end),
    #{<<"mode">>=>Mode};
command(R,<<"pilot-detail">>,Id,_) ->
    J=find(load(context(R)),Id),
    maps:with([id,prompt,scope,attempts,blocked,item,paused,depends,detached,done,lease],J);
command(R,<<"pilot-detach">>,Id,_) ->
    update(context(R),fun(Q) ->
        edit(Q,Id,fun(J) ->
            require(maps:get(lease,J)=:=null,"Hold the prompt and let the current action finish first."),
            J#{detached=>true,rev:=key()}
        end)
    end),
    #{<<"id">>=>Id,<<"detached">>=>true};
command(R,Cmd,Id,_) when Cmd =:= <<"pilot-hold">>; Cmd =:= <<"pilot-resume">> ->
    Pause=Cmd =:= <<"pilot-hold">>,
    update(context(R),fun(Q) ->
        edit(Q,Id,fun(J) ->
            %% Never clear reservations, budgets or uncertain delivery on resume.
            J#{paused:=Pause,rev:=key()}
        end)
    end),
    #{<<"id">>=>Id,<<"paused">>=>Pause}.

enqueue(R,P,S,K) -> enqueue(R,P,S,K,any).
enqueue(R,P,S,K,Mode) -> add(R,P,S,K,null,Mode).
add(R,P,S,K,After,Expected) ->
    C=context(R),
    require(is_binary(P) andalso byte_size(P)=<32768 andalso
        unicode:characters_to_binary(P)=:=P andalso
        re:run(P,<<"[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F\\x7F]">>,[{capture,none}])=:=nomatch
        andalso erm_work_info:display(P,80)=/= <<>>, "Enter a UTF-8 prompt up to 32768 bytes."),
    require(is_binary(K) andalso re:run(K,<<"^[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}\\z">>,
                                       [{capture,none}])=:=match,"Invalid request ID"),
    require(is_binary(S) andalso erm_work_git:scope_paths(S)=:=[S],"Select one apps/NAME scope"),
    Prompt=binary:replace(P,<<"\r\n">>,<<"\n">>,[global]),
    H=digest(term_to_binary({Prompt,S,After})),
    Q=update(C,fun(Q0=#{jobs:=Jobs,keys:=Keys}) ->
        require(Expected=:=any orelse maps:get(mode,Q0)=:=Expected,"Queue mode changed. Refresh the plan."),
        case After of
            null -> ok;
            _ -> require(not maps:get(detached,find(Q0,After),false),"Select an attached prerequisite.")
        end,
        case maps:find(K,Keys) of
            {ok,{H,_}} -> Q0;
            {ok,_} -> require(false,"Request ID already used for another prompt.");
            error ->
                Pending=[J || J=#{done:=false} <- Jobs, not maps:get(detached,J,false)],
                {Id,Next}=case [I || #{hash:=D,id:=I} <- Pending,D=:=H] of
                    [Existing|_] -> {Existing,Jobs};
                    [] ->
                        require(length(Pending)<256,"Prompt queue full (256)."),
                        New=key(),
                        Job=#{id=>New,scope=>S,hash=>H,prompt=>Prompt,item=>null,token=>null,
                              candidate=>null,depends=>After,paused=>false,done=>false,
                              rev=>key(),blocked=>null,lease=>null,attempts=>[]},
                        {New,Jobs++[Job]}
                end,
                Q0#{jobs:=Next,keys:=Keys#{K=>{H,Id}}}
        end
    end),
    {H,Id}=maps:get(K,maps:get(keys,Q)),
    #{<<"mode">>=>maps:get(mode,Q),<<"id">>=>Id}.

%% A replacement checkout at the same path must not inherit active policy.
context(Repo) ->
    Common=erm_work_trust:observe(Repo),
    Key=digest(term_to_binary([{P,identity(P)} || P <- [Repo,Common]])),
    Dir=filename:join([erm_work_os:state(),<<"erm">>,<<"pilot">>,Key]),
    #{repo=>Repo,common=>Common,home=>filename:join(Common,<<"erm-work">>),dir=>Dir,
      file=>filename:join(Dir,<<"queue.etf">>),identity=>Key}.

identity(P) ->
    {ok,#file_info{type=directory,major_device=D,inode=N}}=file:read_link_info(P),
    {D,N}.

private(Path,Kind) ->
    U=erm_work_os:uid(),
    case file:read_link_info(Path) of
        {ok,#file_info{type=Kind,uid=U,mode=M,size=Size}=Info}
          when M band 8#077 =:= 0, Size =< ?MAX -> Info;
        _ -> require(false,"Unsafe or oversized prompt queue. Preserve it and inspect permissions.")
    end.

load(#{file:=F,identity:=Key,dir:=D}) ->
    case file:read_link_info(F) of
        {error,enoent} ->
            #{identity=>Key,epoch=>null,mode=><<"observer">>,jobs=>[],keys=>#{}};
        _ ->
            private(D,directory),
            private(F,regular),
            try
                {ok,<<"ERMP",1,Hash:32/binary,Data/binary>>}=file:read_file(F),
                Hash=crypto:hash(sha256,Data),
                #{identity:=Key,mode:=Mode,jobs:=Jobs,keys:=Keys,epoch:=_}=Q=binary_to_term(Data,[safe]),
                true=is_list(Jobs) andalso is_map(Keys) andalso lists:member(Mode,[<<"observer">>|modes()]),
                Q
            catch _:_ -> throw({work_error,<<"Prompt queue unreadable. No actions taken.">>}) end
    end.

update(C=#{file:=F,dir:=D},Fun) ->
    ok=erm_work_os:mkdir(D),
    erm_work_os:lock(filename:join(D,<<"queue.lock">>),fun() ->
        Old=load(C),
        New=Fun(Old),
        case New =:= Old of
            true -> ok;
            false ->
                Data=term_to_binary(New),
                require(byte_size(Data)+37 =< ?MAX,"Prompt storage limit reached. Preserve the queue."),
                ok=erm_work_os:atomic_write(F,[<<"ERMP",1>>,crypto:hash(sha256,Data),Data])
        end,
        New
    end).

find(#{jobs:=Jobs},Id) ->
    case [J || J=#{id:=I} <- Jobs,I=:=Id] of
        [J] -> J;
        _ -> throw({work_error,<<"Unknown prompt ID">>})
    end.

edit(Q=#{jobs:=Jobs},Id,Fun) ->
    J=find(Q,Id), New=Fun(J),
    Q#{jobs:=[case X=:=J of true -> New; false -> X end || X <- Jobs]}.

head(#{repo:=R}) ->
    Head=erm_work_git:oid(R,<<"refs/heads/main">>),
    require(Head=/= <<>>,"Missing local main"), Head.

%% Read a checksum-verified, immutable ledger generation. No migration, lock,
%% trust refresh, item reservation, worker start or credential access.
view(C=#{home:=Home}) ->
    Rows=case file:read_link_info(erm_work_store:path(C)) of
        {error,enoent} -> [];
        _ -> maps:get(items,erm_work_store:merge_history(Home))
    end,
    C#{main=>head(C),items=>maps:from_list([{maps:get(<<"id">>,I),I} || I <- Rows])}.

modes() -> [<<"assisted">>,<<"automatic">>,<<"autonomous">>].
pins(#{identity:=Key},Q,Head) ->
    maps:from_list([{M,digest(term_to_binary({pilot_v1,Key,M,Head,Q},[deterministic]))} || M <- modes()]).

status(R) ->
    C=context(R), Q=load(C), V=view(C), Main=maps:get(main,V),
    Mode=maps:get(mode,Q),
    Jobs=[row(J,plan(J,Q,V),Mode) || J <- maps:get(jobs,Q)],
    Owned=maps:from_keys([I || #{item:=I} <- maps:get(jobs,Q),is_binary(I)],true),
    Others=[#{<<"item">>=>Id,<<"state">>=>maps:get(<<"state">>,I),
              <<"proposal">>=>atom_to_binary(element(1,proposed(I,Main)))}
            || {Id,I} <- maps:to_list(maps:get(items,V)), not is_map_key(Id,Owned)],
    #{<<"mode">>=>Mode,<<"main">>=>Main,<<"confirm">>=>pins(C,Q,Main),
      <<"jobs">>=>Jobs,<<"observed_only">>=>Others,<<"limit">>=>256}.

row(#{id:=Id,item:=I,prompt:=P,scope:=S,depends:=D,attempts:=A},{Action,Reason},Mode) ->
    #{<<"id">>=>Id,<<"item">>=>I,<<"title">>=>erm_work_info:display(P,90),<<"scope">>=>S,
      <<"after">>=>D,<<"action">>=>atom_to_binary(Action),<<"reason">>=>Reason,
      <<"mode_allows">>=>allowed(Mode,Action),<<"attempts">>=>length(A)}.

allowed(<<"assisted">>,create) -> true;
allowed(<<"automatic">>,A) -> lists:member(A,[create,dispatch,repair,conflict]);
allowed(<<"autonomous">>,A) -> allowed(<<"automatic">>,A) orelse lists:member(A,[accept,queue,merge]);
allowed(_,_) -> false.

managed(#{<<"pilot_id">>:=Id,<<"request_id">>:= <<"pilot-",Id:32/binary>>}) -> true;
managed(_) -> false.

plan(#{done:=true},_,_) -> {done,<<"Local merge recorded">>};
plan(#{detached:=true},_,_) -> {detached,<<"The operator took this job out of automation">>};
plan(#{paused:=true},_,_) -> {hold,<<"Paused by operator">>};
plan(#{blocked:=B,item:=Id,id:=Key},_,#{items:=Rows}=V) when is_binary(B) ->
    %% An operator can finish a held job by hand. Only a recorded integration
    %% belonging to this job, reachable on main, can release its dependants.
    case maps:get(Id,Rows,undefined) of
        #{<<"pilot_id">>:=Key}=Item ->
            case merged(Item,V) of true -> {done,<<"Manual merge confirmed">>}; false -> {hold,B} end;
        _ -> {hold,B}
    end;
plan(#{lease:=L},_,_) when is_map(L) -> {wait,<<"Action reserved. Interrupted delivery requires review.">>};
plan(J=#{depends:=D},Q,V) ->
    case D=:=null orelse prerequisite(find(Q,D),V) of
        true -> decide(J,V);
        false -> {wait,<<"Waiting for prerequisite merge">>}
    end.

prerequisite(#{done:=true,item:=Id,id:=K},V=#{items:=Rows}) ->
    case maps:get(Id,Rows,undefined) of
        #{<<"pilot_id">>:=K}=Item -> merged(Item,V);
        _ -> false
    end;
prerequisite(_,_) -> false.

merged(#{<<"integration">>:=Commit}=I,#{main:=Main,repo:=R}) when is_binary(Commit) ->
    element(1,proposed(I,Main))=:=done andalso
        element(1,erm_work_git:run(R,["merge-base","--is-ancestor",Commit,Main]))=:=0;
merged(_,_) -> false.

decide(#{item:=null},_) -> {create,<<"Create a scoped session on committed main">>};
decide(J=#{id:=K,item:=Id,token:=T,scope:=Scope,candidate:=Candidate,prompt:=P},#{main:=Main,items:=Rows}=V) ->
    case maps:get(Id,Rows,undefined) of
        #{<<"pilot_id">>:=K,<<"integration">>:=Commit}=I when is_binary(Commit) ->
            case merged(I,V) of true -> {done,<<"Local merge confirmed">>}; false -> {hold,<<"Check recorded integration">>} end;
        #{<<"pilot_id">>:=K,<<"request_id">>:= <<"pilot-",K/binary>>,<<"token">>:=T,<<"scope">>:=Scope,
          <<"intent">>:=P,<<"candidate">>:=Candidate,<<"security">>:=null}=I when is_binary(T) ->
            case maps:get(<<"suspended">>,I,false)=:=false andalso
                 (Candidate=:=null orelse maps:get(<<"codex_token">>,I,null)=:=T)
                 andalso maps:get(<<"codex_handoff">>,I,null)=:=null of
                true ->
                    case proposed(I,Main) of
                        {done,_}=Plan ->
                            case merged(I,V) of true -> Plan; false -> {hold,<<"Integration missing from main">>} end;
                        Plan -> limit(J,I,Main,Plan)
                    end;
                false -> {hold,<<"Suspended or manually handed off">>}
            end;
        _ -> {hold,<<"Item, export or candidate changed outside this job. Review its history.">>}
    end.

proposed(#{<<"state">>:=St},_) when St=:= <<"completed">>; St=:= <<"pending_learning">>;
        St=:= <<"pending_deployment">>; St=:= <<"retired">> -> {done,<<"Local merge recorded">>};
proposed(#{<<"state">>:= <<"exported">>},_) -> {dispatch,<<"Send scoped snapshot to native Codex">>};
proposed(#{<<"state">>:=St},_) when St=:= <<"verification_queued">>;St=:= <<"auto_verifying">> ->
    {verify,<<"Native verifier owns this check">>};
proposed(#{<<"auto_error">>:= <<"Verification aborted">>},_) -> {hold,<<"Verification aborted">>};
proposed(#{<<"state">>:= <<"review">>,<<"merge_check">>:=#{<<"main">>:=M,<<"status">>:= <<"blocked">>},
           <<"resolution">>:=null},M) -> {conflict,<<"Request scoped conflict edits and test the result">>};
proposed(#{<<"state">>:= <<"review">>,<<"resolution">>:=#{<<"pilot">>:=true,<<"automatic">>:=true,
          <<"verified">>:=false,<<"main">>:=M},<<"auto_error">>:= <<"Verification failed">>},M) ->
    {conflict,<<"Correct the failed proposal">>};
proposed(#{<<"resolution">>:=R},_) when is_map(R),not is_map_key(<<"automatic">>,R) orelse map_get(<<"automatic">>,R)=/=true ->
    {hold,<<"Review the saved human resolution">>};
proposed(#{<<"state">>:= <<"review">>,<<"auto_error">>:=Why,<<"preview_main">>:=M,<<"resolution">>:=null},M) ->
    case erm_work_pilot_codex:repairable(Why) of
        true -> {repair,<<"Send a filtered diagnostic to the original thread">>};
        false -> {hold,<<"Inspect the latest verification result">>}
    end;
proposed(#{<<"state">>:=S,<<"preview_main">>:=M,<<"profile">>:= <<"eunit">>,<<"auto_error">>:=null},M)
  when S=:= <<"verified">>; S=:= <<"accepted">>; S=:= <<"queued">> ->
    case S of
        <<"verified">> -> {accept,<<"Check paths, provenance and EUnit receipt before acceptance">>};
        <<"accepted">> -> {queue,<<"Queue eligible accepted branch">>};
        <<"queued">> -> {merge,<<"Retest exact combined tree and advance local main">>}
    end;
proposed(#{<<"preview_main">>:=Old,<<"state">>:=State},Main)
  when is_binary(Old),Old=/=Main,State=/= <<"accepted">> -> {wait,<<"Waiting for current-main evidence">>};
proposed(_,_) -> {hold,<<"Inspect item history or finish manually">>}.

limit(#{attempts:=A},I,Main,{Action,_}=Plan) when Action=:=repair; Action=:=conflict; Action=:=dispatch ->
    Max=case Action of dispatch->1; repair->3; conflict->2 end,
    Seen=[H || #{action:=Act,input:=H} <- A,Act=:=atom_to_binary(Action)],
    case length(Seen)>=Max orelse lists:member(input(Action,I,Main),Seen) of
        true -> {hold,<<"Attempt budget exhausted or identical input. Inspect history.">>};
        false -> Plan
    end;
limit(_,_,_,Plan) -> Plan.

input(Action,I,Main) ->
    digest(term_to_binary({Action,Main,maps:with([<<"candidate">>,<<"patch">>,<<"token">>,
        <<"preview">>,<<"resolution">>],I)},[deterministic])).
