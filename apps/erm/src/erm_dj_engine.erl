%% Optional ECAI integration boundary. ERM owns its portable policy format and
%% deterministic baseline so a standalone user node can always rank music.
-module(erm_dj_engine).
-export([recommend/6,recommend_indexed/6,status/1]).

status(Opts) ->
    case requested(Opts) of
        erm -> info(erm,erm,configured);
        auto -> case ready() of
            ok -> info(auto,ecai,available);
            {error,R} -> info(auto,erm,R)
        end;
        ecai -> case ready() of
            ok -> info(ecai,ecai,available);
            {error,R} -> info(ecai,unavailable,R)
        end;
        invalid -> info(invalid,unavailable,invalid_ranking_backend)
    end.

recommend(Tracks,Context,Policy,Feedback,Limit,Opts) ->
    I=status(Opts),
    case maps:get(backend,I) of
        unavailable -> {{error,{music_backend_unavailable,maps:get(reason,I)}},I};
        erm -> {local_rank(Tracks,Context,Policy,Feedback,Limit),I};
        ecai ->
            Result=external_rank(Tracks,Context,Policy,Feedback,Limit),
            case Result of
                {ok,_} -> {Result,I};
                {error,Reason} -> case maps:get(requested,I) of
                    auto -> {local_rank(Tracks,Context,Policy,Feedback,Limit),
                             info(auto,erm,Reason)};
                    ecai -> {{error,{music_backend_failed,Reason}},
                             info(ecai,unavailable,Reason)}
                end
            end
    end.

%% The portable ranker accepts at most 10,000 rows per call. Rank each
%% catalog style in bounded batches, then merge the best scores globally.
%% Equal scores alternate styles, so a large release or genre cannot fill
%% every slot by winning the deterministic ID tie-break.
recommend_indexed(Tracks,Context,Policy,Feedback,Limit,Opts)
  when is_integer(Limit), Limit >= 0, Limit =< 100 ->
    case lists:any(fun(T) -> maps:get(source,T,undefined) =:= ektoplazm_catalog end, Tracks) of
        false -> recommend(Tracks,Context,Policy,Feedback,Limit,Opts);
        true ->
            %% Partition before truncation so even a resident outside the top
            %% N of a large genre stays eligible. Use one combined result for
            %% the catalog's eviction scores. No artificial score bonus.
            Groups = maps:groups_from_list(fun(T) ->
                {priority(T,Context),style_group(T)}
            end, Tracks),
            Rank = fun(Batch) -> recommend(Batch,Context,Policy,Feedback,Limit,Opts) end,
            try
                {GroupsRanked,Engine} = lists:mapfoldl(fun({{Priority,_},Group},_) ->
                    {Rows,Info} = rank_batches(Group,Rank,[]),
                    Best = lists:sublist(lists:sort(fun score_order/2, Rows),Limit),
                    {[{Priority,I,T} || {I,T} <- lists:enumerate(Best)],Info}
                end, status(Opts), maps:to_list(Groups)),
                Final = lists:sort(fun({PA,IA,A},{PB,IB,B}) ->
                    {PA,-maps:get(score,A),IA,maps:get(id,A)} <
                    {PB,-maps:get(score,B),IB,maps:get(id,B)}
                end, lists:append(GroupsRanked)),
                {{ok,[T || {_,_,T} <- lists:sublist(Final,Limit)]},Engine}
            catch throw:{rank_failed,Error} -> Error end
    end;
recommend_indexed(_,_,_,_,_,Opts) -> {{error,invalid_recommendation_input},status(Opts)}.

