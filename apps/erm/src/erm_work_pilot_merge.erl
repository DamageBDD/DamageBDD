%% Local integration of explicitly enrolled pilot work only. The scheduler
%% owns policy and the job lease. A planning result never grants permission.
-module(erm_work_pilot_merge).
-export([check/2,run/5,owned/1]).
-ifdef(TEST).
-export([allowed/1]).
-endif.
-import(erm_work_os,[require/2]).
-import(erm_work_git,[git/2,oid/2,clean/4]).

owned(#{<<"security">>:=null,<<"parent">>:=null}=I) ->
    erm_work_pilot:managed(I) andalso match(maps:get(<<"pilot_id">>,I),<<"^[a-f0-9]{32}\\z">>);
owned(_) -> false.

match(B,RE) -> re:run(B,RE,[{capture,none}]) =:= match.

-spec check(map(),map()) -> ok | {hold,binary()}.
check(S,I) ->
    try validate(S,I)
    catch
        throw:{work_error,Why} -> {hold,Why};
        _:_ -> {hold,<<"Incomplete or inconsistent pilot evidence. Inspect history.">>}
    end.

validate(S=#{repo:=Repo,home:=Home,main:=Main},I) ->
    require(owned(I) andalso maps:get(<<"suspended">>,I,false) =:= false,
            "This item requires individual approval."),
    #{<<"id">>:=Id,<<"scope">>:=Scope,<<"base">>:=Base,<<"candidate">>:=C,
      <<"preview">>:=P,<<"path">>:=Path,<<"branch">>:=Branch,<<"state">>:=State} = I,
    require(lists:member(State,[<<"verified">>,<<"accepted">>,<<"queued">>]) andalso
            erm_work_store:resolve(S,Id) =:= I,"Pilot selection changed. Refresh the item."),
    require(maps:get(<<"profile">>,I,null) =:= <<"eunit">> andalso
            maps:get(<<"eunit_scope">>,I,null) =:= Scope andalso is_binary(P) andalso
            maps:get(<<"preview_main">>,I,null) =:= Main andalso
            lists:all(fun(K) -> maps:get(K,I,missing) =:= null end,
                      [<<"auto_job">>,<<"auto_error">>,<<"integration">>,<<"onto">>]),
            "Require a passing scoped EUnit preview for current main."),
    require(erm_work_git:scope_paths(Scope) =:= [Scope],"Review cross-application changes manually."),
    require(erm_work_inbox:from_codex(S,I) andalso
            maps:get(<<"codex_token">>,I,null) =:= maps:get(<<"token">>,I) andalso
            maps:get(<<"codex_handoff">>,I,null) =:= null,"Require a direct native Codex submission."),
    R = maps:get(<<"resolution">>,I,null),
    require(R =:= null orelse automatic(R,I,Main,C,P),"Review the saved resolution manually."),
    require(receipt(S,I,R),"No matching automatic EUnit receipt. Inspect verification history."),
    trusted(Repo,Home),
    journal(S,I),
    require(erm_work_git:merge_status(S,I) =:= unmerged,"Cannot confirm an unmerged candidate."),
    clean(Repo,Repo,<<"main">>,Main),
    Expected = case State of <<"verified">> -> Base; _ -> C end,
    clean(Repo,Path,Branch,Expected),
    require(oid(Repo,<<"refs/erm/candidate/",Id/binary,"/",C/binary>>) =:= C andalso
            git(Repo,["show","-s","--format=%P",C]) =:= Base andalso
            git(Repo,["merge-base","--all",Main,C]) =:= Base,
            "Missing candidate or changed base. Review Git history."),
    Paths = checked_delta(Repo,Base,C,Scope),
    case Base =:= Main of
        true -> require(P =:= C andalso R =:= null,"Unexpected candidate preview.");
        false ->
            require(oid(Repo,<<"refs/erm/preview/",Id/binary,"/",P/binary>>) =:= P andalso
                    git(Repo,["show","-s","--format=%P",P]) =:= <<Main/binary," ",C/binary>>,
                    "Missing or stale merge preview."),
            require(checked_delta(Repo,Main,P,Scope) -- Paths =:= [],
                    "The preview includes files outside the candidate.")
    end.

trusted(Repo,Home) ->
    require(filename:join(erm_work_trust:observe(Repo),<<"erm-work">>) =:= Home,
            "The trusted checkout changed.").

automatic(#{<<"automatic">>:=true,<<"verified">>:=true,<<"input">>:=Key,
            <<"main">>:=M,<<"candidate">>:=C,<<"commit">>:=P},I,M,C,P) ->
    erm_work_resolution:identity(I) =:= Key;
