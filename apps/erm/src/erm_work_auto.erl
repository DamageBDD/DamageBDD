%% Per-repository automatic intake. The branch and main remain under explicit
%% work accept / queue / merge control. No verifier command comes from a reply.
-module(erm_work_auto).
-export([with_verifier/2, abort/2, retry_eligible/1, retry_baseline/1]).
-export([scan/1, observe/2, recover/2, queue/1, announce/2, service_tick/3, one/3, one_id/4]).
-import(erm_work_os,[require/2]).

-if(defined(TEST) orelse defined(ERM_WORKBENCH_UI_ISOLATED)).
-export([once/2,one/4,one_id/5,verify_candidate/4,recheck/3]).
-endif.

with(Repo, Fun) ->
    _ = erm_work_trust:observe(Repo),
    erm_work_store:with(Repo,true,Fun).

scan(Repo) ->
    Summarize = with(Repo,fun(S) -> erm_work_inbox:summarizer(S,survey) end),
    Dir = erm_work_watch:directory(),
    Reports = lists:append(erm_work_watch:once(Dir,Summarize,
        fun(Batch,Survey) -> ingest(Repo,Batch,Survey) end)),
    with(Repo,fun(S) ->
        #{<<"downloads">>=>Dir,<<"replies">>=>Reports,<<"verification">>=>queue(S)}
    end).

ingest(Repo,Batch,Survey) ->
    with(Repo,fun(S) -> element(2,erm_work_inbox:downloads(S,Batch,Survey)) end).

