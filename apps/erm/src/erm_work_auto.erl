%% Per-repository automatic intake. The branch and main remain under explicit
%% work accept / queue / merge control. No verifier command comes from a reply.
-module(erm_work_auto).
-export([with_verifier/2, abort/2]).
-export([scan/1, observe/2, recover/2, queue/1, announce/2, service_tick/3, one/3]).
-import(erm_work_os,[require/2]).

-if(defined(TEST) orelse defined(ERM_WORKBENCH_UI_ISOLATED)).
-export([once/2,one/4]).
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

queue_entry(I) ->
    Keys = [<<"id">>,<<"title">>,<<"state">>,<<"candidate">>,<<"patch">>,
            <<"verification_order">>,<<"auto_profile">>],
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
    case erm_work_worker:status(erm_work_worker:home(Repo)) of
        #{<<"state">>:= <<"running">>} -> {Report#{<<"worker">> => <<"running">>},Next};
        #{<<"state">>:= <<"stopping">>} ->
            {Report#{<<"worker">> => <<"stopping">>, <<"message">>:= <<"Worker stopping">>},Next};
        _ -> {Report#{<<"worker">> => <<"stopped">>, <<"message">>:= <<"Verification inactive">>},Next}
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
               <<"replies">>=>[],<<"verification">>=>[],<<"results">>=>[]},Last#{samples:=Seen}};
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

dispatch(Repo,Service,Dir,Last,Stable,Seen,Mode) ->
    Replies = poll_replies(Repo,Dir,Stable),
    Prior = case Service of
        undefined -> undefined;
        {Supervisor,_,_} -> erm_work_service:active(Supervisor)
    end,
    Running = is_pid(Prior) andalso is_process_alive(Prior),
    {Q,Head,Mark,Results,Idle} = with(Repo,fun(S) ->
        Events = maps:get(events,S),
        Count = length(Events),
        Queue = queue(S),
        {Queue,maps:get(main,S),Count,completed(Events,maps:get(mark,Last,Count),Count),
         idle_stamp(Queue,Running,S)}
    end),
    Worker = case {Running,Q,Mode} of
        {true,_,_} -> Prior;
        {false,[_|_],service} ->
            {Sup,Profile,Owner} = Service,
            erm_work_service:start_job(Sup,Repo,Profile,Owner);
        _ -> undefined
    end,
    %% Retrying a busy verifier lease does not start another verification.
    %% A real restart has its own auto_job even if the candidate is unchanged.
    Changed = Replies =/= [] orelse maps:get(mark,Last,Mark) =/= Mark
              orelse maps:get(head,Last,Head) =/= Head orelse maps:get(queue,Last,[]) =/= Q,
    {Text,Notice} = watch_message(Q,Results,case Changed of true -> #{}; false -> Last end),
    {#{<<"changed">>=>Changed,<<"message">>=>Text,<<"downloads">>=>Dir,
       <<"replies">>=>Replies,<<"verification">>=>Q,<<"results">>=>Results},
     #{repo=>Repo,directory=>Dir,samples=>Seen,worker=>Worker,mark=>Mark,head=>Head,queue=>Q,
       notice=>Notice,idle=>Idle}}.

%% A worker can both start and finish between two polls. Read exactly the
%% appended events, so a retry cannot change the outcome of a previous job.
completed(Events,Prev,Count) when is_integer(Prev), Prev >= 0, Prev < Count ->
    [result(Id,json:decode(Detail)) ||
        #{<<"action">>:=A,<<"item">>:=Id,<<"detail">>:=Detail} <- lists:nthtail(Prev,Events),
        A=:= <<"auto_passed">> orelse A=:= <<"auto_failed">> orelse
        A=:= <<"auto_stale">> orelse A=:= <<"auto_aborted">>];
completed(_,_,_) -> [].

result(Id,Fields) ->
    (maps:with([<<"state">>,<<"profile">>,<<"auto_profile">>,<<"candidate">>,<<"patch">>,
                <<"preview_main">>,<<"preview">>,<<"preview_log">>,<<"auto_error">>],Fields))#{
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

