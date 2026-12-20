#!/usr/bin/env escript
%%! +S 4:4 -noinput -start_epmd false
%% escript apps/erm/bench/work_build_cache.escript [rounds [trusted-jsx-source-dir]]
%% escript apps/erm/bench/work_build_cache.escript --mixed [rounds]
%% escript apps/erm/bench/work_build_cache.escript --sandbox
%% Real Rebar and Workbench internals, local synthetic Git repository, no network.
%% Uses a private fixed path instead of Bubblewrap to keep compiler paths stable.
%% Only run with a trusted checkout and trusted tools. The optional JSX path
%% supplies src/ only. It is never downloaded.
-mode(compile).
-include_lib("kernel/include/file.hrl").
-import(filename, [join/2]).
-define(COUNT, 75).

main([]) -> main(["5"]);
main(["--sandbox"]) -> with_fixture(fun sandbox_check/1);
main(["--mixed"]) -> main(["1",mixed]);
main(["--mixed",Rounds]) -> main([Rounds,mixed]);
main([Rounds]) -> main([Rounds, undefined]);
main([Rounds, JSX]) ->
    N = list_to_integer(Rounds),
    true = N >= 1 andalso N =< 100,
    with_fixture(fun(Root) -> benchmark(Root,N,JSX) end);
main(_) -> error("usage: work_build_cache.escript [rounds [trusted-jsx-source-dir]] | --mixed [rounds] | --sandbox").

