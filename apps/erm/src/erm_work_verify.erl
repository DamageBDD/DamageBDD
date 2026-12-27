%% Verify the exact Git object under review. No candidate code runs on the host.
-module(erm_work_verify).
-export([run/4, run_candidate/5, run_clean/4, run_modules/4, module_names/1, main/1, ensure_ebins/1,
         dependency_digest/1]).
-export([release_wall_ms/0]).
-export([run_result/4, run_candidate_result/5, exit_result/2]).
-ifdef(TEST).
-export([unavailable/2, stage_cached/4, sandbox/4]).
-export([rebar_args/2, application_args/2, eunit_passed/1, locate_build/3]).
-export([diagnostic/3, cpu_budget/3, limits/3, log_exit/3, guard_env/3, guard_mount/4]).
-export([build_window/1, watchdog_ms/3]).
-export([ca_mount/1, sandbox_accounts/2]).
-export([snapshot/3, sandbox/3, scoped/3, limits/2, checked_group/3, stage_checkouts/2]).
-endif.
-include_lib("kernel/include/file.hrl").
-import(erm_work_os, [require/2]).

-define(TASKS, 2048).
-define(MAX_DIAGNOSTIC, (1 bsl 20)).
-define(WORKER, "erm_work_verify.beam").
-define(REPORTER, "erm_work_eunit_guard.beam").
-define(REPORTER_DIR, "/erm-verifier-reporter").
-define(CA_BUNDLE, "/etc/ssl/certs/ca-certificates.crt").

%% Candidate/merge checks use only validated dependency cache; project builds
%% always start from the pinned source snapshot. Release bypasses the cache.
run(Repo, Commit, Profile, LogPath) ->
    run_result(Repo, Commit, Profile, LogPath) =:= true.

run_result(Repo, Commit, Profile, LogPath) ->
    run(Repo, Commit, Profile, LogPath, [], reuse).

%% Manual checks still expect a boolean. The automatic worker also needs
%% the exit reason, with exactly the same application selection.
run_candidate(Repo, Commit, Profile, LogPath, Scope) ->
    run_candidate_result(Repo, Commit, Profile, LogPath, Scope) =:= true.

%% Only a work item's stored application can narrow a candidate or preview.
%% Integration also uses the stored application; release alone uses run_clean/4.
%% Explicit module diagnostics use run_modules/4.
run_candidate_result(Repo, Commit, <<"eunit">>, LogPath, <<"apps/", _/binary>> = Scope) ->
    Apps = [A || <<"apps/",A/binary>> <- erm_work_git:scope_paths(Scope)],
    run(Repo, Commit, <<"eunit">>, LogPath, [<<"application">>, iolist_to_binary(lists:join(",",Apps))], reuse);
run_candidate_result(Repo, Commit, <<"eunit">>, LogPath, <<"umbrella">>) ->
    run_result(Repo, Commit, <<"eunit">>, LogPath);
run_candidate_result(_, _, <<"eunit">>, _, _) ->
    throw({work_error, <<"Invalid EUnit application scope">>});
run_candidate_result(Repo, Commit, Profile, LogPath, _) ->
    run_result(Repo, Commit, Profile, LogPath).

valid_app(App) ->
    case re:run(App, <<"^[a-z][a-z0-9_]{0,254}\\z">>, [{capture,none}]) of
        match -> ok;
        nomatch -> throw({work_error, <<"Invalid EUnit application scope">>})
    end.

run_clean(Repo, Commit, Profile, LogPath) ->
    run(Repo, Commit, Profile, LogPath, [], clean) =:= true.

%% Only a manual diagnostic can supply a selector.
run_modules(Repo, Commit, Csv, LogPath) ->
    _ = module_names(Csv),
    run(Repo, Commit, <<"eunit">>, LogPath, [Csv], reuse) =:= true.

%% This module also runs as a standalone BEAM inside Bubblewrap. Do not
%% depend on the rest of the release or create atoms from user input here.
module_names(Csv) when is_binary(Csv), byte_size(Csv) =< 16384 ->
    Names = binary:split(Csv, <<",">>, [global]),
    case length(Names) =< 64 andalso lists:all(fun valid_module/1, Names)
         andalso lists:uniq(Names) =:= Names of
        true -> Names;
        false -> invalid_modules()
    end;
module_names(_) -> invalid_modules().

valid_module(N) ->
    re:run(N, <<"^[a-z][a-zA-Z0-9_@]{0,254}\\z">>, [{capture, none}]) =:= match.

invalid_modules() ->
    throw({work_error, <<"Expected 1-64 distinct Erlang module names, comma-separated without spaces">>}).