automatic(_,_,_,_,_) -> false.

%% Bind an ordinary pass to its precise candidate/preview and log, or an
%% explicitly generated resolution to the independent scoped verification.
receipt(#{events:=Events},#{<<"id">>:=Id}=I,R) ->
    Mine = [E || #{<<"item">>:=K}=E <- lists:reverse(Events),K =:= Id],
    Pass = latest(Mine,[<<"auto_passed">>,<<"passed">>,<<"auto_failed">>,<<"verify_failed">>]),
    case {Pass,R} of
        {{<<"passed">>,#{<<"resolution">>:=R,<<"profile">>:=<<"eunit">>}},#{<<"pilot">>:=true}} ->
            {_,D} = latest(Mine,[<<"verification">>]),
            maps:get(<<"commit">>,D) =:= maps:get(<<"preview">>,I) andalso
            same(I,D,[<<"preview">>,<<"preview_main">>,<<"eunit_scope">>,<<"auto_log">>]);
        {{<<"auto_passed">>,D},_} ->
            same(I,D,[<<"candidate">>,<<"patch">>,<<"preview">>,<<"preview_main">>,
                      <<"profile">>,<<"eunit_scope">>,<<"auto_log">>,<<"preview_log">>,<<"resolution">>]);
        _ -> false
    end.

latest([],_) -> none;
latest([#{<<"action">>:=A,<<"detail">>:=D}|Rest],Names) ->
    case lists:member(A,Names) of true -> {A,json:decode(D)}; false -> latest(Rest,Names) end.

same(A,B,Keys) -> lists:all(fun(K) -> maps:get(K,A) =:= maps:get(K,B) end,Keys).

journal(S,#{<<"id">>:=Id,<<"patch">>:=Patch}=I) ->
    #{active:=false,thread:=T,history:=History} = erm_codex_store:load(erm_codex_store:binding(S,I)),
    Expected = case maps:get(<<"resolution">>,I,null) of
        #{<<"pilot">>:=true} -> <<"unchanged">>;
        _ -> <<"verification_queued">>
    end,
    Valid = case lists:reverse(History) of
        [#{<<"type">>:=<<"result">>,<<"pilot">>:=true,<<"status">>:=Expected,<<"thread_id">>:=T,<<"turn_id">>:=U,
           <<"id">>:=Id,<<"patch">>:=Patch}=Result|_] when is_binary(T),T =/= <<>>,is_binary(U),U =/= <<>> ->
            maps:get(<<"pilot_proposal">>,Result,false) =:= (Expected =:= <<"unchanged">>);
        _ -> false
    end,
    require(Valid,"The latest Codex turn does not match this candidate.").

%% Restrict both the original delta and the effective integration delta.
%% Use Git objects, never paths listed by a model, widget or patch header.
checked_delta(Repo,From,To,Scope) ->
    Paths = erm_work_git:validate_delta(Repo,From,To,Scope),
    require(length(Paths) =< 8 andalso lists:all(fun allowed/1,Paths),
            "Change outside pilot approval paths. Review individually."),
    Args = ["diff-tree","-r","--no-commit-id","--no-renames","--no-ext-diff","--no-textconv"],
    Raw = erm_work_git:raw(Repo,Args++["--raw","-z",From,To,"--"]),
    Modes = binary:split(Raw,<<0>>,[global,trim]),
    require(regular(Modes),"Deletes, renames and mode changes require review."),
    Stats = git(Repo,Args++["--numstat",From,To,"--"]),
    Counts = [binary:split(Line,<<"\t">>,[global]) || Line <- binary:split(Stats,<<"\n">>,[global])],
    require([P || [_,_,P] <- Counts] =:= Paths andalso
            lists:all(fun([A,D,_]) -> A =/= <<"-">> andalso D =/= <<"-">> end,Counts) andalso
            lists:sum([binary_to_integer(A)+binary_to_integer(D) || [A,D,_] <- Counts]) =< 400,
            "Large or binary patch requires review."),
    Paths.

regular([]) -> true;
regular([<<":100644 100644 ",_/binary>>, _|T]) -> regular(T);
regular([<<":000000 100644 ",_/binary>>, _|T]) -> regular(T);
regular(_) -> false.

allowed(<<"apps/",Rest/binary>>) ->
    [App,Path] = binary:split(Rest,<<"/">>),
    Parts = binary:replace(string:lowercase(Rest),<<"/">>,<<"_">>,[global]),
    match(App,<<"^[a-z][a-z0-9_]{0,127}\\z">>) andalso
    not match(<<"_",Parts/binary,"_">>,
        <<"workbench|worker|erm_work|codex|pilot|auth|cred|secret|pass|wallet|_sign|crypto|cipher|hash|"
          "token|key|trust|tls|cert|payment|invoice|bitcoin|lightning|cashu|l402|aens|security|"
          "login|unlock|permission|sudo|ssh|admin|_dm_|verif|test|eunit|suite|build|release|"
          "deploy|install|migrat|sandbox|policy|runner|exec|shell|_cmd|_cli|_port|privilege|"
          "node_|_node|seed|backup|bunker|nostr|billing|withdraw|deposit|funds|balance|"
          "chain|aeternity|_ln_|_btc|_ae_|pqc|_aes|_rsa|_ecc|_ecd|_nif|_agent|_config|_remote|"
          "_dbus|_rpc|_network|_license|_session|_service|_otp|_sudo|_http|_server|_socket">>) andalso
    (match(Path,<<"^(README[.](md|txt|rst)|docs?/([a-zA-Z0-9_-]+/)*[a-zA-Z0-9_-]+[.](md|txt|rst))\\z">>)
     orelse match(Path,<<"^src/",App/binary,"(_[a-z0-9]+)*_(ui|view|layout|theme|labels|icons|style|format|strings)[.]erl\\z">>)
     orelse (lists:member(App,[<<"demo">>,<<"example">>,<<"sample">>]) andalso
             Path =:= <<"src/",App/binary,".erl">>)).

-spec run(binary(),map(),binary(),accept | queue | merge,fun(() -> boolean())) ->
    ok | busy | {error,binary()}.
run(Repo,I,Main,Action,Guard) ->
    try
        _ = erm_work_trust:observe(Repo),
        With = fun(F) -> erm_work_store:with(Repo,true,F) end,
        Execute = fun() -> With(fun(S) -> locked(S,I,Main,Action,Guard) end) end,
        case Action of
            merge -> erm_work_auto:with_verifier(With,Execute);
            accept -> Execute();
            queue -> Execute()
        end
    catch
        throw:{work_error,<<"Automatic verification active.",_/binary>>} -> busy;
        throw:{work_error,<<"Workbench is busy.",_/binary>>} -> busy;
        throw:{work_error,<<"Close this item's Codex chat",_/binary>>} -> busy;
        throw:{work_error,Why} -> {error,Why};
        throw:{work_cancelled,_} -> {error,<<"Pilot paused. Inspect work history before resuming.">>};
        _:_ -> {error,<<"Pilot action interrupted. Check the ledger and Git history.">>}
    end.

locked(S=#{repo:=Repo,home:=Home},I,Main,Action,Guard) ->
    require(Guard() =:= true andalso maps:get(main,S) =:= Main,
            "Pilot lease or target main changed."),
    validate(S,I),
    Cmd = atom_to_binary(Action),
    Row = erm_work_info:enrich(S,I),
    require(lists:member(Cmd,maps:get(<<"actions">>,Row)) andalso
            (Action =/= merge orelse maps:get(<<"status_label">>,Row) =:= <<"Ready to merge">>),
            "This action is no longer available."),
    Gate = fun(Target) ->
        trusted(Repo,Home),
        journal(S,I),
        Pinned = case Action of merge -> maps:get(<<"preview">>,I); _ -> maps:get(<<"candidate">>,I) end,
        require(tree(Repo,Target) =:= tree(Repo,Pinned) andalso oid(Repo,<<"refs/heads/main">>) =:= Main,
                "Pilot inputs changed before publication."),
        require(Guard() =:= true,"Pilot lease revoked before publication.")
    end,
    Run = fun() ->
        erm_work_os:with_cancel(fun() -> try Guard() =/= true catch _:_ -> true end end,fun() ->
            erm_work_os:checkpoint(),
            case Action of queue -> Gate(maps:get(<<"candidate">>,I)); _ -> ok end,
            erm_work_flow:action(Cmd,S,I,#{<<"--profile">>=><<"eunit">>,pilot_gate=>Gate},#{}),
            ok
        end)
    end,
    %% with_preview already owns the Codex lease for reviewed integrations.
    case is_map(maps:get(<<"resolution">>,I,null)) andalso Action =/= queue of
        true -> Run();
        false -> erm_codex_store:with_idle(erm_codex_store:binding(S,I),fun(_) -> Run() end)
    end.

tree(Repo,Commit) -> git(Repo,["rev-parse",<<Commit/binary,"^{tree}">>]).
