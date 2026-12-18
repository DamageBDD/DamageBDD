#!/usr/bin/env escript
%%! +S 2:2 +A 2
%% SPDX-License-Identifier: Apache-2.0
%% Exercise the real desktop stager on an isolated, simulated relx payload.
-mode(compile).
-include_lib("kernel/include/file.hrl").

main([]) ->
    Dir = filename:dirname(filename:absname(escript:script_name())),
    Erm = filename:dirname(filename:dirname(Dir)),
    Source = filename:dirname(filename:dirname(Erm)),
    Id = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Work = filename:absname(filename:join(os:getenv("TMPDIR", "/tmp"), "erm-stage-" ++ Id)),
    ok = file:make_dir(Work),
    try
        %% Staging normalizes the release directory to 0755. Keep its parent private.
        ok = file:change_mode(Work, 8#700),
        os:putenv("HOME", Work),
        os:putenv("ECAI_LOCATE_HOME", filename:join(Work, "index")),
        os:putenv("ERL_CRASH_DUMP", filename:join(Work, "erl_crash.dump")),
        Release = filename:join(Work, "test release"),
        fixture(Erm, Release),
        test_stage(Source, Erm, Release),
        io:put_chars("ERM desktop elocate staging checks passed.\n")
    after
        file:del_dir_r(Work)
    end.

test_stage(Source, Erm, Release) ->
    Stager = filename:join([Erm, "packaging", "desktop", "stage-release.escript"]),
    Stage = fun() -> command(os:find_executable("escript"), [Stager, Release, Source]) end,
    Target = filename:join(Release, "lib/erm-0.1.0/priv/locate/elocate"),
    Alias = filename:join(Release, "bin/elocate"),
    {1, Missing} = Stage(),
    true = binary:match(Missing, <<"missing_or_ambiguous_ecai_locate_client">>) =/= nomatch,
    {error, enoent} = file:read_link_info(Alias),
    Client = filename:join([Source, "apps", "ecai", "src", "ecai_locate.erl"]),
    Ebin = filename:join(Release, "lib/erm_pkg_graph-0.1.0/ebin"),
    ok = filelib:ensure_path(Ebin),
    {ok, ecai_locate} = compile:file(Client, [{outdir, Ebin}, report_errors, warnings_as_errors]),
    Before = check_stage(Stage, Target, Alias),
    After = check_stage(Stage, Target, Alias),
    true = Before =/= After,
    ok = file:write_file(Target, <<"unmanaged command">>),
    {1, Refused} = Stage(),
    true = binary:match(Refused, <<"native_elocate_build_failed">>) =/= nomatch,
    {ok, <<"unmanaged command">>} = file:read_file(Target).

check_stage(Stage, Target, Alias) ->
    {0, _} = Stage(),
    {ok, "../lib/erm-0.1.0/priv/locate/elocate"} = file:read_link(Alias),
    {ok, #file_info{type = regular, mode = Mode, inode = Inode}} = file:read_link_info(Target),
    8#755 = Mode band 8#777,
    {ok, <<127, "ELF", _/binary>>} = file:read_file(Target),
    {0, Info} = command(Alias, ["--native-info"]),
    #{<<"implementation">> := <<"elocate-native">>, <<"postings">> := 1} = json:decode(Info),
    Inode.

%% Unrelated modules and executables only satisfy the stager's existence and
%% mode checks. Nothing in the fixture is launched except the staged elocate.
fixture(Erm, Release) ->
    put_file(Release, "releases/start_erl.data", "1.2.3 0.1.0"),
    put_file(Release, "releases/0.1.0/start.script",
             "{script,{\"fixture\",\"1\"},[{primLoad,[yamerl_constr]}]}.\n"),
    Boot = {script, {"fixture","1"},
            [{apply,{application,start_boot,[App,permanent]}} || App <- [kernel,stdlib]]},
    put_file(Release, "releases/0.1.0/start_clean.boot", term_to_binary(Boot)),
    lists:foreach(fun(Name) -> put_file(Release, Name, <<>>) end,
        ["lib/yamerl-0.10.0/ebin/yamerl.app", "lib/erm-0.1.0/ebin/erm.app",
         "share/erm-user/systemd/user/erm-user.service"]),
    lists:foreach(fun(File) ->
        Module = filename:basename(File, ".erl"),
        put_file(Release, "lib/erm-0.1.0/ebin/" ++ Module ++ ".beam", <<>>)
    end, filelib:wildcard("src/*.erl", Erm)),
    lists:foreach(fun(Name) ->
        put_file(Release, Name, <<>>),
        ok = file:change_mode(filename:join(Release, Name), 8#755)
    end, ["bin/erm-user", "erts-1.2.3/bin/erlexec", "erts-1.2.3/bin/beam.smp",
          "erts-1.2.3/bin/run_erl", "erts-1.2.3/bin/to_erl", "lib/erm-0.1.0/priv/erm_tty_owner",
          "lib/erm-0.1.0/priv/erm_greetd_auth", "lib/erm-0.1.0/priv/bin/gtknode4"]),
    Priv = filename:join(Release, "lib/erm-0.1.0/priv"),
    lists:foreach(fun(Name) ->
        copy_asset(filename:join([Erm, "priv", Name]), filename:join(Priv, Name))
    end, ["menu.css", "portal.css", "desk", "shop", "applications", "tmux", "erm_gym",
          "herbstluftwm", "bin/erm_tmux_server"]),
    {ok, Desktop} = file:read_file(filename:join(Priv, "applications/erm-locate.desktop")),
    true = lists:member(<<"Exec=erm locate">>, binary:split(Desktop, <<"\n">>, [global])).

put_file(Root, Name, Bytes) ->
    Path = filename:join(Root, Name),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, Bytes).

copy_asset(Source, Dest) ->
    case file:read_link_info(Source) of
        {ok, #file_info{type = directory}} ->
            {ok, Entries} = file:list_dir(Source),
            lists:foreach(fun(N) ->
                copy_asset(filename:join(Source, N), filename:join(Dest, N))
            end, Entries);
        {ok, #file_info{type = regular, mode = Mode}} ->
            ok = filelib:ensure_dir(Dest),
            {ok, _} = file:copy(Source, Dest),
            ok = file:change_mode(Dest, Mode band 8#777)
    end.

command(Exe, Args) ->
    Port = open_port({spawn_executable, Exe},
                     [binary, exit_status, stderr_to_stdout, {args, Args}]),
    collect(Port, []).

collect(Port, Acc) ->
    receive
        {Port, {data, Chunk}} -> collect(Port, [Chunk | Acc]);
        {Port, {exit_status, Code}} -> {Code, iolist_to_binary(lists:reverse(Acc))}
    end.
