%% Run real EUnit in a separate VM: the reporter must never halt this test
%% runner or a parallel Workbench verifier. No candidate code runs here.
-module(erm_work_fail_fast_tests).
-include_lib("eunit/include/eunit.hrl").

reporter_test_() -> {timeout,30,fun() ->
    fixture(fun(Root, BeamDir) ->
        Sequence = "{inorder,[fun()->error(first_failure) end,"
                   "fun()->timer:sleep(1200),file:write_file(\"later\",<<\"ran\">>) end]}",
        {91,Failure}=child(Root,BeamDir,fail_fast,Sequence),
        ?assertNotEqual(nomatch,binary:match(Failure,<<"ERM FAIL FAST">>)),
        ?assertNotEqual(nomatch,binary:match(Failure,<<"first_failure">>)),
        ?assertNot(filelib:is_regular(filename:join(Root,"later"))),
        {1,All}=child(Root,BeamDir,collect_all,Sequence),
        ?assertEqual(nomatch,binary:match(All,<<"ERM FAIL FAST">>)),
        ?assert(filelib:is_regular(filename:join(Root,"later"))),
        ok=file:delete(filename:join(Root,"later")),
        %% A successful top-level suite can intentionally test a failing
        %% nested suite. The environment injection must not leak into it.
        {0,Passed}=child(Root,BeamDir,fail_fast,
            "fun()->error=eunit:test(fun()->error(expected_nested_failure) end,[no_tty]),ok end"),
        ?assertEqual(nomatch,binary:match(Passed,<<"ERM FAIL FAST">>)),
        {91,Timeout}=child(Root,BeamDir,fail_fast,
            "{inorder,[{timeout,1,fun()->timer:sleep(4000) end},"
            "fun()->timer:sleep(1000),file:write_file(\"later\",<<>>) end]}"),
        ?assertNotEqual(nomatch,binary:match(Timeout,<<"cancelled">>)),
        ?assertNot(filelib:is_regular(filename:join(Root,"later"))),
        {91,Setup}=child(Root,BeamDir,fail_fast,
            "{setup,fun()->error(setup_failure) end,fun(_)->ok end,fun(_)->fun()->ok end end}"),
        ?assertNotEqual(nomatch,binary:match(Setup,<<"setup_failure">>))
    end)
end}.

%% Exercise the real Rebar provider as well as OTP's EUnit entry point.
%% The dependency-free fixture performs no network access.
rebar_provider_test_() ->
    case os:find_executable("rebar3") of
        false -> [];
        Rebar -> {timeout,45,fun() ->
            fixture(fun(Root,BeamDir) ->
                write(Root,"rebar.config",<<"{erl_opts,[debug_info]}.\n">>),
                write(Root,"src/guard_fixture.app.src",
                    <<"{application,guard_fixture,[{description,\"fixture\"},{vsn,\"0.1.0\"},"
                      "{applications,[kernel,stdlib]},{modules,[]}]}.\n">>),
                write(Root,"test/guard_fixture_tests.erl",
                    <<"-module(guard_fixture_tests).\n-include_lib(\"eunit/include/eunit.hrl\").\n"
                      "sequence_test_()->{inorder,[fun()->error(first_failure) end,"
                      "fun()->timer:sleep(1200),file:write_file(\"later\",<<>>) end]}.\n">>),
                Run=fun(Mode) -> erm_work_os:run(Rebar,["eunit"],#{
                    cwd=>Root,env=>[{"HOME",Root},{"REBAR_OFFLINE","1"}|env(BeamDir,Mode)],
                    timeout=>15000,max=>1 bsl 20}) end,
                {91,First}=Run(fail_fast),
                ?assertNotEqual(nomatch,binary:match(First,<<"ERM FAIL FAST">>)),
                ?assertNot(filelib:is_regular(filename:join(Root,"later"))),
                {1,_}=Run(collect_all),
                ?assert(filelib:is_regular(filename:join(Root,"later"))),
                ok=file:delete(filename:join(Root,"later")),
                write(Root,"src/broken.erl",<<"-module(broken).\nthis is invalid.\n">>),
                {Exit,CompileLog}=Run(fail_fast),
                ?assert(Exit=/=0 andalso Exit=/=91),
                ?assertEqual(nomatch,binary:match(CompileLog,<<"ERM FAIL FAST">>)),
                ?assertNot(filelib:is_regular(filename:join(Root,"later")))
            end)
        end}
    end.

guard_env_test() ->
    ?assertEqual([{"EUNIT",false}],erm_work_verify:guard_env("eunit","collect_all","+S 4:4")),
    ?assertEqual([{"EUNIT",false}],erm_work_verify:guard_env("compile","fail_fast","+S 4:4")),
    ?assertMatch([{"EUNIT","[{report,{erm_work_eunit_guard,[]}}]"},{"ERL_FLAGS","+S 4:4 -pa /erm-verifier-reporter"}],
        erm_work_verify:guard_env("eunit","fail_fast","+S 4:4")).

guard_mount_test() ->
    fixture(fun(Root,_) ->
        Args=["--"],
        ?assertEqual(Args,erm_work_verify:guard_mount(Args,Root,<<"eunit">>,<<"collect_all">>)),
        ?assertEqual(Args,erm_work_verify:guard_mount(Args,Root,<<"compile">>,<<"fail_fast">>)),
        ["--dir","/erm-verifier-reporter","--ro-bind",Reporter,
         "/erm-verifier-reporter/erm_work_eunit_guard.beam","--"] =
            erm_work_verify:guard_mount(Args,Root,<<"eunit">>,<<"fail_fast">>),
        {erm_work_eunit_guard,Bytes,_}=code:get_object_code(erm_work_eunit_guard),
        ?assertEqual({ok,Bytes},file:read_file(Reporter))
    end).

fixture(Fun) ->
    Root=filename:join("/tmp","erm-fail-fast-"++binary_to_list(erm_work_os:key())),
    BeamDir=filename:join(Root,"reporter"),
    ok=file:make_dir(Root),
    try
        ok=file:change_mode(Root,8#700),
        ok=file:make_dir(BeamDir),
        {erm_work_eunit_guard,Bytes,_}=code:get_object_code(erm_work_eunit_guard),
        ok=file:write_file(filename:join(BeamDir,"erm_work_eunit_guard.beam"),Bytes),
        Fun(Root,BeamDir)
    after file:del_dir_r(Root) end.

write(Root,Path,Data) ->
    Dest=filename:join(Root,Path),ok=filelib:ensure_dir(Dest),ok=file:write_file(Dest,Data).

env(BeamDir,Mode) ->
    Value=case Mode of
        fail_fast -> proplists:get_value("EUNIT",erm_work_verify:guard_env("eunit","fail_fast","+S 2:2"));
        collect_all -> false
    end,
    [{"ERL_FLAGS","+S 2:2 -pa "++BeamDir},{"EUNIT",Value},
     {"ERL_AFLAGS",false},{"ERL_ZFLAGS",false}].

child(Root,BeamDir,Mode,Tests) ->
    Erl=filename:join([code:root_dir(),"bin","erl"]),
    Expr="R=eunit:test("++Tests++",[verbose]),halt(case R of ok->0;_->1 end).",
    erm_work_os:run(Erl,["-noshell","-eval",Expr],#{cwd=>Root,env=>env(BeamDir,Mode),
                    timeout=>10000,max=>1 bsl 20}).