%% Only the verifier lease spans the sandbox execution. Other operations can
%% acquire the short repository lock while that lease is held.
with_verifier(WithStore,Fun) ->
    erm_work_os:lock(WithStore(fun lock/1),Fun).

one(Repo,Profile,Owner) ->
    one(Repo,Profile,Owner,fun run/3).

one(Repo,Profile,Owner,Run) ->
    with_verifier(fun(F) -> with(Repo,F) end,fun() ->
        case with(Repo,fun(#{home:=Home}=S) ->
            %% Recheck after waiting for the verifier lease. A graceful
            %% stop must leave all jobs which have not been claimed queued.
            case may_claim(Home,Owner) of
                true -> claim(S,Profile);
                false -> idle
            end
        end) of
            idle -> idle;
            {Job,Main,Marker} ->
                try
                    Outcome = try erm_work_os:with_cancel(fun() -> revoked(Marker) end,fun() ->
                        erm_work_os:checkpoint(),
                        Run(Repo,Job,Main)
                    end) catch
                        throw:{work_cancelled,_} -> aborted;
                        throw:{work_error,Why} -> {failed,erm_work_info:display(Why,1200)};
                        _:_ -> {failed,<<"Verification unavailable. Inspect the log and retry.">>}
                    end,
                    with(Repo,fun(S) -> finish(S,Job,Main,Outcome) end)
                after
                    erase({?MODULE,Marker}),
                    file:delete(Marker)
                end
        end
    end).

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
    Fields = #{<<"state">>=><<"review">>,<<"auto_error">>=><<"Verification aborted">>,
        <<"auto_job">>=>null,<<"profile">>=>null,<<"candidate">>=>maps:get(<<"candidate">>,I),
        <<"patch">>=>maps:get(<<"patch">>,I),<<"preview">>=>null,<<"preview_main">>=>null,
        <<"preview_log">>=>null,<<"auto_log">>=>Log},
    {_,New} = erm_work_store:change(S,I,<<"auto_aborted">>,Fields),
    release(Home,I),
    New.

same_attempt(A,B) ->
    Keys = [<<"id">>,<<"state">>,<<"candidate">>,<<"auto_job">>,<<"token">>,<<"patch">>,<<"verification_order">>],
    maps:with(Keys,A) =:= maps:with(Keys,B).

