-module(erm_work_scope_diagnostics_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").
-import(erm_work_git,[git/2,oid/2]).

%% Legacy records can contain a failed verification without ever having
%% been submitted by Codex. Rendering one must not break the whole list.
legacy_guidance_test() ->
    tmp(fun(Repo) ->
        git(Repo,["init","-qb","main"]),
        git(Repo,["-c","user.name=Fixture","-c","user.email=test@example.invalid",
                  "-c","commit.gpgsign=false","commit","--allow-empty","-qm","base"]),
        Base = oid(Repo,<<"HEAD">>),
        Id = erm_work_os:key(),
        Path = filename:join(Repo,<<"worktree">>),
        git(Repo,["worktree","add","-qb","erm/test",Path,Base]),
        Item = #{<<"id">>=>Id,<<"title">>=><<"legacy">>,<<"base">>=>Base,<<"candidate">>=>Base,
                 <<"path">>=>Path,<<"branch">>=><<"erm/test">>,<<"state">>=><<"review">>},
        Events = [#{<<"item">>=>Id,<<"seq">>=>N,<<"action">>=>Action,<<"detail">>=>Detail}
                  || {N,Action,Detail} <- [{1,<<"verification">>,<<"{\"log\":\"failure.log\"}">>},
                                            {2,<<"verify_failed">>,<<"{}">>},{3,<<"renamed">>,<<"{}">>}]],
        Store = #{repo=>Repo,home=>filename:join(erm_work_git:common(Repo),<<"erm-work">>),
                  main=>Base,events=>Events,exports=>[],inbox=>[],learning=>[]},
        #{<<"actions">>:=Actions,<<"detail">>:=<<"failure.log">>,
          <<"status_label">>:=<<"Verification failed">>} = erm_work_info:enrich(Store,Item),
        ?assert(lists:member(<<"log">>,Actions)),
        ?assert(lists:member(<<"review">>,Actions)),
        ?assertNot(lists:member(<<"scope">>,Actions)),
        ?assertNot(lists:member(<<"report">>,Actions)),
        Scoped = Item#{<<"scope">>=><<"apps/erm">>,<<"token">>=>erm_work_os:key()},
        lists:foreach(fun(Boundary) ->
            Event = #{<<"item">>=>Id,<<"seq">>=>4,<<"action">>=>Boundary,<<"detail">>=><<"{}">>},
            Fresh = erm_work_info:enrich(Store#{events:=Events++[Event]},Scoped),
            ?assertEqual(<<"Ready for review">>,maps:get(<<"status_label">>,Fresh)),
            ?assertEqual(<<>>,maps:get(<<"detail">>,Fresh)),
            ?assertNot(lists:member(<<"report">>,maps:get(<<"actions">>,Fresh)))
        end,[<<"prepared">>,<<"scope_expanded">>]),
        Rows = erm_work_info:enrich_all(Store,[Scoped#{<<"state">>=>State} ||
                        State <- [<<"review">>,<<"checked">>,<<"verified">>]]),
        [?assertNot(lists:member(<<"scope">>,A)) || #{<<"actions">>:=A} <- Rows]
    end).

codex_binding_test() ->
    Token = erm_work_os:key(),
    Hash = erm_work_os:digest(<<"patch">>),
    Item = #{<<"token">>=>Token,<<"patch">>=>Hash},
    Store = #{inbox=>[#{<<"token">>=>Token,<<"digest">>=>Hash,<<"source">>=><<"codex">>}]},
    ?assert(erm_work_inbox:codex_bound(Store,Item)),
    ?assertNot(erm_work_inbox:codex_bound(Store,maps:remove(<<"token">>,Item))),
    ?assertNot(erm_work_inbox:codex_bound(Store,maps:remove(<<"patch">>,Item))),
    ?assertNot(erm_work_inbox:codex_bound(#{},Item)),
    ?assertNot(erm_work_inbox:codex_bound(#{inbox=>[#{<<"source">>=><<"codex">>,
        <<"token">>=>null,<<"digest">>=>null}]},#{<<"token">>=>null,<<"patch">>=>null})),
    ?assertNot(erm_work_inbox:codex_bound(Store,Item#{<<"token">>=>erm_work_os:key()})).

fail_fast_report_test() ->
    Raw = iolist_to_binary(["Warning: undefined earlier\n",
          "ERM FAIL FAST: test {erm_work_info_tests,guidance_test,0} (undefined); 800 tests passed before failure.\n",
          "Reason: {error,function_clause, [{erm_work_inbox,from_codex,\n",
          lists:duplicate(20,"  a long argument list\n"),
          "password=do-not-report\n",
          "{erm_work_info,guidance,2,[{file,\"erm_work_info.erl\"},{line,196}]}\nRebar exit status 91.\n"]),
    Report = erm_work_info:report(#{<<"auto_error">>=><<"Candidate verification failed">>},Raw),
    ?assertNotEqual(nomatch,binary:match(Report,<<"guidance_test">>)),
    ?assertNotEqual(nomatch,binary:match(Report,<<"{line,196}">>)),
    ?assertEqual(nomatch,binary:match(Report,<<"do-not-report">>)),
    ?assert(byte_size(Report) =< 10240).

isolated_failure_report_test() ->
    Raw = iolist_to_binary(["Earlier unrelated test chatter\n",
          "ERM ISOLATED FAILURE: erm_dj_catalog_playback_tests (exit 1)\n",
          "  playback_test...*failed*\n**error:{assertEqual,[{line,123}]}\n",
          "password=must-not-escape\n",
          lists:duplicate(1400,"  stack frame\n"),
          "ERM FAIL FAST: test {erm_isolated_runner,collect,3}\n",
          "Reason: {isolated_suite_failed,1}\nRebar exit status 91.\n"]),
    Report = erm_work_info:report(#{},Raw),
    lists:foreach(fun(Text) -> ?assertNotEqual(nomatch,binary:match(Report,Text)) end,
        [<<"erm_dj_catalog_playback_tests">>,<<"playback_test...*failed*">>,
         <<"{line,123}">>,<<"[redacted]">>,<<"isolated_suite_failed">>,<<"Rebar exit status 91">>]),
    ?assertEqual(nomatch,binary:match(Report,<<"must-not-escape">>)),
    ?assertEqual(nomatch,binary:match(Report,<<"Earlier unrelated">>)),
    ?assert(byte_size(Report) =< 10240).

scope_validation_test() ->
    Scope = <<"apps/erm,apps/ecai">>,
    ?assert(erm_work_git:safe_path(<<"apps/erm/src/a.erl">>,Scope)),
    ?assert(erm_work_git:safe_path(<<"apps/ecai/src/b.erl">>,Scope)),
    ?assertNot(erm_work_git:safe_path(<<"apps/ecai_extra/a.erl">>,Scope)),
    ?assertNot(erm_work_git:safe_path(<<"apps/ecai/.env">>,Scope)),
    lists:foreach(fun(S) -> ?assertThrow({work_error,_},erm_work_git:scope_paths(S)) end,
        [<<"apps/erm,apps/erm">>,<<"apps/erm,../">>,<<"apps/erm,">>,<<"apps/*">>]).

private_failure_log_test() ->
    tmp(fun(Dir) ->
        Log = filename:join(Dir,<<"test.log">>),
        erm_work_info:ensure_failure_log(Log,<<"Cannot merge overlapping text changes to apps/erm/a.md">>),
        {ok,#file_info{mode=Mode}} = file:read_link_info(Log),
        ?assertEqual(0,Mode band 8#077),
        {ok,Original} = file:read_file(Log),
        ?assertNotEqual(nomatch,binary:match(Original,<<"Diagnostic only">>)),
        erm_work_info:ensure_failure_log(Log,<<"replacement">>),
        ?assertEqual({ok,Original},file:read_file(Log)),
        Link = filename:join(Dir,<<"link.log">>),
        ok = file:make_symlink(Log,Link),
        erm_work_info:ensure_failure_log(Link,<<"unsafe overwrite">>),
        ?assertEqual({ok,Original},file:read_file(Log))
    end).

journal_migration_test() ->
    tmp(fun(Home) ->
        New = erm_work_os:key(),
        B = #{home=>Home,id=><<"item">>,base=><<"base">>,token=>erm_work_os:key()},
        ?assertThrow({work_error,_},erm_codex_store:migrate(B#{token:=<<"../bad">>},fun(_)->error(unexpected) end)),
        D = (erm_codex_store:load(B))#{thread:=<<"thread-1">>,account:=<<"account-1">>,
            history:=[#{<<"text">>=><<"old message">>}]},
        D = erm_codex_store:save(B,D),
        ?assertEqual(committed,erm_codex_store:migrate(B,fun(Save)->ok = Save(New), committed end)),
        ?assertEqual(D,erm_codex_store:load(B)),
        ?assertEqual(D#{token:=New},erm_codex_store:load(B#{token:=New})),
        _ = erm_codex_store:save(B,D#{active:=true}),
        ?assertThrow({work_error,_},erm_codex_store:migrate(B,fun(_)->error(unexpected) end))
    end).

text_merge_test() ->
    tmp(fun(Repo) ->
        git(Repo,["init","-qb","main"]),
        git(Repo,["config","user.name","test"]),
        git(Repo,["config","user.email","test@example.invalid"]),
        Path = <<"apps/erm/doc/example.md">>,
        File = filename:join(Repo,Path),
        ok = filelib:ensure_dir(File),
        Commit = fun(B) ->
            ok = file:write_file(File,B),
            git(Repo,["add","--",Path]),
            git(Repo,["-c","commit.gpgsign=false","commit","-qm","fixture"]),
            oid(Repo,<<"HEAD">>)
        end,
        Base = Commit(<<"first\n2\n3\n4\n5\n6\n7\nlast\n">>),
        git(Repo,["switch","-qc","candidate"]),
        Candidate = Commit(<<"first\n2\n3\n4\n5\n6\n7\nincoming\n">>),
        git(Repo,["switch","-q","main"]),
        Main = Commit(<<"current\n2\n3\n4\n5\n6\n7\nlast\n">>),
        Merged = erm_work_git:merge_candidate(Repo,Main,Candidate,<<"apps/erm">>,<<"preview">>),
        ?assertEqual(<<"current\n2\n3\n4\n5\n6\n7\nincoming\n">>,
            erm_work_git:raw(Repo,["cat-file","blob",<<Merged/binary,":",Path/binary>>])),
        Conflict = Commit(<<"current\n2\n3\n4\n5\n6\n7\nconflict\n">>),
        ?assertThrow({work_error,_},erm_work_git:merge_candidate(Repo,Conflict,Candidate,<<"apps/erm">>,<<"preview">>)),
        Item = #{<<"auto_error">>=><<"Cannot merge overlapping text changes to ",Path/binary>>,
            <<"scope">>=><<"apps/erm">>,<<"base">>=>Base,<<"preview_main">>=>Conflict,<<"candidate">>=>Candidate},
        Context = erm_work_info:conflict_context(#{repo=>Repo},Item),
        ?assertNotEqual(nomatch,binary:match(Context,<<"incoming">>)),
        ?assertNotEqual(nomatch,binary:match(Context,<<"conflict">>)),
        ?assertEqual(Conflict,oid(Repo,<<"HEAD">>))
    end).

tmp(Fun) ->
    Dir = filename:join(<<"/tmp">>,<<"erm-scope-",(erm_work_os:key())/binary>>),
    ok = file:make_dir(Dir),
    try
        ok = file:change_mode(Dir,8#700),
        Fun(Dir)
    after file:del_dir_r(Dir) end.