run(Repo, Commit, Profile, LogPath, Filter, Policy) ->
    require(is_binary(Commit) andalso
            re:run(Commit, <<"^(?:[0-9a-f]{40}|[0-9a-f]{64})\\z">>, [{capture, none}]) =:= match
            andalso lists:member(Profile, [<<"check">>, <<"compile">>, <<"eunit">>]),
            "Expected a full commit ID and check, compile or eunit"),
    case file:open(LogPath, [write, raw, binary, exclusive]) of
        {ok, Log} ->
            try
                ok = file:change_mode(LogPath, 8#600),
                Scope = case Filter of
                    [] when Profile =:= <<"eunit">> -> "  scope umbrella";
                    [] -> [];
                    [<<"application">>, App] ->
                        ["  scope apps/", binary:replace(App,<<",">>,<<",apps/">>,[global])];
                    [Csv] -> ["  scoped modules ", Csv, "  (diagnostic only)"]
                end,
                erm_work_os:checkpoint(),
                Mode = erm_work_pool:verification_mode(Repo),
                ok = file:write(Log, ["Candidate ", Commit, "  profile ", Profile, Scope,
                                      "  verification mode ", Mode, "\n"]),
                erm_work_os:checkpoint(),
                Result = verify(Repo, Commit, Profile, Log, Filter, Policy, Mode),
                erm_work_os:checkpoint(),
                Result
            catch
                throw:{work_cancelled, _} = Cancel ->
                    _ = file:write(Log, "\nVerification aborted. No passing result recorded.\n"),
                    throw(Cancel);
                throw:{work_error, Reason} -> unavailable(Log, Reason);
                error:{badmatch, {error, Reason}} -> unavailable(Log, file:format_error(Reason));
                error:Reason -> unavailable(Log, io_lib:format("Verifier failure ~P", [Reason, 4]))
            after
                file:close(Log)
            end;
        {error, Reason} ->
            %% The local job record already holds the private path. Only the
            %% failure reason belongs in the summary shared with Codex.
            throw({work_error, iolist_to_binary(["Cannot create verification log (",
                                                 file:format_error(Reason), ")"])})
    end.

unavailable(Log, Reason) ->
    %% The log itself may have caused the failure. A second write must
    %% never replace the original work_error with a badmatch.
    Summary = try file:write(Log, ["\nVerification unavailable: ", Reason, "\n"]) of
        ok -> Reason;
        {error, Why} ->
            ["Cannot write verification log (", file:format_error(Why), "). ", Reason]
    catch
        error:_ -> ["Cannot write verification log. ", Reason];
        exit:_ -> ["Cannot write verification log. ", Reason]
    end,
    throw({work_error, iolist_to_binary(Summary)}).

verify(Repo, Commit, Profile, Log, Filter, Policy, Mode) ->
    Info = erm_work_git:git(Repo, ["rev-list", "--parents", "-1", Commit]),
    [First | Parents] = binary:split(Info, <<" ">>, [global]),
    require(First =:= Commit, "Expected an exact commit object"),
    Delta = case Parents of [] -> [Commit]; [Parent | _] -> [Parent, Commit] end,
    {Status, Out} = erm_work_git:run(Repo, ["diff-tree", "-r", "--root", "--check",
                                           "--no-ext-diff", "--no-textconv" | Delta]),
    erm_work_os:checkpoint(),
    diagnostic(Log, Out),
    case Status of
        0 when Profile =:= <<"check">> ->
            ok = file:write(Log, "Structural check only. No compilation or tests.\n"),
            true;
        0 -> build(Repo, Commit, Profile, Log, Filter, Policy, Mode);
        _ -> exit_result(structural, Status)
    end.

%% Only fixed labels and the process status belong in the shareable summary.
%% A failed EUnit command can stop during compilation, before tests begin.
-spec exit_result(structural | binary(), non_neg_integer()) -> true | {failed,binary()}.
exit_result(Step, 0) when Step =:= structural; Step =:= <<"compile">>; Step =:= <<"eunit">> -> true;
exit_result(Step, Status) when is_integer(Status), Status > 0 ->
    Label = case Step of
        structural -> <<"Structural diff check">>;
        <<"compile">> -> <<"Sandboxed compile command">>;
        <<"eunit">> -> <<"Sandboxed EUnit command">>
    end,
    {failed, <<Label/binary," exited with status ",(integer_to_binary(Status))/binary,".">>}.

diagnostic(Log, Out) ->
    diagnostic(Log, Out, 0).

diagnostic(_, _, Offset) when Offset > ?MAX_DIAGNOSTIC -> ok;
diagnostic(Log, Out, Offset) ->
    Size = min(?MAX_DIAGNOSTIC - Offset, byte_size(Out)),
    Data = binary:part(Out, 0, Size),
    ok = file:write(Log, re:replace(Data, <<"[\\x00-\\x08\\x0b-\\x1f\\x7f]">>, <<"?">>,
                                    [global, {return, binary}])),
    case Size < byte_size(Out) of
        true -> file:write(Log, "\n[diagnostics truncated]\n");
        false -> ok
    end.

build(Repo, Commit, Profile, Log, Filter, Policy, Mode) ->
    Deps = erm_work_deps:lookup(Repo, Commit),
    erm_work_os:checkpoint(),
    case Deps of
        undefined -> ok;
        _ ->
            ok = file:write(Log, ["Offline dependencies ", Deps, "\n"])
    end,
    lists:foreach(fun(Path) ->
        require(filelib:is_regular(Path), ["Missing offline build tool ", Path])
    end, ["/usr/bin/prlimit", "/usr/bin/bwrap", "/usr/bin/escript", "/usr/bin/rebar3"]),
    Temp = <<"/tmp/erm-verify-", (erm_work_os:key())/binary>>,
    ok = file:make_dir(Temp),
    try
        ok = file:change_mode(Temp, 8#700),
        Input = filename:join(Temp, <<"input">>),
        ok = file:make_dir(Input),
        Beam = filename:join(Temp, <<?WORKER>>),
        %% Use the already-loaded release module, never the candidate's verifier.
        {?MODULE, Bytes, _} = code:get_object_code(?MODULE),
        Expected = ?MODULE:module_info(md5),
        require(beam_lib:md5(Bytes) =:= {ok, {?MODULE, Expected}},
                "Workbench verifier changed during startup. Restart with the current release."),
        ok = file:write_file(Beam, Bytes, [exclusive]),
        %% Supply only synthetic identities. Bubblewrap retains the caller's
        %% numeric IDs and never needs the host's NSS files or DNS settings.
        {ok, #file_info{uid = Uid, gid = Gid}} = file:read_file_info("/proc/self"),
        {Passwd, Group} = sandbox_accounts(Uid, Gid),
        ok = file:write_file(filename:join(Temp, <<"passwd">>), Passwd, [exclusive]),
        ok = file:write_file(filename:join(Temp, <<"group">>), Group, [exclusive]),
        ok = file:write_file(filename:join(Temp, <<"hosts">>),
                             <<"127.0.0.1 localhost\n">>, [exclusive]),
        Cache = cache(Repo, Commit, Profile, Deps, Temp, Policy, Log),
        Args = guard_mount(sandbox(Input, Beam, Deps, Cache), Temp, Profile, Mode),
        ok = file:write(Log,["Verifier schedulers ",erm_work_pool:scheduler_flags(),"\n"]),
        case lists:member("SSL_CERT_FILE", Args) of
            true -> ok;
            false -> ok = file:write(Log, "No system CA bundle found for offline HTTP tests.\n")
        end,
        Probe = execute(Beam, Args ++ ["/usr/bin/true"], 15000, Log, standard),
        require(Probe =:= 0, "Cannot establish isolated Bubblewrap sandbox"),
        snapshot(Repo, Commit, Input),
        Budget = cpu_budget(Policy, Profile, Filter),
        {Action, WallMs} = build_window(Budget),
        Command = ["/usr/bin/escript", "/" ?WORKER, Action, Profile, Commit, Mode | Filter],
        Status = execute(Beam, Args ++ Command, WallMs, Log, Budget),
        exit_result(Profile, Status)
    after
        file:del_dir_r(Temp)
    end.

%% The trusted listener is optional and staged only for fail-fast EUnit.
%% It must come from the installed verifier, not from the candidate tree.
guard_mount(Args,Temp,<<"eunit">>,<<"fail_fast">>) ->
    Mod=erm_work_eunit_guard,
    {Mod,Bytes,ReporterFile}=code:get_object_code(Mod),
    {?MODULE,_,VerifierFile}=code:get_object_code(?MODULE),
    %% Inspect the object without loading it on the host (on_load code must
    %% never be run from the checkout). Both BEAMs must be from one release.
    require(filename:dirname(ReporterFile)=:=filename:dirname(VerifierFile),
            "Verifier reporter is not from the installed release. Restart with matching modules."),
    {ok,{Mod,_}}=beam_lib:md5(Bytes),
    Reporter=filename:join(Temp,<< ?REPORTER >>),
    ok=file:write_file(Reporter,Bytes,[exclusive]),
    {Prefix,["--"]}=lists:split(length(Args)-1,Args),
    Prefix++["--dir",?REPORTER_DIR,"--ro-bind",Reporter,?REPORTER_DIR++"/"++?REPORTER,"--"];
guard_mount(Args,_,_,_) -> Args.

%% OTP's EUNIT environment option appends a structured reporter to the
%% existing EUnit options. No edits to rebar.config, selector or source.
%% This environment is applied only to the isolated Rebar child port.
guard_env("eunit","fail_fast",Flags) ->
    [{"EUNIT","[{report,{erm_work_eunit_guard,[]}}]"},
     {"ERL_FLAGS",Flags++" -pa "++?REPORTER_DIR}];
guard_env(_,_,_) -> [{"EUNIT",false}].

cache(Repo,Commit,Profile,Deps,Temp,Policy,Log) ->
    Dest = filename:join(Temp,<<"cache">>),
    Start = erlang:monotonic_time(millisecond),
    Result = case Policy of
        clean -> {miss,final_integration};
        reuse -> erm_work_build_cache:prepare(Repo,Commit,Deps,Profile,Dest)
    end,
    Elapsed = erlang:monotonic_time(millisecond)-Start,
    ok = file:write(Log,io_lib:format("ECAI dependency cache ~s ~p (~B ms)~n",
                                     [Profile,Result,Elapsed])),
    case Result of {hit,_,_} -> Dest; {miss,_} -> undefined end.

%% git archive honours export-ignore and substitution. Materialise unfiltered
%% blobs with a single cat-file port. Never follow a candidate link while writing.
snapshot(Repo, Commit, Root) ->
    erm_work_os:checkpoint(),
    Tree = erm_work_git:raw(Repo, ["ls-tree", "-rzl", "--full-tree", Commit]),
    Rows = binary:split(Tree, <<0>>, [global, trim]),
    require(length(Rows) =< 100000, "Candidate tree exceeds verification limits"),
    {Entries, _} = lists:mapfoldl(fun entry/2, 0, Rows),
    erm_work_git:with_blobs(Repo, fun(Read) ->
        Links = lists:foldl(fun({Name, Id, Size, Mode}, Acc) ->
            erm_work_os:checkpoint(),
            Data = Read(Id),
            require(byte_size(Data) =:= Size, "Missing or malformed Git blob"),
            Path = filename:join(Root, Name),
            ok = filelib:ensure_dir(Path),
            case Mode of
                <<"120000">> ->
                    require(local_link(Name, Data), "External link in candidate tree"),
                    [{Path, Data} | Acc];
                _ ->
                    ok = file:write_file(Path, Data, [exclusive]),
                    ok = file:change_mode(Path, case Mode of
                        <<"100755">> -> 8#700;
                        _ -> 8#600
                    end),
                    Acc
            end
        end, [], Entries),
        lists:foreach(fun({Path, Data}) ->
            erm_work_os:checkpoint(),
            ok = file:make_symlink(Data, Path)
        end, Links)
    end).

entry(Row, Total) ->
    [Meta, Name] = binary:split(Row, <<"\t">>),
    Parts = binary:split(Name, <<"/">>, [global]),
    [Mode, Type, Id, Length] = binary:split(Meta, <<" ">>, [global, trim_all]),
    require(Type =:= <<"blob">> andalso
            lists:member(Mode, [<<"100644">>, <<"100755">>, <<"120000">>]) andalso
            hd(Parts) =/= <<"_checkouts">> andalso
            lists:all(fun(P) ->
                not lists:member(string:lowercase(P), [<<>>, <<".">>, <<"..">>, <<".git">>])
            end, Parts), "Unsupported object or path in candidate tree"),
    Size = binary_to_integer(Length),
    require(Size >= 0 andalso Total + Size =< 512 bsl 20,
            "Candidate tree exceeds verification limits"),
    {{Name, Id, Size, Mode}, Total + Size}.

%% Parent components can only precede all possibly linked components.
local_link(Name, Link) ->
    Parts = binary:split(Link, <<"/">>, [global]),
    {Up, Rest} = lists:splitwith(fun(P) -> P =:= <<"..">> end, Parts),
    Link =/= <<>> andalso filename:pathtype(Link) =:= relative andalso
        binary:match(Link, <<0>>) =:= nomatch andalso not lists:member(<<"..">>, Rest)
        andalso length(Up) < length(binary:split(Name, <<"/">>, [global])).

sandbox(Input, Beam, Deps, undefined) -> sandbox(Input,Beam,Deps);
sandbox(Input, Beam, Deps, Cache) ->
    ["--ro-bind",Cache,"/dependency-cache" | sandbox(Input,Beam,Deps)].

sandbox_accounts(Uid, Gid) ->
    User = case Uid of
        0 -> [];
        _ -> ["builder:x:", integer_to_list(Uid), ":", integer_to_list(Gid),
              ":builder:/home/builder:/bin/false\n"]
    end,
    Group = case Gid of
        0 -> [];
        _ -> ["builder:x:", integer_to_list(Gid), ":\n"]
    end,
    {iolist_to_binary(["root:x:0:0:root:/root:/bin/false\n", User]),
     iolist_to_binary(["root:x:0:\n", Group])}.

sandbox(Input, Beam, Deps) ->
    Binds = lists:append([["--ro-bind-try", "/usr/" ++ D, "/usr/" ++ D]
                          || D <- ["bin", "lib", "lib64", "libexec", "include", "share"]]),
    Links = lists:append([["--symlink", "usr/" ++ D, "/" ++ D] || D <- ["bin","lib","lib64"]]),
    Offline = case Deps of undefined -> []; _ -> ["--ro-bind", Deps, "/dependencies"] end,
    %% httpc can initialise its TLS defaults even for a loopback HTTP request.
    %% Keep the network namespace isolated and expose just the system CA file.
    Trust = ca_mount([?CA_BUNDLE, "/etc/ca-certificates/extracted/tls-ca-bundle.pem",
                      "/etc/ssl/cert.pem", "/etc/pki/tls/certs/ca-bundle.crt",
                      "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem"]),
    ["--unshare-all", "--unshare-user", "--disable-userns", "--cap-drop", "ALL",
     "--hostname", "localhost",
     "--die-with-parent", "--new-session", "--clearenv", "--proc", "/proc", "--dev", "/dev",
     "--dir", "/home/builder", "--size", "268435456", "--tmpfs", "/tmp",
     %% X servers may write compiled keyboard maps here. Keep them inside
     %% the same bounded scratch filesystem as the private X11 sockets.
     "--dir", "/tmp/xkb", "--symlink", "/tmp/xkb", "/var/lib/xkb",
     "--size", "2147483648", "--tmpfs", "/build", "--chdir", "/build",
     "--ro-bind", Input, "/input", "--ro-bind", Beam, "/" ?WORKER,
     "--ro-bind", filename:join(filename:dirname(Beam), <<"passwd">>), "/etc/passwd",
     "--ro-bind", filename:join(filename:dirname(Beam), <<"group">>), "/etc/group",
     "--ro-bind", filename:join(filename:dirname(Beam), <<"hosts">>), "/etc/hosts",
     "--setenv", "HOME", "/home/builder", "--setenv", "USER", "builder",
     "--setenv", "PATH", "/usr/bin:/bin", "--setenv", "LANG", "C.UTF-8",
     "--setenv", "REBAR_OFFLINE", "1", "--setenv", "ERM_NATIVE_VOICE", "0",
     "--setenv", "ERL_FLAGS", erm_work_pool:scheduler_flags()] ++ Binds ++ Links ++ Offline ++ Trust ++ ["--"].

ca_mount([]) -> [];
ca_mount([Path | Rest]) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, size = Size, access = Access}}
                when Size > 0, (Access =:= read orelse Access =:= read_write) ->
            ["--ro-bind", erm_work_os:realpath(Path), ?CA_BUNDLE,
             "--setenv", "SSL_CERT_FILE", ?CA_BUNDLE];
        _ -> ca_mount(Rest)
    end.

%% Linux accounts CPU across all threads of each process. A clean rebar3
%% invocation compiles every dependency and runs the whole suite in one VM.
%% Only the trusted clean release path may select the larger budget.
cpu_budget(clean, <<"eunit">>, []) -> clean_eunit;
cpu_budget(_, _, _) -> standard.

release_wall_ms() -> 1800000.

%% The host picks a fixed worker action before starting Bubblewrap. Collect-all
%% is also supported on ordinary candidates, so mode alone cannot select this.
build_window(standard) -> {"build", 900000};
build_window(clean_eunit) -> {"release-build", release_wall_ms()}.

%% Use the same window on both sides of the sandbox. Leave five seconds for
%% the inner VM to exit with status 124 before the host closes the port.
watchdog_ms(Action, Profile, Filter) ->
    Budget = case {Action, Profile, Filter} of
        {"build", _, _} -> standard;
        {"release-build", "eunit", []} -> clean_eunit
    end,
    {Action, WallMs} = build_window(Budget),
    WallMs - 5000.

%% systemd-run starts the process in a transient user scope. Its trusted BEAM
%% checks actual cgroup membership before starting Bubblewrap. On a headless
%% host without a user manager the original, more restrictive UID cap applies.
execute(Beam, Args, Timeout, Log, Budget) ->
    UseScope = case os:getenv("XDG_RUNTIME_DIR") of
        false -> false;
        Dir -> lists:any(fun(Name) ->
                    element(1, file:read_file_info(filename:join(Dir, Name))) =:= ok
                end, ["systemd/private", "bus"])
    end,
    {Exe, Argv} = scoped(UseScope, Beam, Args, Budget),
    [Cpu | _] = [Opt || "--cpu=" ++ _ = Opt <- Argv],
    ok = file:write(Log, io_lib:format("Sandbox limits ~s, wall ~B ms.~n", [Cpu,Timeout])),
    Keep = ["XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"],
    Clear = [{K, false} || {K, _} <- os:env(), not lists:member(K, Keep)],
    Env = maps:to_list(maps:from_list(Clear ++ [{"PATH", "/usr/bin:/bin"},
                     {"LANG", "C.UTF-8"}, {"HOME", binary_to_list(filename:dirname(Beam))},
                     {"ERL_FLAGS", "+S 2:2"}])),
    ok = file:write(Log, case UseScope of
        true -> "Checking systemd scope (TasksMax=2048).\n";
        false -> "No user manager. Enforcing per-user NPROC limit of 2048.\n"
    end),
    Key=make_ref(),
    put(Key,{0,<<>>}),
    Write = fun(Data,Offset) ->
        {_,Previous}=get(Key),
        put(Key,{Offset+byte_size(Data),summary_tail(Previous,Data)}),
        diagnostic(Log,Data,Offset)
    end,
    Started = erlang:monotonic_time(millisecond),
    try
        {Status, _} = erm_work_os:run(Exe, Argv, #{cwd => filename:dirname(Beam), env => Env,
                                  timeout => Timeout, max => 8 bsl 20, on_data => Write, interrupt => stdin}),
        _ = log_exit(Log, Status, erlang:monotonic_time(millisecond) - Started),
        Status
    after
        case erase(Key) of
            {N,Tail} when N > ?MAX_DIAGNOSTIC ->
                ok=file:write(Log,"\n[final diagnostic tail]\n"),
                ok=diagnostic(Log,Tail);
            _ -> ok
        end
    end.