release(Home,#{<<"state">>:= <<"auto_verifying">>,<<"auto_job">>:=Key}) when is_binary(Key) ->
    file:delete(marker(Home,Key));
release(_,_) -> ok.

recover(S,I) ->
    erm_work_os:lock(lock(S),fun() ->
        element(2,requeue(S,I))
    end).

requeue(#{home:=Home}=S,I) ->
    release(Home,I),
    erm_work_store:change(S,I,<<"verification_interrupted">>,
        #{<<"state">>=><<"verification_queued">>,<<"auto_job">>=>null,<<"profile">>=>null}).

claim(S=#{home:=Home,main:=Main},Profile) ->
    case queue(S) of
        [] -> idle;
        [#{<<"id">>:=Id,<<"state">>:=State}|_] ->
            I = erm_work_store:resolve(S,Id),
            case State of
                <<"auto_verifying">> ->
                    %% Acquiring this exclusive lease proves the old worker
                    %% cannot publish a result. Never trust a partial log.
                    {S1,_} = requeue(S,I),
                    claim(S1,Profile);
                _ ->
                    Key = erm_work_os:key(),
                    Log = filename:join(Home,<<Key/binary,".log">>),
                    Marker = marker(Home,Key),
                    {_,Job} = erm_work_store:change(S,I,<<"auto_start">>,
                        #{<<"state">>=><<"auto_verifying">>,<<"auto_job">>=>Key,
                          <<"auto_log">>=>Log,<<"auto_profile">>=>Profile,<<"profile">>=>null,
                          <<"preview">>=>null,<<"preview_main">>=>Main,<<"preview_log">>=>null}),
                    ok = erm_work_os:atomic_write(Marker,<<>>),
                    {Job,Main,Marker}
            end
    end.

run(Repo,#{<<"base">>:=Base,<<"candidate">>:=Candidate,<<"auto_log">>:=Log,
           <<"auto_profile">>:=Profile,<<"scope">>:=Scope,<<"id">>:=Id,
           <<"path">>:=Path,<<"branch">>:=Branch}=Job, Main) ->
    erm_work_git:clean(Repo,Path,Branch,Base),
    require(erm_work_verify:run(Repo,Candidate,Profile,Log),"Candidate verification failed"),
    case Base =:= Main of
        true -> {passed,Candidate,null};
        false ->
            %% Verify the original branch commit and the combined result. The
            %% latter is a private preview and is never reused to advance main.
            erm_work_os:checkpoint(),
            Preview = erm_work_git:merge_candidate(Repo,Main,Candidate,Scope,
                        <<"ECAI verification preview for ",Id/binary>>),
            erm_work_os:checkpoint(),
            erm_work_store:ref(#{repo=>Repo},Job,<<"preview">>,Preview),
            Second = <<Log/binary,".preview.log">>,
            try
                require(erm_work_verify:run(Repo,Preview,Profile,Second),"Merged preview failed"),
                {passed,Preview,Second}
            catch throw:{work_error,Why} -> {preview_failed,Why,Preview,Second}
            end
    end.

finish(S,#{<<"id">>:=Id}=Job,Main,Result) ->
    I = erm_work_store:resolve(S,Id),
    case same_attempt(I,Job) of
        false -> discarded;
        true when Result =:= aborted -> result(Id,abort(S,I));
        true -> publish(S,I,Main,Result)
    end.

publish(S=#{main:=Now,repo:=Repo},I,Main,Result) ->
    #{<<"id">>:=Id,<<"candidate">>:=C,<<"auto_profile">>:=Profile,
      <<"auto_log">>:=Log,<<"branch">>:=Branch,<<"base">>:=Base,<<"path">>:=Path}=I,
    Outcome = case {Result,Now =:= Main} of
        {{passed,_,_},false} -> stale;
        {{passed,_,_},true} ->
            try erm_work_git:clean(Repo,Path,Branch,Base), Result
            catch throw:{work_error,W} -> {failed,W} end;
        _ -> Result
    end,
    {Action,Fields} = case Outcome of
        {passed,Preview,Second} ->
            Final = case Profile of <<"check">> -> <<"checked">>; _ -> <<"verified">> end,
            {<<"auto_passed">>,#{<<"state">>=>Final,<<"profile">>=>Profile,
                <<"preview">>=>Preview,<<"preview_log">>=>Second,<<"auto_error">>=>null}};
        stale ->
            {<<"auto_stale">>,#{<<"state">>=><<"verification_queued">>,<<"profile">>=>null,
               <<"auto_error">>=><<"Main advanced. Verification queued again.">>}};
        {failed,Why} -> {<<"auto_failed">>,failure(Why)};
        {preview_failed,Why,Preview,Second} ->
            {<<"auto_failed">>,(failure(Why))#{<<"preview">>=>Preview,<<"preview_log">>=>Second}}
    end,
    %% Persist the identity and log pointers with the final event. Retry and
    %% revision actions can reset these on the work item before the next poll.
    Complete = maps:merge(#{<<"preview">>=>null,<<"preview_log">>=>null},Fields),
    Evidence = Complete#{<<"auto_job">>=>null,<<"candidate">>=>C,<<"patch">>=>maps:get(<<"patch">>,I),
        <<"auto_log">>=>Log,<<"auto_profile">>=>Profile,<<"preview_main">>=>Main},
    {_,New} = erm_work_store:change(S,I,Action,Evidence),
    result(Id,New).

failure(Why) -> #{<<"state">>=><<"review">>,<<"profile">>=>null,
                  <<"auto_error">>=>erm_work_info:display(Why,1200)}.
