%% Native Workbench entry point shared by the release CLI and GTK worker.
-module(erm_work).
-export([main/0, main/1, request/1, perform/3, perform_scope/3, resolve_conflicts/4]).
-export([batch_plan/1, merge_ready/2]).
-include_lib("kernel/include/file.hrl").
-import(erm_work_os,[require/2]).

%% The release starts a dedicated VM with -run. Returning from --version
%% alone leaves that VM alive and the launcher waiting for an exit status.
main() ->
    ok = main(init:get_plain_arguments()),
    halt(0).

main(["--version"]) ->
    io:format("ERM Workbench (Erlang/OTP ~s) semantic merge v1 + Codex bridge v1 + ERM node worker v4 + ECAI build cache v1.1 + adaptive verifier pool v1 + fail-fast v1 + merge-first v1 + idempotent workflow v1~n",
              [erlang:system_info(otp_release)]);
main(Args) ->
    case run(Args) of
        {ok,Cmd,Options,Result} ->
            Output = case Cmd =:= <<"watch">> orelse maps:is_key(<<"--json">>,Options) of
                true -> json:encode(Result);
                false -> render(Result)
            end,
            io:put_chars([safe(Output),"\n"]),
            case failed(Cmd,Result) of
                true -> halt(1);
                false -> halt(0)
            end;
        {error,Why} ->
            io:put_chars(standard_error,["erm work: ",safe(Why),"\n"]),
            halt(2)
    end.