%% Write after the bounded diagnostic stream, including on abrupt child exit.
log_exit(_, 0, _) -> true;
log_exit(Log, Status, Elapsed) ->
    ok = file:write(Log, io_lib:format("~nSandbox exit status ~B after ~B ms.~n",
                                       [Status, Elapsed])),
    false.

-ifdef(TEST).
scoped(UseScope, Beam, Args) -> scoped(UseScope, Beam, Args, standard).
limits(Scoped, Current) -> limits(Scoped, Current, standard).
-endif.

scoped(UseScope, Beam, Args, Budget) ->
    {ok, Current} = file:read_file("/proc/self/limits"),
    Limits = limits(UseScope, Current, Budget),
    case UseScope of
        true ->
            {"/usr/bin/systemd-run", ["--user", "--scope", "--quiet", "--property=TasksMax=2048",
                "--expand-environment=no", "--", "/usr/bin/prlimit"] ++ Limits ++
                ["--", "/usr/bin/escript", Beam, "scope" | Args]};
        false -> {"/usr/bin/prlimit", Limits ++
            ["--", "/usr/bin/escript", Beam, "sandbox", "/usr/bin/bwrap" | Args]}
    end.

limits(Scoped, Current, Budget) ->
    %% Allow two CPU-seconds per wall second for a clean integration.
    %% Keep a short SIGXCPU warning interval and respect stricter host caps.
    {CpuSoft, CpuHard} = case Budget of
        clean_eunit ->
            {_, WallMs} = build_window(clean_eunit),
            HardSeconds = 2 * (WallMs div 1000),
            {HardSeconds - 10, HardSeconds};
        standard ->
            Cap=900*max(4,erm_work_pool:scheduler_count()) div 4,
            {Cap,Cap}
    end,
    Caps = [{"core", "Max core file size", 0, 0},
            {"cpu", "Max cpu time", CpuSoft, CpuHard},
            {"fsize", "Max file size", 128 bsl 20, 128 bsl 20}] ++
           [{"nproc", "Max processes", ?TASKS, ?TASKS} || not Scoped],
    [begin
        {match, [Soft, Hard]} = re:run(Current, "^" ++ Label ++ "\\s+(\\S+)\\s+(\\S+)",
                                      [multiline, {capture, [1, 2], binary}]),
        "--" ++ Option ++ "=" ++ limit(Soft, SoftCap) ++ ":" ++ limit(Hard, HardCap)
    end || {Option, Label, SoftCap, HardCap} <- Caps].