with_fixture(Run) ->
    App = filename:dirname(filename:dirname(filename:absname(escript:script_name()))),
    Tmp = filename:absname(os:getenv("TMPDIR", "/tmp")),
    Path = join(Tmp, "erm-build-bench-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16)))),
    ok = file:make_dir(Path),
    try
        ok = file:change_mode(Path, 8#700),
        load_modules(App, Path),
        Root = erm_work_os:realpath(Path),
        setup_env(Root),
        Run(Root)
    after
        ok = file:del_dir_r(Path)
    end.

benchmark(Root,N,JSX) ->
    Rebar = case os:find_executable("rebar3") of
        false -> error(missing_rebar3);
        R -> filename:absname(R)
    end,
    {0, Version} = rebar(Rebar, Root, ["version"]),
    Tools = toolchain_reader(Root, Rebar),
    Repo = join(Root, "repo"),
    Build = join(Root, "build"),
    {Main, Deps, Apps, Count} = fixture(Repo, JSX),
    Context = #{root => Root, repo => Repo, main => Main, build => Build,
                deps => Deps, rebar => Rebar, tools => Tools, count => Count},
    Results = [profile(Context, P, N) || P <- [<<"compile">>, <<"eunit">>]],
    case JSX of
        mixed -> [#{gzip_beams := ?COUNT},#{gzip_beams := ?COUNT}] = Results;
        _ -> ok
    end,
    Failure = failure_control(Context, Main),
    Report = #{schema => <<"erm-work-dependency-bench/v1">>, rounds => N,
               otp => list_to_binary(erlang:system_info(system_version)),
               rebar => string:trim(Version), rebar_sha256 => erm_work_os:digest(read(Rebar)),
               offline => true, schedulers => 4, bubblewrap => false,
               deps => Apps, dependency_modules => Count, results => Results,
               changed_candidate_control => Failure},
    io:put_chars([json:encode(Report), $\n]).

%% Separate integration smoke test. Use the real Workbench warm and verify
%% commands with mandatory Bubblewrap. A missing prerequisite fails the test.
sandbox_check(Root) ->
    true = os:putenv("ERM_WORK_BUILD_CACHE","1"),
    Repo = join(Root,"repo"),
    {Main,_,_,Count} = fixture(Repo,undefined),
    P = <<"eunit">>,
    #{<<"beams">> := Count} = erm_work_build_cache:warm(Repo,P),
    Cold = join(Root,"clean.log"),
    Hit = join(Root,"hit.log"),
    Fail = join(Root,"fail.log"),
    try
        true = erm_work_verify:run_clean(Repo,Main,P,Cold),
        {_,_} = binary:match(read(Cold),<<"{miss,final_integration}">>),
        true = erm_work_verify:run(Repo,Main,P,Hit),
        {_,_} = binary:match(read(Hit),<<"{hit,">>),
        true = erm_work_verify:eunit_passed(read(Hit)),
        git(Repo,["checkout","-qb","candidate"]),
        candidate(Repo,2),
        Changed = commit(Repo),
        false = erm_work_verify:run(Repo,Changed,P,Fail),
        {_,_} = binary:match(read(Fail),<<"{hit,">>),
        {_,_} = binary:match(read(Fail),<<"1 failures">>),
        io:put_chars("Sandbox checks passed for a clean build, cache hit and failing candidate.\n")
    catch C:R:S ->
        [io:put_chars(standard_error,Data) || File <- [Cold,Hit,Fail], {ok,Data} <- [file:read_file(File)]],
        erlang:raise(C,R,S)
    end.

load_modules(App, Path) ->
    Sources = [join(join(App, "src"), M ++ ".erl") || M <-
        ["erm_work_os","erm_work_git","erm_work_deps","erm_work_verify","erm_work_build_cache"]],
    Codec = join(filename:dirname(App), "ecai/src/ecai_index_job_codec.erl"),
    true = code:add_patha(Path),
    lists:foreach(fun(File) ->
        {ok, M} = compile:noenv_file(File, [report, warnings_as_errors, {d,'TEST'}, {outdir,Path}]),
        {module, M} = code:load_abs(join(Path, atom_to_list(M)))
    end, [Codec | Sources]).

setup_env(Root) ->
    lists:foreach(fun({Name, Subdir}) ->
        Dir = join(Root, Subdir),
        ok = erm_work_os:mkdir(Dir),
        true = os:putenv(Name, binary_to_list(Dir))
    end, [{"HOME","home"}, {"XDG_STATE_HOME","state"}, {"XDG_CONFIG_HOME","config"},
          {"XDG_CACHE_HOME","cache"}, {"TMPDIR","tmp"}]),
    os:unsetenv("ERM_WORK_DEPS").

rebar(Exe, Dir, Args) ->
    Keep = ["PATH","HOME","XDG_CONFIG_HOME","XDG_CACHE_HOME","TMPDIR","LANG"],
    Env = maps:from_list([{K,false} || {K,_} <- os:env(), not lists:member(K,Keep)] ++
                         [{"REBAR_OFFLINE","1"},{"REBAR_COLOR","none"},{"ERM_NATIVE_VOICE","0"},
                          {"ERL_FLAGS","+S 4:4"}]),
    erm_work_os:run(Exe, Args, #{cwd => Dir, env => maps:to_list(Env),timeout => 300000}).

%% The binaries need not live in one prefix on the benchmark host. Exercise
%% the production fingerprint reader on the actual compiler and tools at
%% every restore. Only the locations differ from a system /usr installation.
toolchain_reader(Root, Rebar) ->
    Bin = join(Root, "tools"),
    ok = erm_work_os:mkdir(Bin),
    lists:foreach(fun({Name, Path}) ->
        ok = file:make_symlink(Path, join(Bin, Name))
    end, [{"rebar3", Rebar}, {"erl", os:find_executable("erl")},
          {"escript", os:find_executable("escript")}]),
    fun() -> erm_work_build_cache:toolchain(Bin, [list_to_binary(code:root_dir())]) end.

fixture(Repo, JSX) ->
    ok = erm_work_os:mkdir(Repo),
    git(Repo, ["init","-q","-b","main"]),
    Names = [<<"codec_alpha">>, <<"codec_beta">>],
    Apps = maps:from_list([{N, <<"1.0.0">>} || N <- Names] ++
                          [{<<"jsx">>, <<"3.1.0">>} || is_list(JSX)]),
    Specs = [io_lib:format("{~s,\"~s\"}", [Name,V]) || {Name,V} <- lists:sort(maps:to_list(Apps))],
    write(join(Repo, "rebar.config"), ["{deps,[", lists:join(",",Specs), "]}.\n",
                                       "{erl_opts,[debug_info]}.\n"]),
    write(join(Repo, "rebar.lock"), "[].\n"),
    write(join(Repo, "apps/probe/src/probe.app.src"),
          "{application,probe,[{vsn,\"1.0.0\"},{applications,[kernel,stdlib,codec_alpha,codec_beta]}]}.\n"),
    candidate(Repo, 1),
    Main = commit(Repo),
    Base = erm_work_deps:cache(Repo, erm_work_deps:inputs(Repo, Main)),
    ok = erm_work_os:mkdir(Base),
    Tmp = join(Base, "fixture"),
    Dir = join(Tmp, "bundle/sources"),
    ok = erm_work_os:mkdir(filename:dirname(Dir)),
    ok = erm_work_os:mkdir(Dir),
    lists:foreach(fun(Name) -> dependency(join(Dir, Name), Name) end, Names),
    Optional = case JSX of
        undefined -> 0;
        mixed ->
            write(join(Dir,"codec_alpha/rebar.config"),"{erl_opts,[compressed,debug_info]}.\n"),
            0;
        _ -> copy_jsx(JSX, join(Dir, "jsx/src"))
    end,
    #{<<"sources">> := Deps} = erm_work_deps:publish(Base, Tmp, Main, Apps),
    {Main, Deps, Apps, ?COUNT * length(Names) + Optional}.

copy_jsx(Src, Dest) ->
    Root = join(Src, "src"),
    Files = lists:append([filelib:wildcard(G, Root) || G <- ["*.erl","*.hrl","*.app.src"]]),
    true = lists:member("jsx.app.src", Files),
    lists:foreach(fun(F) ->
        {ok,#file_info{type=regular}} = file:read_link_info(join(Root,F)),
        write(join(Dest, F), read(join(Root, F)))
    end, Files),
    length([F || F <- Files, filename:extension(F) =:= ".erl"]).

dependency(Dir, Name) ->
    Src = join(Dir, "src"),
    write(join(Src, <<Name/binary,".app.src">>),
          ["{application,",Name,",[{vsn,\"1.0.0\"},{applications,[kernel,stdlib]}]}.\n"]),
    write(join(Dir, "include/packet.hrl"), "-define(MASK, 16#ffff).\n"),
    lists:foreach(fun(I) ->
        M = <<Name/binary, "_", (integer_to_binary(I))/binary>>,
        write(join(Src, <<M/binary,".erl">>), [
            "-module(",M,").\n-include(\"packet.hrl\").\n-export([decode/1, encode/1]).\n",
            "-define(KEY, ",integer_to_binary(I),").\n",
            "encode(Items) -> iolist_to_binary([frame(Tag, Values) || {Tag,Values} <- Items]).\n",
            "frame(Tag, Values) ->\n",
            "    Body = << <<((V bxor ?KEY) band ?MASK):16>> || V <- Values >>,\n",
            "    <<Tag:8, (byte_size(Body)):16, Body/binary>>.\n",
            "decode(Bin) -> decode(Bin, []).\n",
            "decode(<<>>, Acc) -> lists:reverse(Acc);\n",
            "decode(<<Tag:8, N:16, Body:N/binary, T/binary>>, Acc) when N rem 2 =:= 0 ->\n",
            "    Values = [V bxor ?KEY || <<V:16>> <= Body],\n",
            "    decode(T, [{Tag, Values}|Acc]);\n",
            "decode(_, _) -> error(bad_frame).\n"
        ])
    end, lists:seq(1,?COUNT)).

candidate(Repo, Expected) ->
    write(join(Repo,"apps/probe/src/probe.erl"), [
        "-module(probe).\n-include_lib(\"eunit/include/eunit.hrl\").\n",
        "codec_test() ->\n",
        "    Frames = [{1,[0,123,65535]}, {2,[]}],\n",
        "    ?assertEqual(Frames, codec_alpha_1:decode(codec_alpha_1:encode(Frames))),\n",
        "    ?assertEqual(Frames, codec_beta_75:decode(codec_beta_75:encode(Frames))),\n",
        "    ok = file:write_file(\"test-ran\", <<\"executed\">>),\n",
        "    ?assertEqual(",integer_to_binary(Expected),", length(codec_alpha_1:decode(<<0,0,0>>))).\n"
    ]).

commit(Repo) ->
    git(Repo,["add","--all"]),
    git(Repo,["-c","user.name=ERM test","-c","user.email=erm@example.invalid",
              "commit","-qm","Benchmark fixture"]),
    erm_work_git:oid(Repo, <<"HEAD">>).

git(Repo, Args) -> erm_work_git:git(Repo, Args).

profile(C=#{repo:=Repo, main:=Main, deps:=Deps, build:=Build, rebar:=Exe, tools:=Tools,
            count:=Count}, Profile, N) ->
    Runner = fun(Dir, Args) ->
        ok = file:rename(Dir, Build),
        try
            case rebar(Exe, Build, Args) of
                {0,_} = OK -> OK;
                {Status,Log} = Error ->
                    io:format(standard_error,"Rebar3 exited ~B~n~ts~n",[Status,Log]), Error
            end
        after ok = file:rename(Build, Dir) end
    end,
    Start = now_us(),
    #{<<"beams">> := Count, <<"bytes">> := Bytes, <<"gzip_beams">> := Gzip, <<"skipped_beams">> := 0} =
        erm_work_build_cache:seed(Repo, Main, Deps, Profile, Tools, Runner),
    SeedUs = now_us()-Start,
    Trials = [pair(C, Profile, I) || I <- lists:seq(1, N)],
    Cold = median([maps:get(total_us, maps:get(cold, T)) || T <- Trials]),
    Hit = median([maps:get(total_us, maps:get(restored, T)) || T <- Trials]),
    #{profile => Profile, seed_us => SeedUs, seed_bytes => Bytes, gzip_beams => Gzip,
      cold_median_us => Cold, restored_median_us => Hit, speedup => Cold/Hit,
      every_beam_equal => true, pairs => Trials}.

pair(#{main:=Commit, count:=Count}=C, P, I) ->
    Order = case I rem 2 of 1 -> [cold,restored]; 0 -> [restored,cold] end,
    Runs = maps:from_list([{K,job(C,Commit,P,K,pass)} || K <- Order]),
    #{cold := {#{dependency_writes := Count}=Cold, Hashes},
      restored := {#{dependency_writes := 0}=Restored, Hashes}} = Runs,
    #{round => I, first => hd(Order), cold => Cold, restored => Restored,
      output_sha256 => erm_work_os:digest(term_to_binary(lists:sort(maps:to_list(Hashes))))}.

failure_control(C=#{repo:=Repo}, Main) ->
    git(Repo, ["checkout","-qb","candidate"]),
    candidate(Repo, 2),
    Commit = commit(Repo),
    true = Commit =/= Main,
    {Metrics,_} = job(C, Commit, <<"eunit">>, restored, fail),
    Metrics#{failed_test_detected => true}.

job(C=#{root:=Root, build:=Build}, Commit, P, Mode, Expected) ->
    Dest = join(Root, "restore"),
    ok = erm_work_os:mkdir(Build),
    try timed(C, Commit, P, Mode, Expected, Dest)
    after
        ok = file:del_dir_r(Build),
        case file:del_dir_r(Dest) of ok -> ok; {error,enoent} -> ok end
    end.

timed(#{repo:=Repo, build:=Build, rebar:=Exe, tools:=Tools, count:=Count},
      Commit, Profile, Mode, Expected, Dest) ->
    T0 = now_us(),
    Deps = erm_work_deps:lookup(Repo, Commit),
    T1 = now_us(),
    case Mode of
        cold -> ok;
        restored ->
            {hit, Count, _} = erm_work_build_cache:restore(Repo, Commit, Deps, Profile, Tools, Dest)
    end,
    T2 = now_us(),
    ok = erm_work_verify:snapshot(Repo, Commit, Build),
    case Mode of
        cold -> ok = erm_work_verify:stage_checkouts(Deps, join(Build,"_checkouts"));
        restored -> ok = erm_work_verify:stage_cached(Deps,Build,Profile,Dest)
    end,
    T3 = now_us(),
    {Status, Output} = rebar(Exe, Build, [Profile]),
    End = now_us(),
    verify_command(Profile, Expected, Status, Output, Build),
    Dir = binary_to_list(Build),
    DepFiles = filelib:wildcard("_build/*/checkouts/*/ebin/*.beam", Dir),
    AppFiles = filelib:wildcard("_build/*/lib/*/ebin/*.beam", Dir),
    Count = length(DepFiles),
    true = lists:any(fun(F) -> filename:basename(F) =:= "probe.beam" end, AppFiles),
    Hashes = maps:from_list([{F, erm_work_os:digest(read(join(Dir,F)))} || F <- DepFiles ++ AppFiles]),
    Metrics = #{total_us => End-T0, lookup_validate_us => T1-T0, restore_us => T2-T1,
                snapshot_stage_us => T3-T2, rebar_us => End-T3, exit_code => Status,
                dependency_writes => length([F || F <- DepFiles, rewritten(join(Dir,F))]),
                project_beams => length(AppFiles), dependency_beams => Count},
    {Metrics, Hashes}.

%% The restored files carry a fixed stamp in 2000. Normal compiler writes
%% always have current wall-clock time, including byte-identical rewrites.
rewritten(F) ->
    {ok, #file_info{mtime = M}} = file:read_file_info(F, [{time,posix}]),
    M =/= 946684802.

verify_command(<<"compile">>, pass, 0, _, _) -> ok;
verify_command(<<"eunit">>, Expected, Code, Out, Dir) ->
    <<"executed">> = read(join(Dir, "test-ran")),
    case {Expected, Code} of
        {pass,0} -> true = erm_work_verify:eunit_passed(Out);
        {fail,N} when N =/= 0 -> true = binary:match(Out, <<"1 failures">>) =/= nomatch;
        _ -> error({unexpected_eunit_result, Code, Out})
    end;
verify_command(_, _, Code, Out, _) -> error({unexpected_rebar_result, Code, Out}).

median(L) ->
    Sorted = lists:sort(L),
    N = length(L),
    (lists:nth((N+1) div 2, Sorted) + lists:nth((N+2) div 2, Sorted)) / 2.
now_us() -> erlang:monotonic_time(microsecond).
read(P) -> {ok, B} = file:read_file(P), B.
write(P, Data) -> ok = filelib:ensure_dir(P), ok = file:write_file(P, Data).