%% Listen filters explicit constraints and recent plays before ranking.
%% Suit the prompt first, then prefer audio that needs no network fetch.
%% The cache hint never replaces the checks at prepare/play time.
priority(T,#{cache_first:=true}=C) ->
    Hints = maps:get(preferred_tags,C,[]),
    Relevant = Hints =:= [] orelse lists:any(fun(Tag) ->
        lists:member(string:casefold(Tag),Hints)
    end,maps:get(tags,T,[])),
    Fetch = maps:get(source,T,undefined) =:= ektoplazm_catalog andalso
            maps:get(cached,T,false) =/= true,
    {not Relevant,Fetch};
priority(_,_) -> normal.

style_group(#{source:=ektoplazm_catalog,tags:=[Style|_]}) -> Style;
style_group(#{source:=ektoplazm_catalog}) -> untagged;
style_group(_) -> local.

rank_batches(Tracks,Rank,Acc) when length(Tracks) > 5000 ->
    {Batch,Rest} = lists:split(5000,Tracks),
    {Rows,_} = rank_batch(Batch,Rank),
    rank_batches(Rest,Rank,Rows ++ Acc);
rank_batches(Tracks,Rank,Acc) ->
    {Rows,Engine} = rank_batch(Tracks,Rank),
    {Rows ++ Acc,Engine}.

rank_batch(Tracks,Rank) ->
    case Rank(Tracks) of
        {{ok,Rows},Engine} -> {Rows,Engine};
        Error -> throw({rank_failed,Error})
    end.

score_order(A,B) ->
    {-maps:get(score,A),maps:get(id,A)} < {-maps:get(score,B),maps:get(id,B)}.

local_rank(T,C,P,F,N) ->
    %% Defensive guard also covers a stale/incompatible hot-loaded local module.
    try erm_dj_ranker:recommend(T,C,P,F,N)
    catch _:_ -> {error,invalid_recommendation_input} end.

external_rank(T,C,P,F,N) ->
    case erm_dj_policy:validate(P) of
        {ok,Normalized} ->
            case invoke(ecai_dj_package,validate,[Normalized]) of
                {ok,{ok,Normalized}} ->
                    case invoke(ecai_music_recommender,recommend,[T,C,Normalized,F,N]) of
                        {ok,{ok,Rows}} -> validate_rows(Rows,T,N);
                        {ok,{error,R}} -> {error,{backend_rejected,reason(R)}};
                        {ok,_} -> {error,invalid_backend_result};
                        E -> E
                    end;
                {ok,_} -> {error,incompatible_policy_backend};
                E -> E
            end;
        E -> E
    end.

%% An optional backend cannot fabricate recordings, mutate playback paths or
%% return duplicates. Keep original candidate metadata and only adopt ranking
%% scores and reasons; the existing match/media boundaries still own playback.
validate_rows(Rows,Tracks,Limit) ->
    try
        true=is_integer(Limit) andalso Limit>=0 andalso Limit=<100,
        true=is_list(Tracks) andalso length(Tracks)=<10000,
        true=is_list(Rows) andalso length(Rows)=<Limit,
        ById=maps:from_list([{maps:get(id,T),T}||T<-Tracks]),
        true=map_size(ById)=:=length(Tracks),
        Ids=[maps:get(id,T)||T<-Rows],
        true=length(lists:usort(Ids))=:=length(Ids),
        Clean=[begin
            #{score:=Score,reasons:=Reasons}=R,
            true=is_integer(Score),true=is_map(Reasons),
            Original=maps:get(maps:get(id,R),ById),
            Original#{score=>Score,reasons=>Reasons#{backend=>ecai}}
        end||R<-Rows],
        {ok,Clean}
    catch _:_ -> {error,invalid_backend_result} end.

requested(Opts) when is_map(Opts) ->
    case maps:get(ranking_backend,Opts,auto) of
        auto->auto; erm->erm; ecai->ecai; _->invalid
    end;
requested(_) -> invalid.
info(Requested,Backend,Reason) -> #{requested=>Requested,backend=>Backend,reason=>Reason}.
ready() -> ready([{ecai_dj_package,[{default,0},{validate,1}]},
                 {ecai_music_recommender,[{recommend,5}]}]).
ready([]) -> ok;
ready([{M,Exports}|Rest]) ->
    case code:ensure_loaded(M) of
        {module,M} ->
            case lists:all(fun({F,A})->erlang:function_exported(M,F,A) end,Exports) of
                true->ready(Rest);
                false->{error,{incompatible_module,M}}
            end;
        {error,R} -> {error,{missing_module,M,reason(R)}}
    end.
invoke(M,F,A) ->
    try {ok,apply(M,F,A)}
    catch Class:R -> {error,{backend_exception,Class,reason(R)}} end.
%% Never retain arbitrary exception payloads, stack traces or candidate lists
%% in catalogue state/status (the reported undef logged the entire library).
reason(R) when is_atom(R) -> R;
reason(_) -> backend_error.