limit(<<"unlimited">>, Cap) -> integer_to_list(Cap);
limit(N, Cap) -> integer_to_list(min(Cap, binary_to_integer(N))).

%% escript runs this compiled module directly. No script, eval or interpreter
%% command string is generated from work item arguments.
main(["scope" | Args]) ->
    {ok, Group} = file:read_file("/proc/self/cgroup"),
    case checked_group(Group, "/sys/fs/cgroup", list_to_binary(os:getpid())) of
        true ->
            io:put_chars("Verified systemd scope with at most 2048 tasks.\n"),
            launch(Args);
        false -> io:put_chars("Cannot confirm the systemd task budget.\n"), halt(2)
    end;
main(["sandbox", "/usr/bin/bwrap" | Args]) ->
    launch(Args);
main([Action, Profile, Commit, Mode | Filter])
        when (Action =:= "build" orelse Action =:= "release-build"),
             (Mode =:= "fail_fast" orelse Mode =:= "collect_all") ->
    Args = rebar_args(Profile, Filter),
    %% Already isolated. The only writable build location is a fresh tmpfs.
    {ok, _} = timer:apply_after(watchdog_ms(Action, Profile, Filter), erlang, halt, [124]),
    code:del_path("."),
    copy(<<"/input">>, <<"/build">>, true),
    case {filelib:is_dir("/dependencies"),filelib:is_dir("/dependency-cache")} of
        {true,true} -> stage_cached(<<"/dependencies">>, <<"/build">>,
                                    list_to_binary(Profile), <<"/dependency-cache">>);
        {true,false} -> stage_checkouts(<<"/dependencies">>, <<"/build/_checkouts">>);
        {false,false} -> ok
    end,
    %% Compile hooks query HEAD. Never bind the real object store or git config.
    ok = filelib:ensure_dir("/build/.git/objects/_"),
    ok = file:make_dir("/build/.git/refs"),
    case length(Commit) of
        64 -> ok = file:write_file("/build/.git/config",
               "[core]\nrepositoryformatversion=1\n[extensions]\nobjectformat=sha256\n");
        40 -> ok
    end,
    ok = file:write_file("/build/.git/HEAD", [Commit, "\n"]),
    prepare_locate(Profile, Filter),
    Tail = case Profile of "eunit" -> <<>>; _ -> undefined end,
    Env=guard_env(Profile,Mode,os:getenv("ERL_FLAGS","+S 4:4")),
    case run_child("/usr/bin/rebar3", Args, Tail, Env) of
        0 -> halt(0);
        Exit ->
            io:format("~nRebar exit status ~B.~n", [Exit]),
            halt(Exit)
    end.

