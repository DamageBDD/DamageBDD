-module(erm_work_release_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_git,[git/2,oid/2]).

release_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun(C) -> ?_test(pass(C)) end,
        fun(C) -> ?_test(failure(C)) end,
        fun(C) -> ?_test(old_failure(C)) end,
        fun(C) -> ?_test(stale_start(C)) end,
        fun(C) -> ?_test(stale_finish(C)) end,
        fun(C) -> ?_test(atomic_tag(C)) end,
        fun(C) -> ?_test(cancel(C)) end,
        fun(C) -> ?_test(manual_tag(C)) end,
        fun(C) -> ?_test(dirty_checkout(C)) end
    ]}.

setup() ->
    Repo = <<"/tmp/erm-release-test-", (erm_work_os:key())/binary>>,
    ok = file:make_dir(Repo),
    ok = file:change_mode(Repo, 8#700),
    git(Repo,["init","-q","-b","main"]),
    git(Repo,["config","user.name","Release test"]),
    git(Repo,["config","user.email","release@example.invalid"]),
    git(Repo,["commit","-qm","Initial","--allow-empty"]),
    Head = oid(Repo,<<"refs/heads/main">>),
    With = fun(F) -> erm_work_store:with(Repo,false,F) end,
    {Repo,Head,With}.

cleanup({Repo,_,_}) -> file:del_dir_r(Repo).
ref(Head) -> <<"refs/tags/erm-verified-",Head/binary>>.
status(With) -> With(fun erm_work_release:status/1).
result(With) -> maps:get(<<"result">>,status(With)).
fake(Repo,Head) -> fun(R,C,Log) ->
    ?assertEqual({Repo,Head},{R,C}),
    ok = file:write_file(Log,<<"Regression passed">>,[exclusive]),
    true
end.
pass({Repo,Head,With}) ->
    ?assertEqual(<<"unreleased">>,result(With)),
    ?assertMatch(#{<<"verifier_wall_ms">>:=1800000},status(With)),
    ?assertNot(maps:is_key(<<"wall_ms">>,status(With))),
    #{<<"commit">>:=Head,<<"result">>:=<<"released">>,<<"eunit_scope">>:=<<"umbrella">>,
      <<"policy">>:=<<"clean">>,<<"log">>:=Log} =
        erm_work_release:run(With,Head,fake(Repo,Head)),
    ?assert(filelib:is_regular(Log)),
    ?assertEqual(Head,oid(Repo,ref(Head))),
    ?assertEqual(Head,oid(Repo,<<"refs/heads/main">>)),
    ?assertEqual(<<"released">>,result(With)),
    ?assertMatch(#{<<"wall_ms">>:=1800000,<<"verifier_wall_ms">>:=1800000},status(With)),
    %% An explicit rerun on the same commit is safe and does not move the tag.
    #{<<"result">>:=<<"released">>} = erm_work_release:run(With,Head,fake(Repo,Head)),
    git(Repo,["commit","-qm","Next integration","--allow-empty"]),
    ?assertEqual(<<"unreleased">>,result(With)),
    ?assertEqual(Head,oid(Repo,ref(Head))).
old_failure({_,Head,With}) ->
    Old = #{<<"commit">>=>Head,<<"result">>=><<"failed">>,<<"log">>=><<"earlier.log">>},
    Report = With(fun(S) ->
        erm_work_release:status(erm_work_store:event(S,<<"repository-release">>,<<"release_failed">>,Old))
    end),
    ?assertMatch(#{<<"result">>:= <<"failed">>,<<"log">>:= <<"earlier.log">>,
                   <<"verifier_wall_ms">>:=1800000},Report),
    ?assertNot(maps:is_key(<<"wall_ms">>,Report)).
failure({Repo,Head,With}) ->
    ?assertThrow({work_error,_},erm_work_release:run(With,Head,fun(_,_,_) -> false end)),
    ?assertEqual(<<"failed">>,result(With)),
    ?assertEqual(<<>>,oid(Repo,ref(Head))),
    ?assertEqual(Head,oid(Repo,<<"refs/heads/main">>)).
stale_start({Repo,Head,With}) ->
    git(Repo,["commit","-qm","Moved","--allow-empty"]),
    ?assertThrow({work_error,_},erm_work_release:run(With,Head,
        fun(_,_,_) -> error(unexpected_verifier) end)),
    ?assertEqual(<<>>,oid(Repo,ref(Head))).
stale_finish({Repo,Head,With}) ->
    ?assertThrow({work_error,_},erm_work_release:run(With,Head,fun(_,_,_) ->
        git(Repo,["commit","-qm","Moved while testing","--allow-empty"]), true end)),
    ?assertEqual(<<>>,oid(Repo,ref(Head))),
    ?assertEqual(<<"unreleased">>,result(With)).
atomic_tag({Repo,Head,_}) ->
    git(Repo,["commit","-qm","Moved before publishing","--allow-empty"]),
    ?assertThrow({work_error,_},erm_work_git:release_tag(Repo,Head)),
    ?assertEqual(<<>>,oid(Repo,ref(Head))),
    Current = oid(Repo,<<"refs/heads/main">>),
    ok = erm_work_git:release_tag(Repo,Current),
    ?assertThrow({work_error,_},erm_work_git:release_tag(Repo,Current)),
    ?assertEqual(Current,oid(Repo,ref(Current))).

cancel({Repo,Head,With}) ->
    ?assertThrow({work_cancelled,<<"cancel">>},erm_work_release:run(With,Head,
        fun(_,_,_) -> throw({work_cancelled,<<"cancel">>}) end)),
    ?assertEqual(<<"cancelled">>,result(With)),
    ?assertEqual(<<>>,oid(Repo,ref(Head))).
manual_tag({Repo,Head,With}) ->
    git(Repo,["update-ref",ref(Head),Head]),
    ?assertEqual(<<"tag_without_receipt">>,result(With)),
    ?assertThrow({work_error,_},erm_work_release:run(With,Head,
        fun(_,_,_) -> error(unexpected_verifier) end)),
    ?assertEqual(Head,oid(Repo,ref(Head))).
dirty_checkout({Repo,Head,With}) ->
    ok = file:write_file(filename:join(Repo,<<"dirty">>),<<"keep">>),
    ?assertThrow({work_error,_},erm_work_release:run(With,Head,
        fun(_,_,_) -> error(unexpected_verifier) end)),
    ?assertEqual(<<>>,oid(Repo,ref(Head))).
