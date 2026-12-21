%% Local advisory bridge. The trusted CI adapter alone owns an open run.
%% An observation never counts as a verified repair or authorizes execution.
-module(ecai_code_experience).
-behaviour(gen_server).

-export([start_link/0, status/0, open/1, next/2, observe/3, finish/1, abort/1,
         record_verification/1, advice/1]).
-export([init/1, handle_call/3, handle_info/2, handle_cast/2, terminate/2]).

-define(P, ecai_persistent_learning).
-define(PINS, ecai_experience_pins).
-define(MAX_ROWS, 128).
-define(IDLE, 900000).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
enabled() -> application:get_env(ecai, code_experience_enabled, false) =:= true.
call(Request, Timeout) ->
    case enabled() of
        false -> {error, disabled};
        true ->
            try gen_server:call(?MODULE, Request, Timeout)
            catch exit:_ -> {error, unavailable} end
    end.

status() ->
    case call(status, 500) of
        {ok, S} -> S;
        {error, Reason} -> #{enabled => enabled(), state => Reason}
    end.

open(Spec) -> call({open, Spec}, infinity).
next(Ref, Eligible) -> call({run, Ref, {next, Eligible}}, infinity).
observe(Ref, Receipt, Trace) -> call({run, Ref, {observe, Receipt, Trace}}, infinity).
finish(Ref) -> call({run, Ref, finish}, infinity).
abort(Ref) -> call({run, Ref, abort}, infinity).

%% Invoked only after the worker has won its persistent write. Never enqueue
%% source, generated patch bytes, credentials, diagnostics or verifier logs.
record_verification(Repair) ->
    try
        case enabled() andalso is_pid(whereis(?MODULE)) of
            true ->
                case ecai_verifier_observation:summarize(Repair) of
                    {ok, Row} -> gen_server:cast(?MODULE, {verified, Row});
                    skip -> ok
                end;
            false -> ok
        end
    catch _:_ -> ok end.

