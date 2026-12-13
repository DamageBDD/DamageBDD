%% Optional ECAI integration boundary. ERM owns its portable policy format and
%% deterministic baseline so a standalone user node can always rank music.
-module(erm_dj_engine).
-export([recommend/6,status/1]).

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