%% First rule out ordinary downloads and replays. When a new reply settles,
%% check competing identities across the directory outside the repository lock.
poll_replies(_,_,[]) -> [];
poll_replies(Repo,Dir,Batch) ->
    {New,Survey} = with(Repo,fun(S) ->
        {erm_work_inbox:summarizer(S,new),erm_work_inbox:summarizer(S,survey)}
    end),
    case map_size(erm_work_inbox:summarize(Batch,New,#{})) of
        0 -> [];
        _ -> ingest(Repo,Batch,erm_work_watch:survey(Dir,Survey))
    end.

queue(#{items:=Items}) ->
    Ordered = lists:sort([{maps:get(<<"verification_order">>,I,0),I} ||
        I=#{<<"state">>:=State} <- Items,
        State =:= <<"verification_queued">> orelse State =:= <<"auto_verifying">>]),
    [queue_entry(I) || {_,I} <- Ordered].

%% Reconcile only unaccepted candidates with evidence pinned to an older
%% main. The ledger transaction is the deduplication gate; merge preparation
%% and tests happen later under the existing per-item verifier lease.
retry_eligible(S) -> retry_eligible(S,manual).

retry_eligible(S=#{items:=Items,main:=Main},Mode) ->
    {Next,Queued,Skipped} = lists:foldl(fun(I,{Acc,Q,K}) ->
        erm_work_os:checkpoint(),
        case stale_evidence(I,Main) andalso
             (Mode =/= service orelse not erm_work_recheck:blocked(I)) of
            false -> {Acc,Q,K};
            true ->
                Id=maps:get(<<"id">>,I),
                Check = try ensure_retryable(Acc,I), ok
                        catch throw:{work_error,Why} -> {blocked,Why} end,
                case Check of
                  ok ->
                    Fields=#{<<"state">>=><<"verification_queued">>,<<"profile">>=>null,<<"resolution">>=>null,
                        <<"auto_job">>=>null,<<"auto_error">>=>null,<<"auto_log">>=>null,
                        <<"auto_profile">>=>null,<<"preview">>=>null,<<"preview_main">>=>null,
                        <<"preview_log">>=>null,<<"eunit_scope">>=>null,<<"report_profile">>=>null,
                        <<"verification_strategy">>=>null,<<"verification_mode">>=>null,
                        <<"retry_from_main">>=>retry_baseline(I),
                        <<"retry_main">>=>Main,<<"verification_order">>=>length(maps:get(events,Acc))+1},
                    {New,_}=erm_work_store:change(Acc,I,<<"main_retry_queued">>,Fields),
                    {New,[Id|Q],K};
                  {blocked,Reason} ->
                    {Acc,Q,[#{<<"id">>=>Id,<<"reason">>=>erm_work_info:display(Reason,1200)}|K]}
                end
        end
    end,{S,[],[]},lists:reverse(Items)),
    {Next,#{<<"main">>=>Main,<<"requeued">>=>lists:reverse(Queued),
            <<"skipped">>=>lists:reverse(Skipped)}}.

%% Candidate-first can fail before the preview is even constructed. In
%% that case preview_main is the intended target, not the tested baseline.
retry_baseline(#{<<"base">>:=Base,<<"preview_main">>:=Pinned,
                 <<"verification_strategy">>:=<<"candidate_first">>,
                 <<"auto_error">>:=Reason,<<"preview">>:=null})
  when is_binary(Base), is_binary(Pinned) ->
    case Reason of
        <<"Candidate verification failed">> -> Base;
        <<"Candidate verification failed. ",_/binary>> -> Base;
        _ -> Pinned
    end;
retry_baseline(I) -> maps:get(<<"preview_main">>,I,null).

stale_evidence(#{<<"state">>:=State,<<"candidate">>:=Candidate}=I,Main) when is_binary(Candidate) ->
    Old=retry_baseline(I),
    is_binary(Old) andalso Old =/= Main
        andalso lists:member(State,[<<"review">>,<<"checked">>,<<"verified">>])
        andalso maps:get(<<"integration">>,I,null) =:= null
        andalso maps:get(<<"auto_error">>,I,null) =/= <<"Verification aborted">>;
stale_evidence(_,_) -> false.

ensure_retryable(#{repo:=Repo,main:=Main},
        #{<<"candidate">>:=Candidate,<<"base">>:=Base,<<"branch">>:=Branch,<<"path">>:=Path}=I) ->
    Old=retry_baseline(I),
    Pinned=maps:get(<<"preview_main">>,I),
    require(case maps:get(<<"resolution">>,I,null) of
                null -> true;
                #{<<"automatic">>:=true} -> true;
                _ -> false
            end, "Saved manual resolution. Review the pinned result first."),
    require(not is_map(maps:get(<<"codex_handoff">>,I,null)),
            "An explicit Codex follow-up is bound. Retry individually if ready."),
    require(Old =/= <<>> andalso erm_work_git:oid(Repo,Old) =:= Old andalso
            forward(Repo,Old,Main) andalso forward(Repo,Pinned,Main),
            "Main was rewritten or the old baseline is missing. Review manually."),
    require(Candidate =/= <<>> andalso erm_work_git:oid(Repo,Candidate) =:= Candidate,"Missing candidate"),
    require(not forward(Repo,Candidate,Main),"Candidate is already in main. Review history."),
    erm_work_git:clean(Repo,Path,Branch,Base).

forward(Repo,Old,New) ->
    element(1,erm_work_git:run(Repo,["merge-base","--is-ancestor",Old,New])) =:= 0.

queue_entry(I) ->
    Keys = [<<"id">>,<<"title">>,<<"state">>,<<"candidate">>,<<"patch">>,
            <<"verification_order">>,<<"auto_profile">>,<<"verification_strategy">>,<<"verification_mode">>,<<"retry_main">>],
    case maps:get(<<"state">>,I) of
        <<"auto_verifying">> -> maps:with([<<"auto_job">>,<<"auto_log">>|Keys],I);
        _ -> maps:with(Keys,I)
    end.

-if(defined(TEST) orelse defined(ERM_WORKBENCH_UI_ISOLATED)).
%% Synchronous fixture driver. Production dispatch always needs a lease.
once(Repo,Profile) ->
    Summary = scan(Repo),
    Results = drain(Repo,Profile,length(maps:get(<<"verification">>,Summary)),[]),
    Report = with(Repo,fun queue/1),
    Summary#{<<"results">>=>Results,<<"verification">>:=Report}.

drain(_,_,0,Results) -> lists:reverse(Results);
drain(Repo,Profile,Remaining,Results) ->
    case one(Repo,Profile,fixture) of
        idle -> lists:reverse(Results);
        discarded -> drain(Repo,Profile,Remaining-1,Results);
        Report -> drain(Repo,Profile,Remaining-1,[Report|Results])
    end.

may_claim(Home,fixture) -> not erm_work_worker:owns_queue(Home);
may_claim(Home,Owner) -> erm_work_worker:can_claim(Home,Owner).
-else.
may_claim(Home,Owner) -> erm_work_worker:can_claim(Home,Owner).
-endif.

%% The desktop also refreshes on unrelated ledger edits. Only print an
%% intake event, a completion, or a visible queue transition in the CLI.
announce(#{<<"replies">>:=[],<<"results">>:=[],<<"verification">>:=Q},Prev) ->
    Q =/= maps:get(queue,Prev,[]);
announce(_,_) -> true.

%% The desktop only refreshes its view of the ledger. There is no
%% alternative verifier or download intake when the node is stopped.
observe(Repo,Prev) ->
    {Report,Next} = poll(Repo,Prev,undefined,observe),
    Home = erm_work_worker:home(Repo),
    Status = erm_work_worker:status(Home),
    Pool = erm_work_pool:status(Home,Status),
    View = Report#{<<"pool">>=>Pool},
    case Status of
        #{<<"state">>:= <<"running">>} -> {View#{<<"worker">> => <<"running">>},Next};
        #{<<"state">>:= <<"stopping">>} -> {View#{<<"worker">> => <<"stopping">>, <<"message">>:= <<"Worker stopping">>},Next};
        _ -> {View#{<<"worker">> => <<"stopped">>, <<"message">>:= <<"Verification inactive">>},Next}
    end.

service_tick(#{repo:=Repo,supervisor:=Sup,profile:=Profile,owner:=Owner},Prev,Drain) ->
    Mode = case Drain of true -> drain; false -> service end,
    poll(Repo,Prev,{Sup,Profile,Owner},Mode).

poll(Repo,Prev,Profile,Mode) ->
    _ = erm_work_trust:observe(Repo),
    Dir = erm_work_watch:directory(),
    Last = case Prev of #{repo:=Repo,directory:=Dir} -> Prev; _ -> #{} end,
    {Stable,Seen} = case Mode of
        M when M =:= drain; M =:= observe -> {[],#{}};
        _ -> erm_work_watch:scan(Dir,maps:get(samples,Last,#{}))
    end,
    case Mode =/= drain andalso Stable =:= [] andalso idle(Last) of
        true ->
            {Text,_} = watch_message([],[],Last),
            {#{<<"changed">>=>false,<<"message">>=>Text,<<"downloads">>=>Dir,
               <<"replies">>=>[],<<"verification">>=>[],<<"results">>=>[],
               <<"pool">>=>maps:get(pool,Last,#{})},Last#{samples:=Seen}};
        false -> dispatch(Repo,Profile,Dir,Last,Stable,Seen,Mode)
    end.

%% Empty polls can avoid spawning Git and decoding the whole ledger. The
%% store replaces its file atomically. A new inode, an active job or a
%% stable download bypasses the cache. Refresh main at least every 2 s.
idle(#{idle:={Until,Path,Stamp}}) ->
    erlang:monotonic_time(millisecond) < Until andalso
        file:read_link_info(Path,[{time,posix}]) =:= Stamp;
idle(_) -> false.

idle_stamp([],false,S) ->
    Path = erm_work_store:path(S),
    case file:read_link_info(Path,[{time,posix}]) of
        {ok,_}=Stamp -> {erlang:monotonic_time(millisecond)+2000,Path,Stamp};
        _ -> undefined
    end;
idle_stamp(_,_,_) -> undefined.

%% Scan one item between worker polls. The worker never holds the ledger
%% while constructing a conflict plan, and observers never schedule work.
recheck(Repo,{_,<<"eunit">>,Owner},service) ->
    Pending = with(Repo, fun(#{home:=Home}=S) ->
        case may_claim(Home,Owner) of
            true -> {maps:with([repo,home,main],S),erm_work_recheck:pending(S)};
            false -> none
        end
    end),
    case Pending of
        {Context,[_|Rest]=Items} ->
            {Item,Key,Result}=erm_work_recheck:probe(Context,Items),
            %% A confirmed merge batch owns this gate between commits.
            %% It must never lose an approval to the background checker.
            _ = erm_work_os:try_lock(lock(Context),fun() ->
                with(Repo,fun(#{home:=Home}=S) ->
                    case may_claim(Home,Owner) of
                        true -> erm_work_recheck:publish(S,Item,Key,Result);
                        false -> ok
                    end
                end)
            end),
            Rest =/= [];
        _ -> false
    end;
recheck(_,_,_) -> false.

dispatch(Repo,Service,Dir,Last,Stable,Seen,Mode) ->
    Replies = poll_replies(Repo,Dir,Stable),
    Prior = case Service of
        undefined -> [];
        {Supervisor,_,_} -> erm_work_service:active_jobs(Supervisor)
    end,
    More = recheck(Repo,Service,Mode),
    Running = Prior =/= [] orelse More,
    {Q,Head,Mark,Results,Idle,Failed} = with(Repo,fun(S) ->
        %% Also reconcile on service startup and after a job completes
        %% on an older baseline. Observer and drain modes never requeue.
        ChangedBaseline = maps:get(head,Last,undefined) =/= maps:get(main,S)
            orelse maps:get(mark,Last,undefined) =/= length(maps:get(events,S)),
        Current = case Mode =:= service andalso ChangedBaseline of
            true -> element(1,retry_eligible(S,service));
            false -> S
        end,
        Events = maps:get(events,Current),
        Count = length(Events),
        Queue = queue(Current),
        {Queue,maps:get(main,Current),Count,completed(Events,maps:get(mark,Last,Count),Count),
         idle_stamp(Queue,Running,Current),failed_since(Mode,Current,maps:get(mark,Last,Count),Count)}
    end),
    {Workers,Pool} = case {Mode,Service} of
        {service,{Sup,Profile,Owner}} ->
            erm_work_control:admit(Sup,Repo,Profile,Owner,Q);
        {drain,_} -> {Prior,(maps:get(pool,Last,#{}))#{<<"active">>=>length(Prior),
                     <<"active_ids">>=>[Id || {Id,_,_}<-Prior],
                     <<"allocated_schedulers">>=>lists:sum([S || {_,_,S}<-Prior]),<<"admission">>=><<"draining">>}};
        _ -> {[],#{}}
    end,
    Worker = case Workers of [{_,Pid,_}|_] -> Pid; [] -> undefined end,
    %% Retrying a busy verifier lease does not start another verification.
    %% A real restart has its own auto_job even if the candidate is unchanged.
    Changed = Replies =/= [] orelse maps:get(mark,Last,Mark) =/= Mark
              orelse maps:get(head,Last,Head) =/= Head orelse maps:get(queue,Last,[]) =/= Q,
    {Text,Notice} = watch_message(Q,Results,case Changed of true -> #{}; false -> Last end),
    %% Only the local desktop observer receives these enriched rows.
    Extra = case Failed of [] -> #{}; _ -> #{feedback => Failed} end,
    {Extra#{<<"changed">>=>Changed,<<"message">>=>Text,<<"downloads">>=>Dir,
       <<"replies">>=>Replies,<<"verification">>=>Q,<<"results">>=>Results,<<"pool">>=>Pool},
     #{repo=>Repo,directory=>Dir,samples=>Seen,worker=>Worker,mark=>Mark,head=>Head,queue=>Q,
       notice=>Notice,idle=>Idle,pool=>Pool}}.

%% Read the append-only ledger, not the current search or selected row.
%% The first observation sets a baseline. A later action on the same item
%% invalidates a failure even if a retry reused the candidate hash.
failed_since(observe,#{events:=Events,items:=Items}=Store,Prev,Count)
  when is_integer(Prev), Prev >= 0, Prev < Count ->
    Changes = [{Id,maps:get(<<"updated">>,json:decode(D),null)} ||
        #{<<"action">>:=A,<<"item">>:=Id,<<"detail">>:=D} <- lists:nthtail(Prev,Events),
        A =:= <<"auto_failed">> orelse A =:= <<"verify_failed">>],
    Failed = [I || #{<<"id">>:=Id,<<"updated">>:=U,<<"state">>:= <<"review">>,
                     <<"token">>:=T,<<"codex_token">>:=T}=I <- Items,
                     is_binary(T), lists:member({Id,U},Changes)],
    erm_work_info:enrich_all(Store,lists:reverse(Failed));
failed_since(_,_,_,_) -> [].

%% A worker can both start and finish between two polls. Read exactly the
%% appended events, so a retry cannot change the outcome of a previous job.
completed(Events,Prev,Count) when is_integer(Prev), Prev >= 0, Prev < Count ->
    [result(Id,json:decode(Detail)) ||
        #{<<"action">>:=A,<<"item">>:=Id,<<"detail">>:=Detail} <- lists:nthtail(Prev,Events),
        A=:= <<"auto_passed">> orelse A=:= <<"auto_failed">> orelse
        A=:= <<"auto_stale">> orelse A=:= <<"auto_aborted">>];
completed(_,_,_) -> [].

result(Id,Fields) ->
    (maps:with([<<"state">>,<<"profile">>,<<"auto_profile">>,<<"eunit_scope">>,<<"candidate">>,<<"patch">>,
                <<"preview_main">>,<<"preview">>,<<"preview_log">>,<<"auto_error">>,<<"verification_strategy">>,<<"verification_mode">>],Fields))#{
        <<"id">>=>Id,<<"log">>=>maps:get(<<"auto_log">>,Fields,null)}.

%% Keep the outcome legible in the GTK label through idle polls. The CLI
%% still emits the result only once and the next queued job takes priority.
watch_message([],[],Last) ->
    Now = erlang:monotonic_time(millisecond),
    case maps:get(notice,Last,undefined) of
        {Until,Text}=Notice when Until > Now -> {Text,Notice};
        _ -> {<<"Watching Downloads">>,undefined}
    end;
watch_message(Q,[],_) ->
    {<<"Verification queue: ",(integer_to_binary(length(Q)))/binary>>,undefined};
watch_message(_,Results,_) ->
    Focus = case [R || R=#{<<"state">>:= <<"review">>} <- Results] of
        [] -> lists:last(Results);
        [Failure|_] -> Failure
    end,
    #{<<"id">>:=Id,<<"state">>:=State} = Focus,
    Outcome = case State of
        <<"queued">> when is_binary(map_get(<<"auto_error">>,Focus)) -> <<"Merge held. Check history">>;
        <<"queued">> -> <<"Verified. Ready to merge">>;
        <<"verified">> -> <<"Verification passed">>;
        <<"checked">> -> <<"Structural check passed">>;
        <<"review">> when map_get(<<"auto_error">>,Focus) =:= <<"Verification aborted">> ->
            <<"Verification aborted">>;
        <<"review">> -> <<"Verification failed. Review required">>;
        <<"verification_queued">> -> <<"Main changed. Requeued">>
    end,
    Short = binary:part(Id,0,min(8,byte_size(Id))),
    Text = <<Outcome/binary," (",Short/binary,")">>,
    {Text,{erlang:monotonic_time(millisecond)+10000,Text}}.

lock(#{home:=H}) -> filename:join(H,<<"verify-queue.lock">>).

%% Old programs and manual merge/verify share this gate. Updated automatic
%% jobs hold it only while claiming, and hold a distinct item lease until
%% their result is committed. Manual operations fail busy rather than
%% overlapping any job, including an aborted job still cleaning up.
item_lock(Home,Id) ->
    require(is_binary(Id) andalso re:run(Id,<<"^[a-f0-9]{32}\\z">>,[{capture,none}]) =:= match,
            "Invalid work item identity"),
    filename:join(Home,<<"verify-item-",Id/binary,".lock">>).

with_verifier(WithStore,Fun) ->
    Home = WithStore(fun(#{home:=H}) -> H end),
    erm_work_os:lock(lock(#{home=>Home}),fun() ->
        {ok,Names}=file:list_dir(Home),
        lists:foreach(fun(Name) ->
            B=unicode:characters_to_binary(Name),
            case re:run(B,<<"^verify-item-[a-f0-9]{32}[.]lock\\z">>,[{capture,none}]) of
                match -> require(erm_work_os:try_lock(filename:join(Home,B),fun()->ok end)=:={ok,ok},
                                 "Automatic verification active. Wait or stop the pool before manual verification or merge.");
                _ -> ok
            end
        end,Names),
        Fun()
    end).

one(Repo,Profile,Owner) ->
    one(Repo,Profile,Owner,fun run/3).

one(Repo,Profile,Owner,Run) ->
    Q=with(Repo,fun queue/1),
    case Q of
        [] -> idle;
        [#{<<"id">>:=Id}|_] -> one_id(Repo,Profile,Owner,Id,Run)
    end.

one_id(Repo,Profile,Owner,Id) ->
    one_id(Repo,Profile,Owner,Id,fun run/3).

one_id(Repo,Profile,Owner,Id,Run) ->
    Home=with(Repo,fun(#{home:=H})->H end),
    case erm_work_os:try_lock(item_lock(Home,Id),fun() ->
        Claim=erm_work_os:lock(lock(#{home=>Home}),fun() ->
            with(Repo,fun(S) ->
                case may_claim(Home,Owner) of
                    true -> claim(S,Profile,Id);
                    false -> idle
                end
            end)
        end),
        case Claim of
            idle -> idle;
            {Job,Main,Marker} ->
                try
                    Outcome = try erm_work_os:with_cancel(fun() -> revoked(Marker) end,fun() ->
                        erm_work_os:checkpoint(), Run(Repo,Job,Main)
                    end) catch
                        throw:{work_cancelled,_} -> aborted;
                        throw:{work_error,Why} -> {failed,erm_work_info:display(Why,1200)};
                        _:_ -> {failed,<<"Verification unavailable. Inspect the log and retry.">>}
                    end,
                    with(Repo,fun(S) -> finish(S,Job,Main,Outcome) end)
                after
                    erase({?MODULE,Marker}), file:delete(Marker)
                end
        end
    end) of
        {ok,Result} -> Result;
        busy -> idle
    end.

%% Each attempt owns a distinct liveness marker under the private ledger
%% directory. A second VM can stop a job without knowing any operating system
%% process IDs. Limit metadata checks while copying large source trees.
marker(Home,Key) ->
    require(is_binary(Key) andalso re:run(Key,<<"^[a-f0-9]{32}\\z">>,[{capture,none}]) =:= match,
            "Invalid verification identity"),
    filename:join(Home,<<Key/binary,".verifying">>).

revoked(Marker) ->
    Now = erlang:monotonic_time(millisecond),
    case get({?MODULE,Marker}) of
        Next when is_integer(Next), Next > Now -> false;
        _ ->
            case file:read_link_info(Marker) of
                {ok,_} -> put({?MODULE,Marker},Now+50), false;
                _ -> true
            end
    end.

%% The caller holds the short ledger lock. Persist the revocation first.
%% An old verifier finishing concurrently can no longer publish its result,
%% even after an immediate retry of the same candidate.
abort(#{home:=Home}=S,#{<<"id">>:=Id}=Selected) ->
    I = erm_work_store:resolve(S,Id),
    State = maps:get(<<"state">>,I),
    require((State =:= <<"verification_queued">> orelse State =:= <<"auto_verifying">>)
            andalso same_attempt(I,Selected),"Verification changed. Refresh before aborting."),
    %% A claim reserves the path before the verifier actually opens it.
    Path = maps:get(<<"auto_log">>,I,null),
    Log = case is_binary(Path) andalso filelib:is_regular(Path) of true -> Path; false -> null end,
    Fields = #{<<"state">>=>erm_work_recheck:origin(I),<<"recheck_from">>=>null,
        <<"auto_error">>=><<"Verification aborted">>,
        <<"auto_job">>=>null,<<"profile">>=>null,<<"candidate">>=>maps:get(<<"candidate">>,I),
        <<"patch">>=>maps:get(<<"patch">>,I),<<"preview">>=>null,<<"preview_main">>=>null,
        <<"preview_log">>=>null,<<"retry_main">>=>null,<<"auto_log">>=>Log},
    {_,New} = erm_work_store:change(S,I,<<"auto_aborted">>,Fields),
    release(Home,I),
    New.

same_attempt(A,B) ->
    Keys = [<<"id">>,<<"state">>,<<"candidate">>,<<"auto_job">>,<<"token">>,<<"patch">>,<<"verification_order">>],
    maps:with(Keys,A) =:= maps:with(Keys,B).

release(Home,#{<<"state">>:= <<"auto_verifying">>,<<"auto_job">>:=Key}) when is_binary(Key) ->
    file:delete(marker(Home,Key));
release(_,_) -> ok.

recover(#{home:=Home}=S,#{<<"id">>:=Id}=I) ->
    %% Already under ledger lock: never wait on either admission gate or
    %% item lease. A crashed process's lease can be reclaimed atomically.
    case erm_work_os:try_lock(lock(S),fun() ->
        erm_work_os:try_lock(item_lock(Home,Id),fun() -> element(2,requeue(S,I)) end)
    end) of
        {ok,{ok,New}} -> New;
        _ -> require(false,"Verification still active. Abort it or wait before recovery.")
    end.

requeue(#{home:=Home}=S,I) ->
    release(Home,I),
    erm_work_store:change(S,I,<<"verification_interrupted">>,
        #{<<"state">>=><<"verification_queued">>,<<"auto_job">>=>null,<<"profile">>=>null}).

claim(S=#{home:=Home,main:=Main},Default,Id) ->
    case lists:keyfind(Id,1,[{maps:get(<<"id">>,E),E} || E<-queue(S)]) of
        false -> idle;
        {Id,#{<<"state">>:=State}} ->
            I=erm_work_store:resolve(S,Id),
            %% Preserve the EUnit requirement across worker restarts.
            Profile = case maps:get(<<"recheck_from">>,I,null) of
                null -> Default;
                _ -> <<"eunit">>
            end,
            case State of
                <<"auto_verifying">> ->
                    %% Only this item's lease is held. Other live attempts
                    %% must not be requeued or have their markers removed.
                    {S1,_}=requeue(S,I),
                    claim(S1,Profile,Id);
                _ ->
                    Key=erm_work_os:key(),
                    Log=filename:join(Home,<<Key/binary,".log">>),
                    Marker=marker(Home,Key),
                    Policy=erm_work_pool:settings(Home),
                    Strategy=case maps:get(<<"retry_main">>,I,null) of
                        Target when is_binary(Target) -> <<"merge_first">>;
                        _ -> maps:get(verification_strategy,Policy)
                    end,
                    TestScope=case Profile of <<"eunit">> -> maps:get(<<"scope">>,I); _ -> null end,
                    {_,Job}=erm_work_store:change(S,I,<<"auto_start">>,
                        #{<<"state">>=><<"auto_verifying">>,<<"auto_job">>=>Key,
                          <<"eunit_scope">>=>TestScope,
                          <<"auto_log">>=>Log,<<"auto_profile">>=>Profile,<<"profile">>=>null,
                          <<"preview">>=>null,<<"preview_main">>=>Main,<<"preview_log">>=>null,
                          <<"verification_strategy">>=>Strategy,
                          <<"verification_mode">>=>maps:get(verification_mode,Policy)}),
                    ok=erm_work_os:atomic_write(Marker,<<>>),
                    {Job,Main,Marker}
            end
    end.

run(Repo,#{<<"eunit_scope">>:=Scope}=Job,Main) ->
    Mode=maps:get(<<"verification_mode">>,Job),
    Run=fun(R,C,P,L) -> erm_work_verify:run_candidate_result(R,C,P,L,Scope) end,
    erm_work_pool:with_verification_mode(Mode,fun() ->
        verify_candidate(Repo,Job,Main,Run)
    end).

%% Only this fixed trusted callback executes tests in production. A private
%% preview is never installed on the branch or used to advance main.
verify_candidate(Repo,#{<<"base">>:=Base,<<"candidate">>:=Candidate,<<"auto_log">>:=Log,
           <<"auto_profile">>:=Profile,<<"verification_strategy">>:=Strategy,
           <<"path">>:=Path,<<"branch">>:=Branch}=Job, Main, Run) ->
    erm_work_git:clean(Repo,Path,Branch,erm_work_recheck:expected(Job)),
    case maps:get(<<"retry_main">>,Job,null) of
        Target when is_binary(Target) ->
            require(forward(Repo,Target,Main),"Main was rewritten after retry was queued. Review manually.");
        _ -> ok
    end,
    case {Base =:= Main, Strategy} of
        {false, <<"merge_first">>} ->
            %% This is the only executable target for a drifted merge-first
            %% attempt. Use the primary log so the live observer can follow it.
            verify_preview(Repo,Main,Job,Log,Run);
        {Same, _} ->
            verified(Run(Repo,Candidate,Profile,Log),<<"Candidate verification failed">>),
            case Same of
                true -> {passed,Candidate,null};
                false -> verify_preview(Repo,Main,Job,<<Log/binary,".preview.log">>,Run)
            end
    end.

verify_preview(Repo,Main,#{<<"auto_profile">>:=Profile}=Job,Log,Run) ->
    erm_work_os:checkpoint(),
    try erm_work_resolution:preview(Repo,Main,Job,Profile) of
        {Preview,Receipt} ->
            erm_work_os:checkpoint(),
            erm_work_store:ref(#{repo=>Repo},Job,<<"preview">>,Preview),
            try
                verified(Run(Repo,Preview,Profile,Log),<<"Merged preview failed">>),
                case Receipt of
                    null -> {passed,Preview,Log};
                    _ -> {passed,Preview,Log,Receipt}
                end
            catch throw:{work_error,Why} -> {preview_failed,Why,Preview,Log}
            end
    catch throw:{work_error,MergeWhy} ->
        erm_work_info:ensure_failure_log(Log,iolist_to_binary(MergeWhy)),
        {preview_failed,MergeWhy,null,Log}
    end.

%% Keep the stage for boolean callbacks and append only the verifier's
%% bounded exit summary for commands that failed with a numeric status.
verified(true,_) -> ok;
verified(false,Stage) -> throw({work_error,Stage});
verified({failed,Reason},Stage) when is_binary(Reason) ->
    throw({work_error,<<Stage/binary,". ",Reason/binary>>}).

finish(S,#{<<"id">>:=Id}=Job,Main,Result) ->
    I = erm_work_store:resolve(S,Id),
    case same_attempt(I,Job) of
        false -> discarded;
        true when Result =:= aborted -> result(Id,abort(S,I));
        true -> publish(S,I,Main,Result)
    end.

publish(S,I,Main,{passed,Preview,Log,Receipt}) ->
    publish(S,I,Main,{passed,Preview,Log},Receipt#{<<"verified">>:=true});
publish(S,I,Main,Result) ->
    publish(S,I,Main,Result,null).

publish(S=#{main:=Now,repo:=Repo},I,Main,Result,Resolution) ->
    #{<<"id">>:=Id,<<"candidate">>:=C,<<"auto_profile">>:=Profile,
      <<"auto_log">>:=Log,<<"branch">>:=Branch,<<"path">>:=Path}=I,
    Outcome = case {Result,Now =:= Main} of
        {{passed,_,_},false} ->
            case forward(Repo,Main,Now) of
                true -> stale;
                false -> {failed,<<"Main was rewritten during verification. Review manually.">>}
            end;
        {{passed,_,_},true} ->
            try erm_work_git:clean(Repo,Path,Branch,erm_work_recheck:expected(I)), Result
            catch throw:{work_error,W} -> {failed,W} end;
        _ -> Result
    end,
    {Action,Fields} = case Outcome of
        {passed,Preview,Second} ->
            Final = case Profile of <<"check">> -> <<"checked">>; _ -> <<"verified">> end,
            {<<"auto_passed">>,#{<<"state">>=>Final,<<"profile">>=>Profile,<<"resolution">>=>Resolution,
                <<"preview">>=>Preview,<<"preview_log">>=>Second,<<"auto_error">>=>null}};
        stale ->
            {<<"auto_stale">>,#{<<"state">>=><<"verification_queued">>,<<"profile">>=>null,
               <<"retry_main">>=>Now,<<"retry_from_main">>=>Main,
               <<"auto_error">>=><<"Main advanced. Verification queued again.">>}};
        {failed,Why} -> {<<"auto_failed">>,failure(Why)};
        {preview_failed,Why,Preview,Second} ->
            {<<"auto_failed">>,(failure(Why))#{<<"preview">>=>Preview,<<"preview_log">>=>Second}}
    end,
    %% Persist the identity and log pointers with the final event. Retry and
    %% revision actions can reset these on the work item before the next poll.
    Complete = maps:merge(#{<<"preview">>=>null,<<"preview_log">>=>null,<<"retry_main">>=>null},Fields),
    %% The lease is finished. Restore accepted branches to queued on both
    %% pass and failure. A stale lease keeps its origin for the next claim.
    Returned = case {maps:get(<<"state">>,Complete),erm_work_recheck:origin(I)} of
        {<<"verification_queued">>,_} -> Complete;
        {_,<<"queued">>} -> Complete#{<<"state">>=><<"queued">>,<<"recheck_from">>=>null};
        _ -> Complete#{<<"recheck_from">>=>null}
    end,
    Recorded = case Returned of
        #{<<"auto_error">>:=<<"Cannot merge ",_/binary>>} when Main =:= Now, Profile =:= <<"eunit">> ->
            Returned#{<<"merge_check">>=>#{<<"key">>=>erm_work_recheck:stamp(S,I),
                         <<"main">>=>Main,<<"status">>=><<"blocked">>}};
        _ -> Returned
    end,
    Evidence = Recorded#{<<"auto_job">>=>null,<<"candidate">>=>C,<<"patch">>=>maps:get(<<"patch">>,I),
        <<"auto_log">>=>Log,<<"auto_profile">>=>Profile,<<"preview_main">>=>Main,
        <<"eunit_scope">>=>maps:get(<<"eunit_scope">>,I,null),
        <<"verification_strategy">>=>maps:get(<<"verification_strategy">>,I,null),
        <<"verification_mode">>=>maps:get(<<"verification_mode">>,I,null)},
    %% A merge-first conflict can precede creation of the verifier log.
    %% Persist a diagnostic-only log without replacing any verifier output.
    case maps:get(<<"auto_error">>,Evidence,null) of
        Why0 when is_binary(Why0) ->
            erm_work_info:ensure_failure_log(Log,Why0),
            case maps:get(<<"preview_log">>,Evidence,null) of
                P when is_binary(P) -> erm_work_info:ensure_failure_log(P,Why0);
                _ -> ok
            end;
        _ -> ok
    end,
    {_,New} = erm_work_store:change(S,I,Action,Evidence),
    result(Id,New).

failure(Why) -> #{<<"state">>=><<"review">>,<<"profile">>=>null,
                  <<"auto_error">>=>erm_work_info:display(Why,1200)}.