%% Only bounded counts keyed to the exact source pin enter the prompt.
advice(#{application := A, module := M, base_commit := H,
         analysis := #{source_sha256 := Sha}}) ->
    case call({advice, A, M, H, Sha}, 500) of
        {ok, Summary} -> Summary;
        _ -> undefined
    end;
advice(_) -> undefined.

init([]) ->
    process_flag(trap_exit, true),
    {ok, #{owner => undefined, active => none, diagnostic => none}}.

handle_call(status, _, #{active := Run, owner := P, diagnostic := D} = S) ->
    {reply, {ok, #{enabled => true, authority => advisory,
                    active => Run =/= none, resident => is_pid(P),
                    last_error => D}}, S};
handle_call({advice, A, M, H, Sha}, _, S) ->
    Reply = try
        {ok, Root} = ?PINS:current(H),
        guidance(key(Root,A,M,H,Sha), history())
    catch _:_ -> {error, unavailable} end,
    {reply, Reply, S};
handle_call({open, Spec}, {Caller,_}, #{active := none} = S) ->
    try
        {Job, Args} = prepare(Spec),
        start_job(Caller, Job, Args, S)
    catch
        throw:{reject, Why} -> {reply, {error, Why}, S};
        _:_ -> {reply, {error, invalid_request}, S}
    end;
handle_call({open, _}, _, S) -> {reply, {error, busy}, S};
handle_call({run, Ref, Action}, {Caller,_},
            #{owner := P, active := #{ref := Ref, caller := Caller} = Job} = S) ->
    try
        case enabled() orelse Action =:= abort of
            true -> step(Action, P, Job, S);
            false -> cancel(disabled, S)
        end
    catch _:_ -> cancel(invalid_operation, S) end;
handle_call({run, _, _}, _, S) -> {reply, {error, invalid_session}, S};
handle_call(_, _, S) -> {reply, {error, bad_request}, S}.

handle_cast({verified, #{application := A, module := M, base_commit := H,
                         source_sha256 := Sha, id := Id, kind := Kind}}, S) ->
    try
        true = enabled(),
        true = is_binary(Id) andalso byte_size(Id) =:= 64,
        true = lists:member(Kind, kinds()),
        {ok, Root, _} = ?PINS:check(A,M,H,Sha,[]),
        K = key(Root,A,M,H,Sha),
        Hist = history(),
        Rows = maps:get(verifier, Hist),
        case lists:keymember(Id, 1, Rows) of
            true -> ok;
            false -> ok = save(Hist#{verifier := limit([{Id,K,Kind}|Rows])})
        end,
        {noreply, S}
    catch _:_ -> {noreply, S#{diagnostic := verifier_observation_skipped}} end;
handle_cast(_, S) -> {noreply, S}.

handle_info({'DOWN', Mon, process, _, _}, #{active := #{monitor := Mon}} = S) ->
    {noreply, release(S)};
handle_info({timeout, Timer, idle}, #{active := #{timer := Timer}} = S) ->
    {noreply, (release(S))#{diagnostic := idle_timeout}};
handle_info({'EXIT', P, _}, #{owner := P} = S) when is_pid(P) ->
    {noreply, (release(S#{owner := undefined}))#{diagnostic := owner_down}};
handle_info(_, S) -> {noreply, S}.

terminate(_, #{owner := P}) when is_pid(P) -> catch ?P:stop(P), ok;
terminate(_, _) -> ok.

%% Path identities are regular blobs read from the pinned Git tree. Caller
%% supplies the adapter/build configuration digest and all indirect paths.
prepare(#{application := A, module := M, base_commit := H, source_sha256 := Sha,
          dependencies := Files, protocol := Protocol, profile_sha256 := Profile,
          request := #{id := Id, traces := Seed, tests := Tests} = Q,
          profiles := Profiles} = Spec) ->
    true = is_binary(Protocol) andalso byte_size(Protocol) > 0 andalso byte_size(Protocol) =< 128,
    true = is_binary(Profile) andalso byte_size(Profile) =:= 64,
    Profile = binary:encode_hex(binary:decode_hex(Profile), lowercase),
    true = is_list(Files) andalso Files =/= [],
    Bins = lists:sort(maps:get(bins, Spec, [])),
    {Root, Git} = case ?PINS:check(A,M,H,Sha,Files) of
        {ok, R, Pins} -> {R,Pins};
        {error, E} -> throw({reject,E})
    end,
    K = digest({Root,A,M,Protocol}),
    Identity = digest({track34,1,Profile,Seed,Bins,9,erlang:system_info(system_version)}),
    Deps = lists:sort([[<<"runtime">>,Identity]|Git]),
    Opts = #{bins => Bins, loss => 9, profiles => Profiles, mode => <<"online">>},
    Job = #{key => key(Root,A,M,H,Sha), head => H, root => Root, pending => none,
            run_id => digest({K,Deps,H,Id,Tests,Profiles}),
            counts => #{correct => 0, wrong => 0, abstained => 0, changed => 0}},
    {Job, {K,Deps,Q,Opts}}.

owner(#{owner := P} = S) when is_pid(P) -> {P,S};
owner(S) ->
    #{state_root := Dir} = ecai_learning_store:status(),
    File = ecai_code_paths:dets_file(Dir, "code-experience-v1.db"),
    case ?P:start_link(File) of
        {ok, P} -> {P,S#{owner := P}};
        _ -> throw({reject, unavailable_checkpoint})
    end.

start_job(Caller, Job, {K,D,Q,O}, S0) ->
    {P,S} = owner(S0),
    try
        Cache = case ?P:lookup(P,K,D) of
            {hit,_,N} -> {hit,N};
            miss -> miss
        end,
        case ?P:begin_job(P,K,D,Q,O) of
            {ok, #{ranking := Ranking, ticket := Ticket}} ->
                Ref = make_ref(),
                Active = Job#{ref => Ref, caller => Caller, monitor => monitor(process,Caller),
                              references => maps:from_list([{I,V} || [I,V,_] <- maps:get(tests,Q)])},
                Info = #{session => Ref, authority => advisory, ranking => Ranking,
                         cache => Cache, ticket => Ticket},
                {reply,{ok,Info},touch(Active,S)};
            Error -> {reply,Error,S}
        end
    catch _:_ -> {reply,{error,unavailable},S} end.

step({next, Eligible}, P, Job, S) ->
    case ?P:next(P,Eligible) of
        {ok, #{receipt := R, id := Id, prediction := #{result := Pred}} = Issued, Phases} ->
            Pending = {Eligible,R,Pred,maps:get(Id,maps:get(references,Job))},
            {reply,{ok,Issued,Phases},touch(Job#{pending := Pending},S)};
        Other -> {reply,Other,S}
    end;
step({observe,R,T}, P, #{pending := {Eligible,R,Pred,Expected}, counts := C} = Job, S) ->
    case ?P:observe(P,Eligible,R,T) of
        {ok,[Digest,_,_,_]} ->
            [_,_,_,Y] = lists:last(T),
            Field = case Pred of -1 -> abstained; Y -> correct; _ -> wrong end,
            N = C#{Field := maps:get(Field,C)+1,
                   changed := maps:get(changed,C) + bool(Y =/= Expected)},
            {reply,{ok,Digest},touch(Job#{counts := N, pending := none},S)};
        Other -> {reply,Other,S}
    end;
step({observe,_,_}, _, _, S) -> {reply,{error,invalid_receipt},S};
step(abort, _, _, S) -> {reply,ok,release(S)};
step(finish, P, #{head := H,root := Root,key := Key,run_id := Id,counts := Counts}, S) ->
    case ?PINS:current(H) of
        {ok,Root} ->
            case ?P:finish(P) of
                ok ->
                    %% The model commits first. Failure to publish its summary
                    %% must not turn into an invitation to replay the batch.
                    Result = try
                        Hist = history(),
                        Rows = lists:keydelete(Key,1,maps:get(traces,Hist)),
                        ok = save(Hist#{traces := limit([{Key,Id,Counts}|Rows])}),
                        published
                    catch _:_ -> unavailable end,
                    {reply,{ok,Counts#{summary => Result,run_id => Id}},clear(S)};
                Error -> {reply,Error,S}
            end;
        _ -> cancel(stale_base,S)
    end;
step(_, _, _, S) -> {reply,{error,bad_request},S}.

bool(true) -> 1;
bool(false) -> 0.

touch(Job,S) ->
    stop_timer(Job),
    S#{active := Job#{timer => erlang:start_timer(?IDLE,self(),idle)}}.
stop_timer(#{timer := T}) -> erlang:cancel_timer(T);
stop_timer(_) -> ok.
clear(#{active := none} = S) -> S;
clear(#{active := #{monitor := Mon} = Job} = S) ->
    demonitor(Mon,[flush]), stop_timer(Job), S#{active := none}.
release(#{owner := P} = S) when is_pid(P) -> catch ?P:abort(P), clear(S);
release(S) -> clear(S).
cancel(Reason,S) -> {reply,{error,Reason},release(S)}.

digest(T) -> binary:encode_hex(crypto:hash(sha256,term_to_binary(T,[deterministic])),lowercase).
key(Root,A,M,H,Sha) -> digest({Root,A,M,H,Sha}).
limit(L) -> lists:sublist(L,?MAX_ROWS).

history() ->
    case ecai_learning_store:get_checkpoint(?MODULE) of
        {ok,#{version := 1, traces := _, verifier := _} = Hist} -> Hist;
        not_found -> #{version => 1, traces => [], verifier => []}
    end.
save(Hist) -> ecai_learning_store:put_checkpoint(?MODULE,Hist).

kinds() ->
    [eunit_validated,validated_with_warning,validation_without_eunit,
     compile_failed,eunit_failed,other_failed].

%% Re-project even data read from local storage. An unrelated checkpoint
%% key, path or free-form field must never get into a repair request.
guidance(Key,#{traces := Ts, verifier := Vs}) ->
    true = length(Ts) =< ?MAX_ROWS andalso length(Vs) =< ?MAX_ROWS,
    Last = case lists:keyfind(Key,1,Ts) of
        false -> #{};
        {_,_,Counts} ->
            Values = maps:with([correct,wrong,abstained,changed], Counts),
            true = map_size(Values) =:= 4 andalso
                   lists:all(fun(N) -> is_integer(N) andalso N >= 0 andalso N =< 128 end,
                             maps:values(Values)),
            #{latest_trace_batch => Values}
    end,
    V = lists:foldl(fun(Kind,Acc) ->
        maps:update_with(Kind,fun(N) -> N+1 end,1,Acc)
    end, #{}, [K || {_,Target,K} <- Vs, Target =:= Key, lists:member(K,kinds())]),
    case {map_size(Last),map_size(V)} of
        {0,0} -> {error,no_evidence};
        _ -> {ok,Last#{authority => advisory, full_verification_required => true,
                       observed_verifier_outcomes => V}}
    end.
