-module(erm_work_os_tests).
-include_lib("eunit/include/eunit.hrl").

cancellation_scope_test() ->
    Stop = fun() -> true end,
    Continue = fun() -> false end,
    ?assertEqual(ok, erm_work_os:checkpoint()),
    ?assertThrow({work_cancelled, _}, erm_work_os:with_cancel(Stop, fun() ->
        ?assertEqual(ok, erm_work_os:with_cancel(Continue, fun erm_work_os:checkpoint/0)),
        %% A command that has not opted into interrupts must run intact.
        ?assertEqual({0, <<>>}, erm_work_os:run("/usr/bin/true", [], #{})),
        erm_work_os:checkpoint()
    end)),
    ?assertEqual(ok, erm_work_os:checkpoint()),
    ?assertThrow({work_cancelled, _}, erm_work_os:with_cancel(Stop, fun() ->
        erm_work_os:run("/missing/executable", [], #{interrupt => stdin})
    end)).

progress_scope_test() ->
    Parent = self(),
    Ref = make_ref(),
    Notice = fun(Phase) -> Parent ! {Ref, Phase} end,
    ?assertEqual(ok, erm_work_os:progress(outside)),
    ?assertEqual(ok, erm_work_os:with_progress(Notice, fun() ->
        ok = erm_work_os:progress(waiting),
        %% A failed observer has no authority over the transaction.
        ok = erm_work_os:with_progress(fun(_) -> error(observer_gone) end,
                                      fun() -> erm_work_os:progress(hidden) end),
        ok = erm_work_os:progress(testing)
    end)),
    ?assertEqual(ok, erm_work_os:progress(outside)),
    receive {Ref, waiting} -> ok after 0 -> error(missing_progress) end,
    receive {Ref, testing} -> ok after 0 -> error(missing_progress) end,
    receive {Ref, Unexpected} -> error({unexpected_progress, Unexpected}) after 0 -> ok end.

aborted_log_test() ->
    Log = <<"/tmp/erm-abort-", (erm_work_os:key())/binary, ".log">>,
    try
        ?assertThrow({work_cancelled, _}, erm_work_os:with_cancel(fun() -> true end, fun() ->
            erm_work_verify:run(<<"/missing">>, binary:copy(<<"a">>, 40), <<"eunit">>, Log)
        end)),
        {ok, Bytes} = file:read_file(Log),
        ?assertNotEqual(nomatch, binary:match(Bytes, <<"Verification aborted">>))
    after file:delete(Log) end.

%% The tested control pipe terminates the trusted launcher, which in turn
%% owns a real sandbox. Only the fixed sleep fixture runs inside it. Hosts
%% without working unprivileged PID namespaces can run the other tests.
abort_sandbox_test_() ->
    Flags = ["--unshare-pid", "--die-with-parent", "--new-session",
             "--ro-bind", "/usr", "/usr", "--symlink", "usr/lib", "/lib",
             "--symlink", "usr/lib64", "/lib64", "--proc", "/proc", "--dev", "/dev"],
    Supported = try
        filelib:is_regular("/usr/bin/flock") andalso
        erm_work_os:run("/usr/bin/bwrap", Flags ++ ["--", "/usr/bin/true"],
                        #{timeout => 3000}) =:= {0, <<>>}
    catch throw:{work_error, _} -> false end,
    case Supported of
        true -> {timeout, 12, fun() -> abort_sandbox(Flags) end};
        false -> []
    end.

abort_sandbox(Flags) ->
    Temp = <<"/tmp/erm-abort-", (erm_work_os:key())/binary>>,
    ok = erm_work_os:mkdir(Temp),
    File = filename:join(Temp, <<"lease">>),
    ok = file:write_file(File, <<>>, [exclusive]),
    try
        Es = os:find_executable("escript"),
        Launcher = [code:which(erm_work_verify), "sandbox", "/usr/bin/bwrap" | Flags],
        Run = fun(Args, Timeout) ->
            erm_work_os:run(Es, Launcher ++ Args, #{timeout => Timeout, interrupt => stdin})
        end,
        ?assertEqual({0, <<"running">>}, Run(["--", "/usr/bin/printf", "running"], 4000)),
        %% Wait until a descendant owns a lock on a unique private file.
        %% A closed Erlang port alone would leave this lock held for 15 s.
        Locked = fun() ->
            case erm_work_os:run("/usr/bin/flock", ["-n", File, "/usr/bin/true"], #{}) of
                {0, <<>>} -> false;
                {1, <<>>} -> true
            end
        end,
        Args = ["--bind", File, "/lease", "--", "/usr/bin/flock", "/lease",
                "/usr/bin/sleep", "15"],
        ?assertThrow({work_cancelled, _}, erm_work_os:with_cancel(Locked, fun() -> Run(Args, 4000) end)),
        wait_free(Locked, 50),
        ?assertThrow({work_error, <<"Workbench command timed out">>}, Run(Args, 500)),
        wait_free(Locked, 50),
        %% A failing verifier VM returns status 91 without waiting for any
        %% test-owned background process. The same namespace must reap it.
        Fail = ["--bind",File,"/lease","--","/usr/bin/sh","-c",
                "/usr/bin/flock /lease /usr/bin/sleep 15 & "
                "while /usr/bin/flock -n /lease /usr/bin/true; do /usr/bin/sleep 0.05; done; exit 91"],
        ?assertMatch({91,_},Run(Fail,4000)),
        wait_free(Locked,50)
    after file:del_dir_r(Temp) end.

wait_free(Locked, 0) -> ?assertNot(Locked());
wait_free(Locked, N) ->
    case Locked() of
        true -> timer:sleep(10), wait_free(Locked, N - 1);
        false -> ok
    end.
