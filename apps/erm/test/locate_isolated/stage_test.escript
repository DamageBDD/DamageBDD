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
    %% The CLI can work with beams on disk, but a desktop running in
    %% embedded mode must have the worker supervisor in its boot graph.
    {1, Incomplete} = Stage(),
    true = binary:match(Incomplete, <<"work_module_missing_from_boot">>) =/= nomatch,
    Work = [erm_work_sup,erm_work_control,erm_work_service,erm_work_poller,erm_work_worker,
            erm_work_build_cache],
    Merge = [ecai_semantic_merge,ecai_merge_forms,ecai_merge_clauses,ecai_merge_structured,
             ecai_index_job_codec],
    lists:foreach(fun(M) ->
        put_file(Release,"lib/erm_pkg_graph-0.1.0/ebin/" ++ atom_to_list(M) ++ ".beam",<<>>)
    end,Merge),
    Lab = [erm_launcher_catalog,erm_robotics_sup,erm_robotics_app,erm_robotics_view,
           erm_robotics_kit,erm_robotics_trial,erm_robotics_journal,erm_robotics_live,erm_robotics_link],
    Boot = {script,{"fixture","1"},[{primLoad,[yamerl_constr,erm_cli] ++ Work ++ Merge ++ Lab}]},
    put_file(Release,"releases/0.1.0/start.script",io_lib:format("~tp.~n",[Boot])),
    Before = check_stage(Stage, Target, Alias),
    true = filelib:is_regular(filename:join(Release,"share/erm-user/erm_work_node.md")),
    After = check_stage(Stage, Target, Alias),
    true = Before =/= After,
    %% An incremental relx build can replace the app's priv tree and
    %% leave the previously staged command in bin.
    {ok, Current} = file:read_link(Alias),
    ok = file:delete(Target),
    ok = file:del_dir(filename:dirname(Target)),
    {ok, Current} = file:read_link(Alias),
    {error, enoent} = file:read_file_info(Alias),
    Rebuilt = check_stage(Stage, Target, Alias),
    %% A version bump can also leave a link to a removed ERM app.
    Previous = "../lib/erm-0.0.9/priv/locate/elocate",
    ok = file:delete(Alias),
    ok = file:make_symlink(Previous, Alias),
    {error, enoent} = file:read_file_info(Alias),
    %% A failed compile must leave both the old alias and current helper intact.
    Compiler = os:getenv("CC"),
    try
        true = os:putenv("CC", filename:join(Release, "missing-compiler")),
        {1, Failed} = Stage(),
        true = binary:match(Failed, <<"native_elocate_build_failed">>) =/= nomatch,
        {ok, Previous} = file:read_link(Alias),
        {ok, #file_info{type = regular, inode = Rebuilt}} = file:read_link_info(Target)
    after
        case Compiler of
            false -> os:unsetenv("CC");
            _ -> os:putenv("CC", Compiler)
        end
    end,
    check_stage(Stage, Target, Alias),
    check_conflicts(Stage, Release, Alias, Previous),
    {ok, Current} = file:read_link(Alias),
    ok = file:write_file(Target, <<"unmanaged command">>),
    {1, Refused} = Stage(),
    true = binary:match(Refused, <<"native_elocate_build_failed">>) =/= nomatch,
    {ok, <<"unmanaged command">>} = file:read_file(Target).

check_conflicts(Stage, Release, Alias, Previous) ->
    {ok, Current} = file:read_link(Alias),
    %% An identical stale target under a different command is unrelated.
    refuse_link(Stage, filename:join(Release, "bin/other"), Previous),
    ok = file:delete(Alias),
    refuse_link(Stage, Alias, "../lib/other-0.0.9/priv/locate/elocate"),
    refuse_link(Stage, Alias, "../lib/erm-0.0.9/priv/locate/other"),
    refuse_link(Stage, Alias, "../lib/erm-0.1.0/priv/menu.css"),
    Outside = filename:join(filename:dirname(Release), "outside"),
    ok = file:write_file(Outside, <<"outside">>),
    ok = file:change_mode(Outside, 8#600),
    refuse_link(Stage, Alias, "../../outside"),
    refuse_link(Stage, Alias, Outside),
    {ok, <<"outside">>} = file:read_file(Outside),
    {ok, #file_info{mode = Mode}} = file:read_file_info(Outside),
    8#600 = Mode band 8#777,
    %% An old alias with a live target still belongs to that installation.
    Old = "lib/erm-0.0.9/priv/locate/elocate",
    put_file(Release, Old, <<"old command">>),
    refuse_link(Stage, Alias, Previous),
    {ok, <<"old command">>} = file:read_file(filename:join(Release, Old)),
    ok = file:write_file(Alias, <<"local command">>),
    {1, _} = Stage(),
    {ok, <<"local command">>} = file:read_file(Alias),
    ok = file:delete(Alias),
    ok = file:make_symlink(Current, Alias).

refuse_link(Stage, Path, Link) ->
    ok = file:make_symlink(Link, Path),
    {1, _} = Stage(),
    {ok, Link} = file:read_link(Path),
    ok = file:delete(Path).

check_stage(Stage, Target, Alias) ->
    case Stage() of
        {0, _} -> ok;
        {Code, Output} -> error({staging_failed, Code, binary_to_list(Output)})
    end,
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
    end, ["menu.css", "portal.css", "chat", "desk", "shop", "applications", "tmux", "erm_gym",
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