%% This trusted outer VM owns the sandbox on both launch paths. Only ERM
%% holds the writer for its stdin. An abort or EOF ends this VM, triggering
%% Bubblewrap's --die-with-parent and teardown of its private PID namespace.
%% The untrusted build gets its own port, never this control pipe.
launch(Args) ->
    spawn(fun() ->
        _ = io:get_line(""),
        halt(125)
    end),
    child("/usr/bin/bwrap", Args, undefined).

%% Only inside the disposable build. Use the same native builder as the
%% desktop stager, before Rebar stages the application's priv directory.
prepare_locate(Profile, Filter) ->
    case locate_build(<<"/build/apps/ecai">>, Profile, Filter) of
        none -> ok;
        {Builder, Target} ->
            ok = filelib:ensure_dir(Target),
            io:put_chars("Building the ECAI elocate executable for EUnit.\n"),
            Status = run_child("/usr/bin/escript", [Builder, "--output", Target], undefined),
            case {Status, file:read_link_info(Target)} of
                {0, {ok, #file_info{type = regular, mode = Mode, size = Size}}}
                  when Size > 0, (Mode band 8#111) =/= 0 -> ok;
                _ ->
                    io:format("Native elocate build failed (exit ~p). Expected executable ~ts~n",
                              [Status, Target]),
                    halt(1)
            end
    end.

locate_build(App, "eunit", Filter) ->
    Needed = case Filter of
        [] -> true;
        ["application", Name] -> lists:member("ecai",string:split(Name,",",all));
        [Csv] -> lists:any(fun(Name) -> lists:prefix("ecai_locate", Name) end,
                           string:split(Csv, ",", all))
    end,
    Builder = filename:join(App, <<"scripts/build_locate.escript">>),
    Target = filename:join(App, <<"priv/locate/elocate">>),
    case Needed andalso filelib:is_regular(Builder) andalso
         file:read_link_info(Target) =:= {error, enoent} of
        true -> {Builder, Target};
        false -> none
    end;
locate_build(_, _, _) -> none.

rebar_args("compile", []) -> ["compile"];
rebar_args("eunit", []) -> ["eunit"];
rebar_args("eunit", ["application", App]) -> application_args("/input", App);
rebar_args("eunit", [Csv]) ->
    _ = module_names(list_to_binary(Csv)),
    ["eunit", "--module=" ++ Csv];
rebar_args(_, _) -> invalid_modules().

%% Rebar's --application includes inline tests and each source module's
%% companion _tests, but omits independent suites under test/. Discover
%% those in the read-only snapshot inside the sandbox, before any hooks run.
application_args(Root, CsvApps) ->
    Apps = string:split(CsvApps,",",all),
    case length(Apps) =< 8 andalso length(lists:usort(Apps)) =:= length(Apps) of
        true -> ok;
        false -> throw({work_error, <<"Invalid EUnit application scope">>})
    end,
    Extra = lists:usort(lists:append([application_extra(Root,A) || A <- Apps])),
    Args = ["eunit", "--application=" ++ CsvApps],
    case Extra of
        [] -> Args;
        _ ->
            Csv = string:join(Extra, ","),
            case length(Csv) =< 65535 andalso lists:all(fun valid_module/1, Extra) of
                true -> Args ++ ["--module=" ++ Csv];
                false -> throw({work_error, <<"Invalid or oversized application test selection">>})
            end
    end.

application_extra(Root, App) ->
    valid_app(App),
    Dir = filename:join([Root, "apps", App]),
    Src = filename:join(Dir, "src"),
    case filelib:is_regular(filename:join(Src, App ++ ".app.src")) of
        false -> throw({work_error, <<"Missing scoped OTP application">>});
        true -> ok
    end,
    Paired = [M ++ "_tests" || M <- erl_modules(Src)],
    ordsets:subtract(erl_modules(filename:join(Dir, "test")), lists:sort(Paired)).

erl_modules(Dir) ->
    lists:usort(filelib:fold_files(Dir, "^[^.].*\\.erl$", true,
        fun(Path, Acc) -> [filename:basename(Path, ".erl") | Acc] end, [])).

checked_group(Group, Root, Pid) ->
    try
        {match, [Rel]} = re:run(Group, "^0::/((?:[a-zA-Z0-9_.@:-]+/)*[a-zA-Z0-9_.@:-]+[.]scope)\\n?\\z",
                                [{capture, [1], binary}]),
        true = lists:all(fun(P) -> P =/= <<".">> andalso P =/= <<"..">> end, filename:split(Rel)),
        Dir = filename:join(Root, Rel),
        {ok, Limit} = file:read_file(filename:join(Dir, "pids.max")),
        {ok, Members} = file:read_file(filename:join(Dir, "cgroup.procs")),
        N = binary_to_integer(string:trim(Limit)),
        N > 0 andalso N =< ?TASKS andalso lists:member(Pid, binary:split(Members, <<"\n">>, [global]))
    catch
        error:_ -> false
    end.

stage_checkouts(Source, Dest) ->
    ok = copy(Source, Dest, false),
    ensure_ebins(Dest).

%% Standalone worker. Recompute the existing Workbench tree identity over
%% the exact bytes being staged, before making checkout ebin directories.
%% No candidate code has run and no cache mount is writable.
stage_cached(Source, Root, Profile, Cache) ->
    Out = filename:join(Root, <<"_build">>),
    {error,enoent} = file:read_link_info(Out),
    Copies = filename:join(Root, <<"_checkouts">>),
    {ok,Expected} = file:read_file(filename:join(Cache, <<"sources.sha256">>)),
    Expected = hash_tree(Source,Copies),
    ok = ensure_ebins(Copies),
    Prefix = case Profile of
        <<"compile">> -> <<"default/checkouts">>;
        <<"eunit">> -> <<"test/checkouts">>
    end,
    Seed = filename:join(Cache,<<"checkouts">>),
    Target = filename:join(Out,Prefix),
    ok = copy(Seed,Target,false),
    {ok,Apps} = file:list_dir(Seed),
    lists:foreach(fun(App) ->
        %% Only restamp compiler inputs for admitted checkouts. Untouched
        %% native dependencies, generated files and project code stay fresh.
        lists:foreach(fun(Sub) ->
            P = filename:join([Copies,App,Sub]),
            case filelib:is_dir(P) of true -> stamp(P,946684800); false -> ok end
        end,["src","include"]),
        stamp(filename:join(Target,App),946684802)
    end,Apps).

stamp(Dir,Seconds) ->
    {ok,Names} = file:list_dir_all(Dir),
    lists:foreach(fun(Name) ->
        P = filename:join(Dir,Name),
        case file:read_link_info(P) of
            {ok,#file_info{type=directory}} -> stamp(P,Seconds);
            {ok,#file_info{type=regular}} ->
                ok = file:write_file_info(P,#file_info{mtime=Seconds},[{time,posix}])
        end
    end,Names).

dependency_digest(Source) -> hash_tree(Source,undefined).

hash_tree(Source,Dest) ->
    case Dest of undefined -> ok; _ -> ok = file:make_dir(Dest) end,
    {ok,Entries} = file:list_dir_all(Source),
    Names = lists:sort([unicode:characters_to_binary(E) || E <- Entries]),
    sha([begin
        is_binary(N) andalso string:lowercase(N) =/= <<".git">> orelse
            throw({work_error, <<"Invalid dependency path or Git metadata">>}),
        P = filename:join(Source,N),
        Q = case Dest of undefined -> undefined; _ -> filename:join(Dest,N) end,
        Item = case file:read_link_info(P) of
            {ok,#file_info{type=directory}} -> [0,hash_tree(P,Q)];
            {ok,#file_info{type=regular,mode=M,size=S}} when S =< 128 bsl 20 ->
                {ok,Data} = file:read_file(P),
                Mode = case M band 8#111 of 0 -> 8#600; _ -> 8#700 end,
                case Q of
                    undefined -> ok;
                    _ -> ok = file:write_file(Q,Data,[exclusive]), ok = file:change_mode(Q,Mode)
                end,
                [1,integer_to_binary(Mode),sha(Data)];
            _ -> throw({work_error, <<"Invalid, linked or oversized dependency file">>})
        end,
        [N,0,Item]
    end || N <- Names]).

sha(Data) -> binary:encode_hex(crypto:hash(sha256,Data),lowercase).

%% The cache strips ebin and compiled artifacts. Some pre-compile hooks
%% (including aebytecode) run erlc -o ebin/ before Rebar creates it.
%% Prepare only immediate dependency roots in the disposable writable copy.
%% This helper must also work in the standalone verifier BEAM.
ensure_ebins(Checkouts) ->
    {ok, Names} = file:list_dir_all(Checkouts),
    lists:foreach(fun(Name) ->
        App = filename:join(Checkouts, Name),
        case file:read_link_info(App) of
            {ok, #file_info{type = directory}} ->
                Ebin = filename:join(App, <<"ebin">>),
                case file:make_dir(Ebin) of
                    ok -> ok;
                    {error, eexist} ->
                        {ok, #file_info{type = directory}} = file:read_link_info(Ebin),
                        ok;
                    {error, Why} -> error({cannot_create_checkout_ebin, Ebin, Why})
                end;
            {ok, #file_info{type = regular}} -> ok
        end
    end, Names).

copy(Source, Dest, Links) ->
    {ok, Info} = file:read_link_info(Source),
    case Info#file_info.type of
        directory ->
            ok = filelib:ensure_path(Dest),
            {ok, Names} = file:list_dir_all(Source),
            lists:foreach(fun(Name) -> copy(filename:join(Source, Name), filename:join(Dest, Name), Links) end,
                          Names);
        regular ->
            {ok, _} = file:copy(Source, Dest),
            ok = file:change_mode(Dest, Info#file_info.mode band 8#777);
        symlink when Links ->
            {ok, Target} = file:read_link_all(Source),
            ok = file:make_symlink(Target, Dest)
    end.

child(Executable, Args, Tail) ->
    halt(run_child(Executable, Args, Tail)).

run_child(Executable, Args, Tail) ->
    run_child(Executable, Args, Tail, []).

run_child(Executable, Args, Tail, Env) ->
    Port = open_port({spawn_executable, Executable},
                     [binary, exit_status, stderr_to_stdout, {args, Args},{env,Env}]),
    io:setopts(standard_io, [binary, {encoding, latin1}]),
    forward(Port, Tail).

forward(Port, Tail) ->
    receive
        {Port, {data, Data}} ->
            ok = file:write(standard_io, Data),
            forward(Port, summary_tail(Tail, Data));
        {Port, {exit_status, 0}} when is_binary(Tail) ->
            case eunit_passed(Tail) of
                true -> 0;
                false ->
                    io:put_chars("\nEUnit found no passing test summary. Check test selection and output.\n"),
                    1
            end;
        {Port, {exit_status, Status}} -> Status
    end.

%% Rebar can return zero for an empty suite. Inspect the bounded end of
%% the live stream, independent of the diagnostic log's truncation limit.
summary_tail(undefined, _) -> undefined;
summary_tail(Previous, Data) ->
    Bin = <<Previous/binary, Data/binary>>,
    binary:copy(binary:part(Bin, max(0, byte_size(Bin)-4096), min(4096, byte_size(Bin)))).

eunit_passed(Tail) ->
    Plain = re:replace(Tail, <<"(?:\\x1b|\\?)\\[[0-9;]*m">>, <<>>, [global, {return,binary}]),
    %% Ignore earlier output from build hooks when the final suite is empty.
    Pattern = <<"^[ \\t]*(?:[1-9][0-9]* tests?, 0 failures?|Test passed\\.|"
                "(?:All )?[1-9][0-9]* tests passed\\.)[ \\t\\r\\n]*\\z">>,
    re:run(Plain, Pattern, [multiline, {capture, none}]) =:= match.
