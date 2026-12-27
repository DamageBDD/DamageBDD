%% Repository-level release gate. A work-item merge is not a release.
-module(erm_work_release).
-export([run/2, status/1]).
-ifdef(TEST).
-export([run/3]).
-endif.
-import(erm_work_os, [require/2]).
-import(erm_work_git, [git/2, oid/2, clean/4]).

-define(ITEM, <<"repository-release">>).

%% Use the trusted verifier with a clean source snapshot, never a candidate's
%% verifier, scoped filter or pre-existing project artifacts.
run(WithStore, Expected) ->
    run(WithStore, Expected, fun(Repo, Head, Log) ->
        erm_work_pool:with_verification_mode(<<"collect_all">>,
            fun() -> erm_work_verify:run_clean(Repo, Head, <<"eunit">>, Log) end)
    end).

run(WithStore, Expected, Verify) ->
    valid(Expected),
    erm_work_auto:with_verifier(WithStore, fun() ->
        %% Keep the repository lock only for the snapshot and publication.
        %% The long-running sandbox holds the normal verifier lease.
        {Repo, Attempt} = WithStore(fun(S=#{repo:=R,home:=Home,main:=Main}) ->
            require(Expected =:= Main, "Main changed; refresh before releasing"),
            clean(R, R, <<"main">>, Expected),
            Tag = tag(Expected),
            require(tag_oid(R, Tag) =:= <<>> orelse released(S,Expected),
                    "Release tag already exists without matching ERM evidence"),
            Key = erm_work_os:key(),
            Log = filename:join(Home, <<Key/binary,".log">>),
            Details = #{<<"commit">>=>Expected,<<"tag">>=>Tag,<<"attempt">>=>Key,
                        <<"log">>=>Log,<<"profile">>=><<"eunit">>,
                        <<"wall_ms">>=>erm_work_verify:release_wall_ms(),
                        <<"eunit_scope">>=><<"umbrella">>,<<"policy">>=><<"clean">>,
                        <<"verification_mode">>=><<"collect_all">>},
            record(S, <<"release_started">>, Details#{<<"result">>=><<"started">>}),
            %% Preserve the exact object even if main is externally rewritten.
            git(R, ["update-ref", <<"refs/erm/releases/",Key/binary>>, Expected]),
            {R, Details}
        end),
        Log = maps:get(<<"log">>, Attempt),
        Result = try
            erm_work_os:checkpoint(),
            case Verify(Repo, Expected, Log) of
                true -> erm_work_os:checkpoint(), passed;
                false -> {failed, <<"Full regression failed">>}
            end
        catch
            throw:{work_cancelled,_}=Cancelled -> {cancelled, Cancelled};
            throw:{work_error,Why} -> {failed, erm_work_info:display(Why,1200)};
            _:_ -> {failed, <<"Regression unavailable. Inspect the private log.">>}
        end,
        finish(WithStore, Attempt, Result)
    end).

finish(WithStore, Attempt, {cancelled, Cancelled}) ->
    %% Persist the cancellation even though the caller's abort flag is set.
    erm_work_os:with_cancel(fun() -> false end, fun() ->
        WithStore(fun(S) ->
            record(S, <<"release_cancelled">>, Attempt#{<<"result">>=><<"cancelled">>})
        end)
    end),
    throw(Cancelled);
finish(WithStore, Attempt, {failed, Why}) ->
    WithStore(fun(S) ->
        record(S, <<"release_failed">>, Attempt#{<<"result">>=><<"failed">>,<<"reason">>=>Why})
    end),
    require(false, [Why, " (log ", maps:get(<<"log">>,Attempt), ")"]);
finish(WithStore, Attempt=#{<<"commit">>:=Head,<<"tag">>:=Tag}, passed) ->
    %% A clean checkout and exact main are checked again after regression.
    %% After the final checkpoint publication and its receipt must complete
    %% together, even if the UI abort button is pressed late.
    try WithStore(fun(S=#{repo:=Repo,main:=Main}) ->
        require(Main =:= Head, "Main advanced during regression; release is stale"),
        clean(Repo, Repo, <<"main">>, Head),
        erm_work_os:checkpoint(),
        erm_work_os:with_cancel(fun() -> false end, fun() ->
            %% A passing receipt precedes the non-overwriting tag update.
            %% Status requires BOTH: an interrupted write never looks released.
            S1 = record(S, <<"release_passed">>, Attempt#{<<"result">>=><<"passed">>}),
            case tag_oid(Repo,Tag) of
                <<>> ->
                    erm_work_git:release_tag(Repo,Head);
                Head ->
                    require(released(S,Head),"Existing release tag has no ERM receipt");
                _ -> require(false,"Release tag points elsewhere; refusing to overwrite")
            end,
            Receipt = Attempt#{<<"result">>=><<"released">>},
            record(S1, <<"release_completed">>, Receipt),
            Receipt
        end)
    end)
    catch
        throw:{work_cancelled,_}=Cancelled -> finish(WithStore,Attempt,{cancelled,Cancelled});
        throw:{work_error,Why} ->
            finish(WithStore,Attempt,{failed,erm_work_info:display(Why,1200)})
    end.

%% Main moving away from a previously tested tag is not a release of the new
%% head. A manual tag without ERM evidence is not a verified release either.
status(S=#{main:=Main,repo:=Repo}) ->
    Current = [D || D=#{<<"commit">>:=C} <- attempts(S), C =:= Main],
    Latest = case Current of [First|_] -> First; [] -> #{} end,
    %% Keep the current verifier separate from any historic attempt's limit.
    Base = #{<<"main">>=>Main,<<"tag">>=>tag(Main),
             <<"verifier_wall_ms">>=>erm_work_verify:release_wall_ms()},
    case released(S,Main) of
        true ->
            [Receipt|_] = [D || D=#{<<"result">>:=<<"passed">>} <- Current],
            maps:merge(Receipt,Base#{<<"result">>=><<"released">>,
                <<"last_attempt_result">>=>maps:get(<<"result">>,Latest,null),
                <<"last_attempt_log">>=>maps:get(<<"log">>,Latest,null)});
        false ->
            Result = case {tag_oid(Repo,tag(Main)), maps:get(<<"result">>,Latest,none)} of
                {<<>>,none} -> <<"unreleased">>;
                {<<>>,<<"started">>} -> <<"running_or_interrupted">>;
                {<<>>,<<"passed">>} -> <<"tag_pending">>;
                {<<>>,<<"released">>} -> <<"tag_missing">>;
                {<<>>,R} -> R;
                _ -> <<"tag_without_receipt">>
            end,
            maps:merge(Latest,Base#{<<"result">>=>Result})
    end.

released(S=#{repo:=Repo},Head) ->
    tag_oid(Repo,tag(Head)) =:= Head andalso
        lists:any(fun(D) ->
            maps:get(<<"commit">>,D,null) =:= Head andalso
            maps:get(<<"tag">>,D,null) =:= tag(Head) andalso
            maps:get(<<"result">>,D,null) =:= <<"passed">> andalso
            maps:get(<<"profile">>,D,null) =:= <<"eunit">> andalso
            maps:get(<<"eunit_scope">>,D,null) =:= <<"umbrella">> andalso
            maps:get(<<"policy">>,D,null) =:= <<"clean">>
        end, attempts(S)).

attempts(#{events:=Events}) ->
    [json:decode(Detail) || #{<<"item">>:=?ITEM,<<"detail">>:=Detail} <- lists:reverse(Events)].
record(S, Action, Details) -> erm_work_store:save(erm_work_store:event(S,?ITEM,Action,Details)).

tag(Head) -> <<"erm-verified-",Head/binary>>.
tag_ref(Tag) -> <<"refs/tags/",Tag/binary>>.
%% Compare the raw ref, not a peeled annotated tag or another commit.
tag_oid(Repo,Tag) ->
    case erm_work_git:run(Repo,["show-ref","--verify","--quiet",tag_ref(Tag)]) of
        {0,_} -> git(Repo,["show-ref","--verify","--hash",tag_ref(Tag)]);
        {1,_} -> <<>>;
        _ -> require(false,"Cannot inspect release tag")
    end.
valid(Head) ->
    require(is_binary(Head) andalso
        re:run(Head, <<"^[0-9a-f]{40}(?:[0-9a-f]{24})?\\z">>,[{capture,none}]) =:= match,
        "Release requires the exact full main commit ID").