failed(<<"doctor">>,R) -> maps:get(<<"findings">>,R,[]) =/= [];
failed(<<"scan">>,R) -> held(R);
failed(<<"merge-ready">>,#{<<"merged">>:=_,<<"skipped">>:=Skipped}) -> Skipped =/= [];
failed(<<"verify">>,#{<<"scoped_verification">>:=Run}) ->
    maps:get(<<"result">>,Run) =/= <<"passed">>;
failed(_,_) -> false.

held(R) -> lists:any(fun(#{<<"status">>:=St}) -> St =:= <<"held">> end,maps:get(<<"replies">>,R,[])).

request(Args) ->
    case run(Args) of
        {ok,<<"verify">>,_,#{<<"scoped_verification">>:=#{<<"result">>:=Status}}=Result}
                when Status =/= <<"passed">> -> {error,iolist_to_binary(render(Result))};
        {ok,_,_,Result} -> {ok,Result};
        {error,_}=Error -> Error
    end.

run(Args) ->
    attempt(fun() ->
        Words = [unicode:characters_to_binary(A) || A <- Args],
        {Cmd,Arg,Opts} = parse(Words),
        {ok,Cmd,Opts,dispatch(Cmd,Arg,Opts)}
    end).

%% Use the CLI's trust, verifier and ledger locks. Never evaluate a hint
%% or use a title as the item selector.
perform(Repo, Action, #{<<"id">> := Id} = Row) ->
    attempt(fun() ->
        {Cmd,Flags} = case Action of
            <<"preview">> -> {<<"review">>, #{<<"--preview">> => true}};
            <<"followup">> -> {<<"repair">>, #{<<"--onto-main">> => true}};
            _ ->
                require(lists:member(Action, [<<"export">>, <<"prepare">>, <<"review">>,
                    <<"history">>, <<"log">>, <<"report">>, <<"abort">>, <<"retry">>, <<"verify">>, <<"accept">>,
                    <<"queue">>, <<"merge">>, <<"repair">>, <<"recover">>, <<"learned">>,
                    <<"conflicts">>, <<"discard_resolution">>, <<"chat_history">>]),
                    "Unknown Workbench action"),
                {Action,#{}}
        end,
        Opts = Flags#{<<"--repo">> => Repo, selection => {Action, Row}},
        {ok,dispatch(Cmd,Id,Opts)}
    end).

%% Reviewed source stays in memory. Never encode it as command arguments,
%% log output, a downloaded patch, or an instruction to the Codex thread.
resolve_conflicts(Repo, Row=#{<<"id">>:=Id}, Pin, Edits) ->
    attempt(fun() ->
        {ok,dispatch(<<"resolve_conflicts">>,Id,#{<<"--repo">>=>Repo,
            selection=>{<<"conflicts">>,Row}, resolution=>{Pin,Edits}})}
    end).

%% The immutable confirmation is shared by the CLI and GTK. A bare
%% merge-ready only reports the plan, even if there is a single candidate.
batch_plan(Repo) ->
    request(["--repo",Repo,"merge-ready"]).

merge_ready(Repo,Pin) when is_binary(Pin), byte_size(Pin) =:= 64 ->
    request(["--repo",Repo,"merge-ready","--confirm",Pin]);
merge_ready(_,_) -> {error,<<"Invalid merge confirmation.">>}.

perform_scope(Repo,Row=#{<<"id">>:=Id},Scope) ->
    attempt(fun() ->
        {ok,dispatch(<<"scope">>,Id,#{<<"--repo">>=>Repo,<<"--scope">>=>Scope,
            selection=>{<<"scope">>,Row}})}
    end).

attempt(Fun) ->
    try Fun()
    catch
        throw:{work_cancelled,_}=Stop -> throw(Stop);
        throw:{work_error,Why} -> {error,iolist_to_binary(Why)};
        error:{badmatch,{error,Reason}} when is_atom(Reason) ->
            {error,iolist_to_binary(["Operation failed (",file:format_error(Reason),")"])};
        Class:_:Stack ->
            %% A stack trace can contain patch bytes and private descriptions.
            [{Module,Function,_,Location}|_] = Stack,
            {error,iolist_to_binary(io_lib:format("Workbench ~p in ~p:~p, line ~p. Check status before retrying.",
                [Class,Module,Function,proplists:get_value(line,Location,0)]))}
    end.

help() ->
    <<"Usage: erm work [--repo PATH] COMMAND [ITEM] [--json]\n"
      "  repos | trust [PATH] | forget PATH\n"
      "  status | doctor | next | find QUERY | hint [ITEM] | history [ITEM] | path [ITEM]\n"
      "  new REQUEST [--app NAME | --scope apps/NAME] [--security REF] [--export]\n"
      "  session REQUEST [--app NAME | --scope apps/NAME] [--request-id KEY]   Create/resume a ChatGPT snapshot\n"
      "  scope ITEM --scope apps/NAME,apps/OTHER   Expand an inactive snapshot, retaining Codex history\n"
      "  codex ITEM [--message TEXT] [--revise] [--diagnostics]   Send a turn to Codex\n"
      "  codex ITEM --history    Read recorded messages without contacting Codex\n"
      "  scan    Match downloaded patches to work items and queue verification\n"
      "  watch [--once] [--profile check|compile|eunit]    Observe the ERM node worker\n"
      "    --once prints one snapshot. --profile checks the active profile. Ctrl+C detaches.\n"
      "  worker start [--profile check|compile|eunit] | worker status | worker stop\n"
      "  worker pool --workers N --schedulers N [--mode fail_fast|collect_all] [--strategy candidate_first|merge_first] [--lock-timeout-ms MS]   Set verifier policy\n"
      "  pilot    Observer plan, saved prompts and mode confirmation pins\n"
      "  pilot-add PROMPT --scope apps/NAME [--request-id KEY] [--after JOB]\n"
      "  pilot-mode observer | pilot-mode assisted|automatic|autonomous --confirm PIN\n"
      "  pilot-detail JOB | pilot-hold JOB | pilot-resume JOB | pilot-detach JOB\n"
      "  rename [ITEM] --title TEXT | abandon [ITEM] --reason TEXT | checkpoint [ITEM]\n"
      "  export [ITEM] | inbox | import PATCH [--to ITEM] | associate PATCH --to ITEM\n"
      "  dismiss DIGEST --reason TEXT | prepare [ITEM] | review [ITEM] [--preview]\n"
      "  retry [ITEM]    Requeue an existing candidate for automatic verification\n"
      "  retry-eligible  Retry unaccepted candidates checked against an older main\n"
      "  resume ITEM [--patch FILE]    Finish preparation and queue an unattempted candidate\n"
      "  abort ITEM      Stop queued or running automatic verification for this item\n"
      "  repair [ITEM] [--onto-main]\n"
      "  repair ITEM --patch FILE --expect-candidate SHA   Replace in review, preserving Codex history\n"
      "  deps [--fetch]    Stage trusted main dependencies. Only --fetch can download.\n"
      "  deps --warm [--profile eunit|compile] [--fetch]\n"
      "    Compile prepared dependencies offline for one profile (default eunit).\n"
      "    Add --fetch to refresh trusted main sources before compiling.\n"
      "  verify [ITEM] [--profile check|compile|eunit] [--module MOD[,MOD...]]\n"
      "    EUnit verifies the affected app, including at merge. Full regression moved to release.\n"
      "    --module runs scoped EUnit only. It leaves acceptance and integration unchanged.\n"
      "  accept [ITEM] | queue [ITEM]\n"
      "  merge [ITEM] [--profile compile|eunit] | recover [ITEM] | retire [ITEM]\n"
      "  merge-ready [--confirm PIN]   Plan queued approvals or run the pinned plan with EUnit\n"
      "  release COMMIT    Clean full regression of pinned main, then local verified tag\n"
      "  release-status    Show current main's release receipt\n"
      "  learning | learned [ITEM] [--receipt REF] | deployed [ITEM] --receipt REF\n"
      "  security | claim FINDING\n"
      "ITEM is an exact request, title, branch or ID. Builds default to offline EUnit.">>.

parse([]) -> parse([<<"status">>]);
parse([<<"--repo">>,Path,Cmd|Rest]) ->
    {Action,Arg,Opts} = parse_command(Cmd,Rest),
    require(not lists:member(Action,[<<"trust">>,<<"forget">>,<<"repos">>]),
            "Pass the checkout path directly to trust or forget"),
    {Action,Arg,Opts#{<<"--repo">>=>Path}};
parse([Text]) ->
    case {Text,binary:match(Text,<<" ">>)} of
        {<<"-",_/binary>>,_} -> parse_command(Text,[]);
        {_,nomatch} -> parse_command(Text,[]);
        _ ->
            case string:casefold(Text) of
                <<"continue ",_/binary>> -> {<<"find">>,Text,#{}};
                <<"resume ",_/binary>> -> {<<"find">>,Text,#{}};
                _ -> {<<"new">>,Text,#{}}
            end
    end;
parse([Cmd|Rest]) -> parse_command(Cmd,Rest).

spec(Cmd) ->
    case Cmd of
        <<"new">> -> {required,["--app","--scope","--security","--export","--request-id"],[]};
        <<"scope">> -> {required,[],["--scope"]};
        <<"session">> -> {required,["--app","--scope","--security","--request-id"],[]};
        <<"codex">> -> {required,["--message","--revise","--diagnostics","--history"],[]};
        <<"scan">> -> {none,[],[]};
        <<"watch">> -> {none,["--once","--profile"],[]};
        <<"worker">> -> {required,["--profile","--workers","--schedulers","--mode","--strategy","--lock-timeout-ms"],[]};
        <<"pilot">> -> {none,[],[]};
        <<"pilot-add">> -> {required,["--request-id","--after"],["--scope"]};
        <<"pilot-mode">> -> {required,["--confirm"],[]};
        <<"pilot-detail">> -> {required,[],[]};
        <<"pilot-detach">> -> {required,[],[]};
        <<"pilot-hold">> -> {required,[],[]};
        <<"pilot-resume">> -> {required,[],[]};
        <<"import">> -> {required,["--to"],[]};
        <<"associate">> -> {required,[],["--to"]};
        <<"dismiss">> -> {required,[],["--reason"]};
        <<"abandon">> -> {optional,[],["--reason"]};
        <<"rename">> -> {optional,[],["--title"]};
        <<"repair">> -> {optional,["--onto-main","--patch","--expect-candidate"],[]};
        <<"deps">> -> {none,["--fetch","--warm","--profile"],[]};
        <<"learned">> -> {optional,["--receipt"],[]};
        <<"deployed">> -> {optional,[],["--receipt"]};
        <<"review">> -> {optional,["--preview"],[]};
        <<"retry">> -> {optional,[],[]};
        <<"resume">> -> {required,["--patch"],[]};
        <<"abort">> -> {required,[],[]};
        <<"verify">> -> {optional,["--profile","--module","--full"],[]};
        <<"merge">> -> {optional,["--profile"],[]};
        <<"merge-ready">> -> {none,["--confirm"],[]};
        <<"release">> -> {required,[],[]};
        <<"release-status">> -> {none,[],[]};
        _ ->
            Groups = [{none,<<"status repos next doctor inbox learning security retry-eligible">>},
                      {required,<<"forget find claim">>},
                      {optional,<<"trust export checkpoint prepare review accept queue recover history retire path hint">>}],
            case [Kind || {Kind,Words} <- Groups, lists:member(Cmd,binary:split(Words,<<" ">>,[global]))] of
                [Kind] -> {Kind,[],[]};
                [] -> require(false,["Unknown command ",Cmd,". Run erm work --help."])
            end
    end.

parse_command(Cmd,Rest) ->
    case lists:any(fun(X) -> X =:= <<"-h">> orelse X =:= <<"--help">> end,[Cmd|Rest]) of
        true -> {<<"help">>,null,#{}};
        false ->
            {Pos,Flags,Required} = spec(Cmd),
            Allowed = [list_to_binary(F) || F <- ["--json"|Flags++Required]],
            {Arg,Opts} = options(Rest,Allowed,null,#{}),
            require((Pos =/= required orelse Arg =/= null) andalso (Pos =/= none orelse Arg =:= null),
                    ["Wrong arguments for ",Cmd,". Run erm work --help."]),
            lists:foreach(fun(K) -> require(maps:is_key(list_to_binary(K),Opts),["Missing ",K]) end,Required),
            require(not (maps:is_key(<<"--scope">>,Opts) andalso maps:is_key(<<"--app">>,Opts)),
                    "Choose either --app or --scope"),
            require(Cmd =/= <<"deps">> orelse not maps:is_key(<<"--profile">>,Opts)
                    orelse maps:is_key(<<"--warm">>,Opts), "deps --profile requires --warm"),
            Profile = maps:get(<<"--profile">>,Opts,<<"eunit">>),
            require(Profile =:= <<"compile">> orelse Profile =:= <<"eunit">> orelse
                    ((lists:member(Cmd,[<<"verify">>,<<"watch">>,<<"worker">>])) andalso Profile =:= <<"check">>),"Invalid verification profile"),
            require(not maps:is_key(<<"--module">>,Opts) orelse Profile =:= <<"eunit">>,
                    "--module requires the eunit profile"),
            require(not maps:is_key(<<"--full">>,Opts),
                    "Full regression moved to: erm work release COMMIT"),
            case Cmd =:= <<"repair">> andalso (maps:is_key(<<"--patch">>,Opts) orelse
                                              maps:is_key(<<"--expect-candidate">>,Opts)) of
                true -> require(Arg =/= null andalso maps:is_key(<<"--patch">>,Opts) andalso
                                maps:is_key(<<"--expect-candidate">>,Opts) andalso
                                not maps:is_key(<<"--onto-main">>,Opts),
                                "Use repair ITEM --patch FILE --expect-candidate SHA");
                false -> ok
            end,
            {Cmd,Arg,Opts}
    end.

options([],_,Arg,Opts) -> {Arg,Opts};
options([<<"--">>,Value],_,null,Opts) -> {Value,Opts};
options([<<"-",_/binary>>=Word|Rest],Allowed,Arg,Opts) ->
    [Name|Inline] = binary:split(Word,<<"=">>),
    require(lists:member(Name,Allowed) andalso not maps:is_key(Name,Opts),
            ["Unexpected or repeated option ",Name]),
    case lists:member(Name,[<<"--once">>,<<"--preview">>,<<"--fetch">>,<<"--json">>,<<"--export">>,<<"--onto-main">>,
                            <<"--revise">>,<<"--diagnostics">>,<<"--history">>,<<"--warm">>,<<"--full">>]) of
        true ->
            require(Inline =:= [],["Unexpected value for ",Name]),
            options(Rest,Allowed,Arg,Opts#{Name=>true});
        false ->
            case Inline ++ Rest of
                [<<"--",_/binary>>|_] -> require(false,["Missing value for ",Name]);
                [V|Tail] ->
                    require(string:trim(V) =/= <<>>,["Empty value for ",Name]),
                    options(Tail,Allowed,Arg,Opts#{Name=>V});
                _ -> require(false,["Missing value for ",Name])
            end
    end;
options([Arg|Rest],Allowed,null,Opts) -> options(Rest,Allowed,Arg,Opts);
options(_,_,_,_) -> require(false,"Too many arguments").

cwd() ->
    {ok,Cwd} = file:get_cwd(),
    unicode:characters_to_binary(Cwd).

dispatch(<<"help">>,_,_) -> #{<<"help">>=>help()};
dispatch(<<"repos">>,_,_) -> #{<<"repos">>=>erm_work_trust:list_repos()};
dispatch(<<"trust">>,Path,_) ->
    Entry = erm_work_trust:remember(case Path of null -> cwd(); _ -> Path end),
    #{<<"trusted">>=>maps:get(<<"path">>,Entry),<<"repos">>=>erm_work_trust:list_repos()};
dispatch(<<"forget">>,Path,_) ->
    ok = erm_work_trust:forget(Path),
    #{<<"forgotten">>=>Path,<<"repos">>=>erm_work_trust:list_repos()};
dispatch(<<"codex">>,Selector,Opts) ->
    erm_codex_session:cli(maps:get(<<"--repo">>,Opts,cwd()),Selector,Opts);
dispatch(<<"worker">>,<<"pool">>,Opts) ->
    require(maps:is_key(<<"--workers">>,Opts) andalso maps:is_key(<<"--schedulers">>,Opts)
            andalso not maps:is_key(<<"--profile">>,Opts),"Use worker pool --workers N --schedulers N"),
    Workers=pool_integer(maps:get(<<"--workers">>,Opts)),
    Schedulers=pool_integer(maps:get(<<"--schedulers">>,Opts)),
    erm_work_pool:configure(maps:get(<<"--repo">>,Opts,cwd()),Workers,Schedulers,
                            maps:get(<<"--mode">>,Opts,undefined),
                            maps:get(<<"--strategy">>,Opts,undefined),
                            case maps:find(<<"--lock-timeout-ms">>,Opts) of {ok,T}->pool_integer(T); error->undefined end);
dispatch(<<"worker">>,Action,Opts) ->
    require(not maps:is_key(<<"--workers">>,Opts) andalso not maps:is_key(<<"--schedulers">>,Opts)
            andalso not maps:is_key(<<"--mode">>,Opts)
            andalso not maps:is_key(<<"--strategy">>,Opts)
            andalso not maps:is_key(<<"--lock-timeout-ms">>,Opts),
            "Pool options require worker pool"),
    erm_work_worker:command(maps:get(<<"--repo">>,Opts,cwd()),Action,
                            maps:get(<<"--profile">>,Opts,undefined));
dispatch(<<"pilot",_/binary>>=Cmd,Arg,Opts) ->
    erm_work_pilot:command(maps:get(<<"--repo">>,Opts,cwd()),Cmd,Arg,Opts);
dispatch(<<"scan">>,_,Opts) ->
    erm_work_auto:scan(maps:get(<<"--repo">>,Opts,cwd()));
dispatch(<<"watch">>,_,Opts) ->
    Root = maps:get(<<"--repo">>,Opts,cwd()),
    Profile = maps:get(<<"--profile">>,Opts,undefined),
    case maps:is_key(<<"--once">>,Opts) of
        true -> erm_work_worker:once(Root,Profile);
        false -> erm_work_worker:watch(Root,Profile)
    end;
dispatch(Cmd,Arg,Opts) ->
    {Root,Via} = case maps:find(<<"--repo">>,Opts) of
        {ok,P} -> {erm_work_trust:validate(P),true};
        error -> {cwd(),false}
    end,
    WithStore = fun(F) -> erm_work_store:with(Root,Via,F) end,
    Execute = fun() ->
        WithStore(fun(S) -> execute(Cmd,Arg,Opts,S,erm_work_info:snapshot()) end)
    end,
    case Cmd of
        C when C =:= <<"session">>; C =:= <<"new">>, is_map_key(<<"--request-id">>,Opts) ->
            Scope = maps:get(<<"--scope">>,Opts,<<"apps/",(maps:get(<<"--app">>,Opts,<<"erm">>))/binary>>),
            Want = C =:= <<"session">> orelse maps:is_key(<<"--export">>,Opts),
            Key = maps:get(<<"--request-id">>,Opts,erm_work_os:key()),
            Kind = case Want of true -> <<"session">>; false -> <<"new">> end,
            erm_work_flow:keyed(Root,WithStore,Kind,Arg,Scope,maps:get(<<"--security">>,Opts,null),Key,Want);
        <<"resume">> ->
            Patch = case maps:get(<<"--patch">>,Opts,null) of
                null -> null;
                File -> filename:absname(File,maps:get(<<"--repo">>,Opts,cwd()))
            end,
            erm_work_flow:resume(WithStore,Arg,Patch);
        <<"deps">> ->
            Repo = erm_work_git:git(Root,["rev-parse","--show-toplevel"]),
            Fetch = maps:get(<<"--fetch">>,Opts,false),
            case maps:is_key(<<"--warm">>,Opts) of
                false -> erm_work_deps:prepare(Repo,Fetch);
                true ->
                    require(os:getenv("ERM_WORK_DEPS","") =:= "",
                            "Unset ERM_WORK_DEPS before warming dependencies."),
                    case Fetch of
                        true -> erm_work_deps:prepare(Repo,true);
                        false -> ok
                    end,
                    erm_work_build_cache:warm(Repo,maps:get(<<"--profile">>,Opts,<<"eunit">>))
            end;
        <<"merge-ready">> ->
            _ = erm_work_trust:observe(Root),
            case maps:find(<<"--confirm">>,Opts) of
                error -> WithStore(fun erm_work_batch:plan/1);
                {ok,Pin} -> erm_work_auto:with_verifier(WithStore,fun() ->
                    erm_work_batch:run(WithStore,Pin)
                end)
            end;
        <<"release">> -> erm_work_release:run(WithStore,Arg);
        <<"release-status">> -> WithStore(fun erm_work_release:status/1);
        <<"verify">> when is_map_key(<<"--module">>,Opts) ->
            erm_work_flow:verify_modules(WithStore,Arg,maps:get(<<"--module">>,Opts));
        C when C =:= <<"verify">>; C =:= <<"merge">>; C =:= <<"scope">>;
               C =:= <<"resolve_conflicts">>; C =:= <<"discard_resolution">> ->
            erm_work_auto:with_verifier(WithStore,Execute);
        _ -> Execute()
    end.

pool_integer(Value) ->
    try binary_to_integer(Value)
    catch _:_ -> throw({work_error,<<"Pool limits must be integers">>}) end.

%% Read a bounded tail of the current ledger's private verifier log.
%% Never take the path from a widget or a diagnostic.
verification_log(#{home := Home}, #{<<"detail">> := Path}=Item) ->
    require(filename:dirname(Path) =:= Home andalso
            re:run(filename:basename(Path), <<"^[a-f0-9]{32}\\.log(?:\\.preview\\.log)?\\z">>,
                   [{capture,none}]) =:= match, "No local verification log"),
    Uid = erm_work_os:uid(),
    case file:read_link_info(Path) of
        {ok,#file_info{type=regular,links=1,uid=Uid,mode=Mode,inode=Ino,major_device=Dev}}
          when Mode band 8#077 =:= 0 ->
            {ok,F} = file:open(Path,[raw,read,binary]),
            try
                {ok,#file_info{type=regular,links=1,uid=Uid,mode=Mode,inode=Ino,major_device=Dev,size=N}} = file:read_file_info(F),
                Start = max(0,N - 262144),
                Prefix = case Start of 0 -> <<>>; _ -> <<"[Showing the last 256 KiB]\n">> end,
                case file:pread(F,Start,262144) of
                    eof -> #{<<"log_text">> => <<"The log is empty.">>};
                    {ok,B} -> #{<<"log_text">> => <<Prefix/binary,B/binary>>}
                end
            after file:close(F) end;
        {error,enoent} ->
            #{<<"log_text">> => iolist_to_binary(["Verifier output was not created or is missing.\n",
                erm_work_info:failure_summary(Item)])};
        _ -> require(false,"Verification log not private or inaccessible")
    end.

%% Re-read both the ledger item and the Git target while holding the
%% repository lock. A stale click can never approve a newer submission.
execute(Cmd,Id,#{selection := {Action,Row}} = Opts,S,Data) ->
    Item = erm_work_store:resolve(S,Id),
    {Fresh, CanPlan} = erm_work_info:selection(S,Item),
    Identity = [<<"repository">>, <<"id">>, <<"token">>, <<"codex_token">>, <<"scope">>, <<"base">>, <<"patch">>, <<"candidate">>,
                <<"verification_order">>],
    %% A queued attempt can have been picked up since the last refresh.
    %% Never apply an old click to a subsequent retry or a reclaimed job.
    Keys = case {Action,maps:get(<<"state">>,Row,null),maps:get(<<"verification_order">>,Row,null)} of
        {<<"abort">>,<<"verification_queued">>,N} when is_integer(N) -> Identity;
        {<<"abort">>,_,_} -> [<<"updated">>,<<"state">>,<<"auto_job">>|Identity];
        _ -> [<<"updated">>,<<"state">>,<<"auto_job">>,<<"profile">>,<<"integration">>,<<"main_head">>|Identity]
    end,
    require(maps:with(Keys,Row) =:= maps:with(Keys,Fresh),
            "Work item or main changed. Review the refreshed selection and try again."),
    Actions = maps:get(<<"actions">>,Fresh),
    %% Planning and submission share the same guarded API. Reject old
    %% editor clicks advertising actions that the current row no longer has.
    Allowed = case Action of
        <<"conflicts">> -> CanPlan andalso maps:get(<<"actions">>,Row,null) =:= Actions;
        _ -> lists:member(Action,Actions)
    end,
    require(Allowed, "Action blocked. Check the refreshed status and next step."),
    erm_work_os:checkpoint(),
    case Action of
        <<"chat_history">> -> #{<<"chat_history">>=>erm_codex_store:transcript(S,Item)};
        <<"log">> -> verification_log(S,Fresh);
        <<"report">> ->
            Raw = case maps:get(<<"detail">>,Fresh,null) of
                P when is_binary(P), P =/= <<>> ->
                    try maps:get(<<"log_text">>,verification_log(S,Fresh))
                    catch throw:{work_error,_} -> <<"Private verification log unavailable.">> end;
                _ -> maps:get(<<"auto_error">>,Fresh,<<"Verification failed.">>)
            end,
            Context = erm_work_info:conflict_context(S,Fresh),
            Text = erm_work_info:report(Fresh,Raw),
            %% The context is already bounded and redacted by conflict_context.
            Report = case byte_size(Text)+byte_size(Context) =< 10240 of
                true -> <<Text/binary,Context/binary>>;
                false -> Text
            end,
            erm_work_os:checkpoint(),
            #{<<"report_text">>=>Report,<<"item">>=>erm_work_flow:report_target(S,Item,Fresh)};
        _ -> erm_work_flow:action(Cmd,S,Item,Opts,Data)
    end;
execute(Cmd,Arg,Opts,S=#{items:=Items,main:=Main},Data) ->
    erm_work_os:checkpoint(),
    case Cmd of
        C when C =:= <<"status">>; C =:= <<"doctor">>; C =:= <<"find">> ->
            Shown = case C of <<"find">> -> erm_work_info:rank(Arg,Items,Data); _ -> Items end,
            #{<<"items">>=>erm_work_info:enrich_all(S,Shown),<<"findings">>=>erm_work_store:findings(S),
              <<"inbox">>=>erm_work_store:inbox(S),<<"verification">>=>erm_work_auto:queue(S),
              <<"ecai">>=>erm_work_info:summary(Data,Main),
              <<"release">>=>erm_work_release:status(S)};
        <<"next">> ->
            Active = [I || I=#{<<"state">>:=State} <- Items, not lists:member(State,
                      [<<"retired">>,<<"completed">>,<<"abandoned">>,<<"superseded">>])],
            Sorted = lists:keysort(1,[{{St =:= <<"exported">>,Sec =:= null,St =/= <<"repair">>},I}
                      || I=#{<<"state">>:=St,<<"security">>:=Sec} <- Active]),
            Shown = erm_work_info:enrich_all(S,[I || {_,I} <- Sorted]),
            #{<<"attention">>=>erm_work_store:findings(S),<<"items">>=>Shown,
              <<"actions">>=>[<<Hint/binary," - ",Title/binary>> ||
                                #{<<"hint">>:=Hint,<<"title">>:=Title} <- Shown]};
        <<"retry-eligible">> -> element(2,erm_work_auto:retry_eligible(S));
        <<"inbox">> -> #{<<"inbox">>=>erm_work_store:inbox(S)};
        <<"security">> ->
            (maps:merge(#{<<"vulnerabilities">>=>[],<<"repairs">>=>[],<<"integration">>=>[]},
                maps:with([<<"vulnerabilities">>,<<"repairs">>,<<"integration">>],Data)))#{
                <<"ecai">>=>erm_work_info:summary(Data,Main),
                <<"tracked">>=>[T || #{<<"title">>:=T,<<"security">>:=Sec} <- Items, Sec =/= null]};
        <<"learning">> ->
            #{<<"main">>=>Main,<<"ecai">>=>erm_work_info:summary(Data,Main),
              <<"outbox">>=>erm_work_store:outbox(S)};
        <<"claim">> -> claim(S,Data,Arg);
        C when C =:= <<"new">>; C =:= <<"session">> ->
            Scope = maps:get(<<"--scope">>,Opts,<<"apps/",(maps:get(<<"--app">>,Opts,<<"erm">>))/binary>>),
            {S1,I} = erm_work_flow:create(S,Arg,Scope,Data,maps:get(<<"--security">>,Opts,null),null),
            {S2,Result} = case C =:= <<"session">> orelse maps:is_key(<<"--export">>,Opts) of
                true -> erm_work_flow:export(S1,I,false);
                false -> {S1,I}
            end,
            erm_work_info:enrich(S2,Result);
        <<"dismiss">> -> erm_work_inbox:dismiss(S,Arg,maps:get(<<"--reason">>,Opts));
        <<"import">> ->
            Base = maps:get(<<"--repo">>,Opts,cwd()),
            erm_work_inbox:import_patch(S,filename:absname(Arg,Base),maps:get(<<"--to">>,Opts,null));
        <<"repair">> when is_map_key(<<"--patch">>,Opts) ->
            Path = filename:absname(maps:get(<<"--patch">>,Opts),maps:get(<<"--repo">>,Opts,cwd())),
            erm_work_flow:action(Cmd,S,erm_work_store:resolve(S,Arg),Opts#{<<"--patch">>:=Path},Data);
        <<"associate">> -> erm_work_inbox:associate(S,Arg,maps:get(<<"--to">>,Opts));
        _ -> erm_work_flow:action(Cmd,S,erm_work_store:resolve(S,Arg),Opts,Data)
    end.

claim(#{main:=Main,items:=Items}=S,Data,Finding) ->
    require(maps:get(<<"current">>,erm_work_info:summary(Data,Main),false),"Need a current ECAI main snapshot"),
    Matches = [R || R=#{<<"module">>:=M,<<"id">>:=F} <- maps:get(<<"vulnerabilities">>,Data),
                    M =:= Finding orelse F =:= Finding],
    require(length(Matches) =:= 1,"Select an unambiguous finding from security"),
    [#{<<"app">>:=App,<<"id">>:=Id,<<"module">>:=Module}] = Matches,
    require(Id =:= Finding orelse not lists:member(<<"vulnerabilities:",App/binary>>,
            maps:get(<<"unavailable">>,Data,[])),"Partial feed. Use the full finding fingerprint"),
    require(Id =/= <<>> andalso not lists:any(fun(I) -> maps:get(<<"security">>,I) =:= Id end,Items),
            "Already tracked or missing identity"),
    element(2,erm_work_flow:create(S,<<"Review ",Module/binary," security finding">>,
                                   <<"apps/",App/binary>>,Data,Id,null)).

safe(Text) ->
    re:replace(iolist_to_binary(Text),<<"[\\x00-\\x08\\x0b-\\x1f\\x7f]">>,<<"?">>,[global,{return,binary}]).

render(#{<<"help">>:=Help}) -> Help;
render(#{<<"id">>:=Id,<<"state">>:=State,<<"scoped_verification">>:=Run}) ->
    #{<<"result">>:=Result,<<"commit">>:=Commit,<<"log">>:=Log,<<"modules">>:=Names} = Run,
    ["Scoped EUnit ",Result,"  ",Id,"  [",State,"]\nCandidate  ",Commit,
     "\nModules  ",lists:join(",",Names),"\nLog  ",Log,
     case maps:find(<<"reason">>,Run) of {ok,Reason} -> ["\n",Reason]; error -> [] end,
     "\nDiagnostic only. Full verification and integration are unchanged."];
render(#{<<"answer">>:=_,<<"text">>:=Text,<<"id">>:=Id}) -> [Id,"  ",Text];
render(#{<<"profile">>:=Profile,<<"key">>:=Key,<<"main">>:=Main,
         <<"beams">>:=Beams,<<"bytes">>:=Bytes,<<"elapsed_ms">>:=Elapsed,
         <<"gzip_beams">>:=Gzip,<<"skipped_beams">>:=Skipped,<<"first_skipped">>:=First}) ->
    ["ECAI dependency cache ready for ",Profile," in ",integer_to_binary(Elapsed)," ms.",
     "\nMain  ",Main,"\nKey  ",Key,"\nArtifacts  ",integer_to_binary(Beams),
     " BEAMs, ",integer_to_binary(Bytes)," bytes, ",integer_to_binary(Gzip)," gzip",
     case Skipped of
         0 -> [];
         _ -> ["\nSkipped  ",integer_to_binary(Skipped)," BEAM(s). First skipped ",First,
               ". Rebar will compile missing modules from source."]
     end];
render(#{<<"sources">>:=Path,<<"apps">>:=Apps,<<"digest">>:=Hash}) ->
    ["Offline resolution passed for ",integer_to_binary(map_size(Apps)),
     " dependencies.\nSources  ",Path,"\nSHA-256  ",Hash];
render(#{<<"diff">>:=Diff}) -> Diff;
render(#{<<"repos">>:=Repos}=R) ->
    Lines = [format_repo(E) || E <- Repos, maps:get(<<"path">>,E) =/= maps:get(<<"trusted">>,R,null)],
    Start = case R of
        #{<<"trusted">>:=P} -> [["Trusted ",P]];
        #{<<"forgotten">>:=P} -> [["Forgot ",P,". Repository and work preserved."]];
        _ -> []
    end,
    lines(Start ++ Lines,"No saved repositories. Run erm work trust in a trusted checkout.");
render(#{<<"actions">>:=Actions,<<"attention">>:=Alerts}) -> lines(Alerts++Actions,"No outstanding work.");
render(#{<<"items">>:=Items,<<"findings">>:=Alerts}) ->
    lines([[label(I),"  ",maps:get(<<"path">>,I)] || I <- Items] ++ [["! ",A] || A <- Alerts],
          "No matching work.");
render(#{<<"title">>:=_,<<"path">>:=P}=R) ->
    Extras = [[K,"  ",format(V)] || K <- [<<"id">>,<<"archive">>,<<"reply">>,<<"excluded">>,<<"changed">>,<<"log">>],
                                     {ok,V} <- [maps:find(K,R)]],
    Hints = [V || K <- [<<"hint">>,<<"detail">>,<<"command">>],{ok,V} <- [maps:find(K,R)],
                  V =/= <<>>,V =/= P,V =/= maps:get(<<"archive">>,R,null)],
    Scope = case R of
        #{<<"profile">>:= <<"eunit">>,<<"eunit_scope">>:=S} when is_binary(S) -> [["EUnit  ",S]];
        _ -> []
    end,
    lines([label(R),P]++Scope++Extras++Hints,"");
render(#{<<"path">>:=P}) -> P;
render(Result) -> json:format(Result).

format_repo(#{<<"path">>:=P,<<"available">>:=true}) -> P;
format_repo(#{<<"path">>:=P,<<"reason">>:=R}) -> [P,"  [",R,"]"].
format(V) when is_binary(V) -> V;
format(V) -> json:encode(V).
label(#{<<"title">>:=T,<<"state">>:=State,<<"status_label">>:=Label}) ->
    [T,"  [",State,"]  ",Label];
label(#{<<"title">>:=T,<<"state">>:=State}) -> [T,"  [",State,"]"].
lines([],Default) -> Default;
lines(Lines,_) -> lists:join("\n",Lines).
