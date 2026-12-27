-module(erm_work_clean_eunit_tests).
-include_lib("eunit/include/eunit.hrl").

-ifdef(TEST).
budget_selection_test() ->
    ?assertEqual(clean_eunit, erm_work_verify:cpu_budget(clean, <<"eunit">>, [])),
    lists:foreach(fun({Policy, Profile, Filter}) ->
        ?assertEqual(standard, erm_work_verify:cpu_budget(Policy, Profile, Filter))
    end, [{reuse, <<"eunit">>, []}, {reuse, <<"eunit">>, [<<"a">>]},
          {clean, <<"eunit">>, [<<"a">>]}, {clean, <<"compile">>, []},
          {reuse, <<"compile">>, []}, {clean, <<"check">>, []}]).

release_window_test() ->
    {Release, Wall} = erm_work_verify:build_window(clean_eunit),
    ?assertEqual(1800000, Wall),
    ?assertEqual(Wall - 5000, erm_work_verify:watchdog_ms(Release, "eunit", [])),
    {Normal, NormalWall} = erm_work_verify:build_window(standard),
    ?assertEqual({"build", 900000}, {Normal, NormalWall}),
    ?assertEqual(895000, erm_work_verify:watchdog_ms(Normal, "eunit", [])),
    lists:foreach(fun({Profile, Filter}) ->
        ?assertEqual(895000, erm_work_verify:watchdog_ms(Normal, Profile, Filter)),
        ?assertError({case_clause, _}, erm_work_verify:watchdog_ms(Release, Profile, Filter))
    end, [{"compile", []}, {"eunit", ["application", "erm"]}, {"eunit", ["some_tests"]}]).

cpu_limits_test() ->
    Current = fun(Cpu) ->
        <<"Max core file size    unlimited unlimited bytes\n"
          "Max cpu time          ", Cpu/binary, " seconds\n"
          "Max file size         unlimited unlimited bytes\n"
          "Max processes         1200      9000      processes\n">>
    end,
    Free = Current(<<"unlimited unlimited">>),
    Standard = ["--core=0:0", "--cpu=900:900", "--fsize=134217728:134217728"],
    Clean = ["--core=0:0", "--cpu=3590:3600", "--fsize=134217728:134217728"],
    ?assertEqual(Standard, erm_work_verify:limits(true, Free, standard)),
    erm_work_pool:with_schedulers(8,fun()->
        ?assertEqual("--cpu=1800:1800",lists:nth(2,erm_work_verify:limits(true,Free,standard))),
        ?assertEqual("--cpu=200:600",lists:nth(2,erm_work_verify:limits(true,Current(<<"200 600">>),standard))),
        Flags=erm_work_verify:sandbox(<<"/input">>,<<"/beam">>,undefined),
        ?assert(lists:member("+S 8:8",Flags))
    end),
    ?assertEqual(Clean, erm_work_verify:limits(true, Free, clean_eunit)),
    ?assertEqual(Clean ++ ["--nproc=1200:2048"], erm_work_verify:limits(false, Free, clean_eunit)),
    lists:foreach(fun({Input, CpuArg}) ->
        ?assertEqual(CpuArg, lists:nth(2, erm_work_verify:limits(true, Current(Input), clean_eunit)))
    end, [{<<"200 600">>, "--cpu=200:600"}, {<<"600 unlimited">>, "--cpu=600:3600"},
          {<<"1795 1799">>, "--cpu=1795:1799"}, {<<"3595 3599">>, "--cpu=3590:3599"}]).

failed_exit_is_logged_test() ->
    Path = filename:join(<<"/tmp">>, <<"erm-exit-", (erm_work_os:key())/binary>>),
    {ok,F} = file:open(Path,[exclusive,write,binary,raw]),
    try
        ?assert(erm_work_verify:log_exit(F,0,123)),
        ?assertNot(erm_work_verify:log_exit(F,137,679000)),
        ?assertNot(erm_work_verify:log_exit(F,1,5)),
        ?assertEqual({ok,<<"\nSandbox exit status 137 after 679000 ms.\n"
                           "\nSandbox exit status 1 after 5 ms.\n">>},file:read_file(Path))
    after file:close(F), file:delete(Path) end.
-endif.
