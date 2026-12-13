-module(damage_reload_tests).
-include_lib("eunit/include/eunit.hrl").

release_default_disabled_test() ->
    ?assertEqual(disabled, damage_reload_config:normalize([], undefined)),
    ?assertEqual(disabled, damage_reload_config:normalize([{enabled, dev}], undefined)),
    ?assertEqual(disabled, damage_reload_config:normalize([{enabled, false}], "/tmp")),
    ?assertMatch({error, _}, damage_reload_config:normalize(#{enabled => true}, undefined)),
    ?assertMatch(
        {error, _}, damage_reload_config:normalize([{enabled, true}, {enabled, false}], undefined)
    ),
    ?assertMatch({error, _}, damage_reload_config:normalize([{enable, true}], undefined)).

source_allowlist_required_test() ->
    with_dir(fun(Dir) ->
        Base = [{enabled, true}, {mode, sources}, {source_dirs, [Dir]}],
        ?assertMatch({error, _}, damage_reload_config:normalize(Base, undefined)),
        ?assertMatch(
            {ok, _},
            damage_reload_config:normalize(Base ++ [{modules, [reload_fixture_a]}], undefined)
        ),
        ?assertMatch(
            {error, _},
            damage_reload_config:normalize(Base ++ [{modules, [damage_reload]}], undefined)
        ),
        ?assertMatch(
            {error, _},
            damage_reload_config:normalize(
                Base ++ [{modules, [reload_fixture_a]}, {retry_ms, 0}], undefined
            )
        )
    end).

poll_watcher_configuration_test() ->
    with_dir(fun(Dir) ->
        Special = filename:join(Dir, "operator's sources"),
        ok = file:make_dir(Special),
        Base = [{enabled, true}, {mode, sources}, {source_dirs, [Special]},
                {modules, [reload_fixture_a]}],
        ?assertMatch({error, _}, damage_reload_config:normalize(Base, undefined)),
        ?assertMatch({ok, #{watcher := poll}}, damage_reload_config:normalize(
            Base ++ [{watcher, poll}], undefined)),
        ?assertMatch({error, _}, damage_reload_config:normalize(
            Base ++ [{watcher, false}], undefined))
    end).

rebar_build_inputs_are_fingerprinted_without_root_walk_test() ->
    with_dir(fun(Dir) ->
        Src = filename:join([Dir, "apps", "erm", "src"]),
        ok = filelib:ensure_dir(filename:join(Src, "unused")),
        Rebar = filename:join(Dir, "rebar.config"),
        Script = filename:join(Dir, "rebar.config.script"),
        Lock = filename:join(Dir, "rebar.lock"),
        App = filename:join(Src, "erm.app.src"),
        ok = file:write_file(Rebar, <<"{deps, []}.\n">>),
        ok = file:write_file(App, <<"{application, erm, []}.\n">>),
        %% A root-level source must never be recursively picked up merely
        %% because the known Rebar build files live alongside it.
        Outside = filename:join(Dir, "unrelated.erl"),
        ok = file:write_file(Outside, <<"ignored">>),
        {ok, Cfg} = damage_reload_config:normalize(
            [{enabled, true}, {mode, rebar}, {root, Dir}, {apps, [erm]},
             {watcher, poll}], undefined),
        ?assertNot(lists:member(Dir, maps:get(watch_dirs, Cfg))),
        F0 = damage_reload_build:snapshot(Cfg),
        ?assertEqual(false, lists:keymember(Outside, 1, F0)),
        ?assertEqual({Script, missing}, lists:keyfind(Script, 1, F0)),
        ?assertEqual({Lock, missing}, lists:keyfind(Lock, 1, F0)),
        ?assert(damage_reload_build:interesting(Rebar, Cfg)),
        ?assert(damage_reload_build:interesting(App, Cfg)),
        ok = file:write_file(Rebar, <<"{deps, []}.\n{erl_opts, [debug_info]}.\n">>),
        F1 = damage_reload_build:snapshot(Cfg),
        ?assertNotEqual(F0, F1),
        ok = file:write_file(Script, <<"CONFIG.\n">>),
        F2 = damage_reload_build:snapshot(Cfg),
        ?assertNotEqual(F1, F2),
        ok = file:write_file(Lock, <<"[].\n">>),
        F3 = damage_reload_build:snapshot(Cfg),
        ?assertNotEqual(F2, F3),
        ok = file:delete(Script),
        ?assertNotEqual(F3, damage_reload_build:snapshot(Cfg))
    end).

path_components_test() ->
    ?assert(damage_reload_config:within("/tmp/src/a.erl", "/tmp/src")),
    ?assertNot(damage_reload_config:within("/tmp/src-extra/a.erl", "/tmp/src")),
    ?assertError({absolute_path_required, "src"}, damage_reload_config:path("src")).

symlink_parent_resolution_test() ->
    with_dir(fun(Dir) ->
        Outside = filename:join(Dir, "outside"),
        Root = filename:join(Dir, "root"),
        Child = filename:join(Outside, "child"),
        ok = file:make_dir(Outside),
        ok = file:make_dir(Root),
        ok = file:make_dir(Child),
        Link = filename:join(Root, "link"),
        ok = file:make_symlink(Child, Link),
        ?assertEqual(Outside, damage_reload_config:path(Link ++ "/.."))
    end).

compile_failure_retains_entire_batch_test() ->
    with_dir(fun(Dir) ->
        Cfg = config(Dir, [reload_fixture_a, reload_fixture_b]),
        write_module(Dir, reload_fixture_a, 1),
        write_module(Dir, reload_fixture_b, 1),
        {candidate, Fp, Objects} = damage_reload_build:prepare(Cfg, undefined, none, true),
        ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, Objects)),
        write_module(Dir, reload_fixture_a, 2),
        ok = file:write_file(filename:join(Dir, "reload_fixture_b.erl"), <<"not erlang!\n">>),
        ?assertMatch({failed, _, _}, damage_reload_build:prepare(Cfg, Fp, none, false)),
        ?assertEqual(1, reload_fixture_a:value()),
        ?assertEqual(1, reload_fixture_b:value())
    end).

header_change_recompiles_test() ->
    with_dir(fun(Dir) ->
        Cfg = config(Dir, [reload_fixture_a]),
        Header = filename:join(Dir, "value.hrl"),
        Source = filename:join(Dir, "reload_fixture_a.erl"),
        ok = file:write_file(Header, <<"-define(VALUE, 1).\n">>),
        ok = file:write_file(
            Source,
            <<"-module(reload_fixture_a).\n-include(\"value.hrl\").\n-export([value/0]).\nvalue() -> ?VALUE.\n">>
        ),
        {candidate, Fp1, O1} = damage_reload_build:prepare(Cfg, undefined, none, true),
        ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, O1)),
        ok = file:write_file(Header, <<"-define(VALUE, 2).\n">>),
        {candidate, Fp2, O2} = damage_reload_build:prepare(Cfg, Fp1, none, false),
        ?assertNotEqual(Fp1, Fp2),
        ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, O2)),
        ?assertEqual(2, reload_fixture_a:value()),
        ?assertEqual([], filelib:wildcard(filename:join(Dir, "*.beam")))
    end).

on_load_is_not_executed_test() ->
    with_dir(fun(Dir) ->
        Cfg = config(Dir, [reload_fixture_a, reload_fixture_b]),
        write_module(Dir, reload_fixture_a, 1),
        write_module(Dir, reload_fixture_b, 1),
        {candidate, Fp, O1} = damage_reload_build:prepare(Cfg, undefined, none, true),
        ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, O1)),
        write_module(Dir, reload_fixture_a, 2),
        ok = file:write_file(
            filename:join(Dir, "reload_fixture_b.erl"),
            <<
                "-module(reload_fixture_b).\n-on_load(init/0).\n-export([value/0]).\n"
                "init() -> persistent_term:put(reload_fixture_on_load, ran), ok.\nvalue() -> 2.\n"
            >>
        ),
        {candidate, _, O2} = damage_reload_build:prepare(Cfg, Fp, none, false),
        ?assertMatch({error, _}, damage_reload_build:publish(Cfg, O2)),
        ?assertEqual(not_run, persistent_term:get(reload_fixture_on_load, not_run)),
        ?assertEqual(1, reload_fixture_a:value()),
        ?assertEqual(1, reload_fixture_b:value())
    end).

busy_old_code_defers_atomic_batch_test() ->
    with_dir(fun(Dir) ->
        Cfg = config(Dir, [reload_fixture_a, reload_fixture_b]),
        write_module(Dir, reload_fixture_a, 1),
        write_module(Dir, reload_fixture_b, 1),
        {candidate, _, O1} = damage_reload_build:prepare(Cfg, undefined, none, true),
        ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, O1)),
        Parent = self(),
        {Pid, Mon} = spawn_monitor(fun() -> reload_fixture_a:hold(Parent) end),
        receive
            {holding, Pid} -> ok
        after 1000 -> error(fixture_did_not_start)
        end,
        try
            write_module(Dir, reload_fixture_a, 2),
            {candidate, _, O2} = damage_reload_build:prepare(Cfg, undefined, none, true),
            ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, O2)),
            write_module(Dir, reload_fixture_a, 3),
            write_module(Dir, reload_fixture_b, 2),
            {candidate, Fp3, O3} = damage_reload_build:prepare(Cfg, undefined, none, true),
            ?assertMatch({deferred, [reload_fixture_a]}, damage_reload_build:publish(Cfg, O3)),
            ?assert(is_process_alive(Pid)),
            ?assertEqual(2, reload_fixture_a:value()),
            ?assertEqual(1, reload_fixture_b:value()),
            Pid ! stop,
            receive
                {'DOWN', Mon, process, Pid, normal} -> ok
            after 1000 -> error(fixture_did_not_stop)
            end,
            ?assertEqual(
                {candidate, Fp3, O3}, damage_reload_build:prepare(Cfg, Fp3, {Fp3, O3}, false)
            ),
            ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, O3)),
            ?assertEqual(3, reload_fixture_a:value()),
            ?assertEqual(2, reload_fixture_b:value())
        after
            Pid ! stop,
            receive
                {'DOWN', Mon, process, Pid, _} -> ok
            after 20 -> ok
            end
        end
    end).

newer_edit_supersedes_deferred_test() ->
    with_dir(fun(Dir) ->
        Cfg = config(Dir, [reload_fixture_a]),
        write_module(Dir, reload_fixture_a, 1),
        {candidate, Fp1, O1} = damage_reload_build:prepare(Cfg, undefined, none, true),
        write_module(Dir, reload_fixture_a, 2),
        {candidate, Fp2, O2} = damage_reload_build:prepare(Cfg, Fp1, {Fp1, O1}, false),
        ?assertNotEqual(Fp1, Fp2),
        ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, O2)),
        ?assertEqual(2, reload_fixture_a:value())
    end).

unlisted_module_cannot_be_published_test() ->
    with_dir(fun(Dir) ->
        Both = config(Dir, [reload_fixture_a, reload_fixture_b]),
        OnlyA = config(Dir, [reload_fixture_a]),
        write_module(Dir, reload_fixture_a, 1),
        write_module(Dir, reload_fixture_b, 1),
        {candidate, _, Objects} = damage_reload_build:prepare(Both, undefined, none, true),
        ?assertMatch({error, _}, damage_reload_build:publish(OnlyA, Objects)),
        ?assertEqual(false, code:is_loaded(reload_fixture_a)),
        ?assertEqual(false, code:is_loaded(reload_fixture_b))
    end).

missing_source_does_not_unload_test() ->
    with_dir(fun(Dir) ->
        Cfg = config(Dir, [reload_fixture_a]),
        write_module(Dir, reload_fixture_a, 1),
        {candidate, Fp, O} = damage_reload_build:prepare(Cfg, undefined, none, true),
        ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, O)),
        ok = file:delete(filename:join(Dir, "reload_fixture_a.erl")),
        ?assertMatch({failed, _, _}, damage_reload_build:prepare(Cfg, Fp, none, false)),
        ?assertEqual(1, reload_fixture_a:value())
    end).

previous_native_import_cannot_be_replaced_with_plain_test() ->
    with_dir(fun(Dir) ->
        Cfg = config(Dir, [reload_fixture_a]),
        Source = filename:join(Dir, "reload_fixture_a.erl"),
        ok = file:write_file(Source, native_import_source(reload_fixture_a)),
        {ok, reload_fixture_a, Old} = compile:noenv_file(Source, [binary]),
        OldPath = filename:join(Dir, "loaded-original.beam"),
        ok = file:write_file(OldPath, Old),
        {module, reload_fixture_a} = code:load_binary(reload_fixture_a, OldPath, Old),
        write_module(Dir, reload_fixture_a, 2),
        {candidate, _, Objects} = damage_reload_build:prepare(Cfg, undefined, none, true),
        ?assertMatch({error, {publish_failed, error,
            {restart_required, reload_fixture_a, native_module}}},
            damage_reload_build:publish(Cfg, Objects)),
        ?assertEqual(1, reload_fixture_a:value())
    end).

new_disk_object_is_not_assumed_to_be_current_test() ->
    with_dir(fun(Dir) ->
        Cfg = config(Dir, [reload_fixture_a]),
        write_module(Dir, reload_fixture_a, 1),
        {candidate, _, First} = damage_reload_build:prepare(Cfg, undefined, none, true),
        ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, First)),
        Source = filename:join(Dir, "reload_fixture_a.erl"),
        ok = file:write_file(Source, native_import_source(reload_fixture_a)),
        {ok, reload_fixture_a, NewDisk} = compile:noenv_file(Source, [binary]),
        ok = file:write_file(filename:join(Dir, "reload_fixture_a.beam"), NewDisk),
        true = code:add_patha(Dir),
        try
            write_module(Dir, reload_fixture_a, 2),
            {candidate, _, Objects} = damage_reload_build:prepare(Cfg, undefined, none, true),
            ?assertMatch({ok, _}, damage_reload_build:publish(Cfg, Objects)),
            ?assertEqual(2, reload_fixture_a:value())
        after code:del_path(Dir) end
    end).

%% Native compilers are optional for the ordinary Erlang-only test suite.
%% Where present, execute an actual tiny NIF to cover the in-memory/disk-change
%% case that cannot be established from imports of a new disk object.
previously_loaded_nif_cannot_become_plain_test_() ->
    Header = filename:join([code:root_dir(), "usr", "include", "erl_nif.h"]),
    case {os:type(), os:find_executable("cc"), filelib:is_regular(Header)} of
        {{unix, linux}, CC, true} when is_list(CC) ->
            {timeout, 30, fun() -> real_native_replacement(CC, filename:dirname(Header)) end};
        _ -> []
    end.

real_native_replacement(CC, Include) ->
    with_dir(fun(Dir) ->
        M = reload_fixture_native,
        C = filename:join(Dir, "native.c"),
        Lib = filename:join(Dir, "reload_fixture_native"),
        ok = file:write_file(C, <<
            "#include <erl_nif.h>\n"
            "static ERL_NIF_TERM value(ErlNifEnv* e,int argc,const ERL_NIF_TERM argv[])"
            "{return enif_make_int(e,1);}\n"
            "static ErlNifFunc f[]={{\"value\",0,value,0}};\n"
            "ERL_NIF_INIT(reload_fixture_native,f,NULL,NULL,NULL,NULL)\n">>),
        Port = open_port({spawn_executable, CC}, [binary, exit_status, use_stdio,
            stderr_to_stdout, {args, ["-shared", "-fPIC", "-I", Include,
                                     "-o", Lib ++ ".so", C]}]),
        ok = wait_native_compiler(Port, <<>>),
        Source = filename:join(Dir, atom_to_list(M) ++ ".erl"),
        Text = io_lib:format("-module(~p).\n-on_load(init/0).\n-export([value/0]).\n"
            "init()->erlang:load_nif(~p,0).\nvalue()->erlang:nif_error(not_loaded).\n", [M,Lib]),
        ok = file:write_file(Source, Text),
        {ok, M, Original} = compile:noenv_file(Source, [binary]),
        %% No original .beam exists on disk; the VM's native-module record is
        %% needed even when get_object_code cannot retrieve the loaded object.
        {module, M} = code:load_binary(M, "memory-native.beam", Original),
        ?assertEqual(1, M:value()),
        ?assert(lists:member(M, erlang:system_info(taints))),
        write_module(Dir, M, 2),
        Cfg = config(Dir, [M]),
        {candidate, _, Objects} = damage_reload_build:prepare(Cfg, undefined, none, true),
        ?assertMatch({error, {publish_failed, error,
            {restart_required, reload_fixture_native, native_module}}},
            damage_reload_build:publish(Cfg, Objects)),
        ?assertEqual(1, M:value())
    end).

wait_native_compiler(Port, Tail) ->
    receive
        {Port, {data, B}} -> wait_native_compiler(Port, <<Tail/binary,B/binary>>);
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, N}} -> error({native_fixture_compile_failed,N,Tail})
    after 10000 -> port_close(Port), error(native_fixture_compile_timeout)
    end.

native_import_source(M) -> io_lib:format(
    "-module(~p).\n-export([value/0,unused_native_loader/0]).\n"
    "value()->1.\nunused_native_loader()->erlang:load_nif(\"not-called\",0).\n", [M]).

config(Dir, Modules) ->
    {ok, Cfg} = damage_reload_config:normalize(
        [
            {enabled, true},
            {mode, sources},
            {source_dirs, [Dir]},
            {include_dirs, [Dir]},
            {modules, Modules},
            {reuse_compile_opts, false}
        ],
        undefined
    ),
    Cfg.

write_module(Dir, M, Value) ->
    Body = io_lib:format(
        "-module(~p).\n-export([value/0, hold/1]).\nvalue() -> ~p.\n"
        "hold(P) -> P ! {holding, self()}, wait().\n"
        "wait() -> receive stop -> ok; _ -> wait() end.\n",
        [M, Value]
    ),
    ok = file:write_file(filename:join(Dir, atom_to_list(M) ++ ".erl"), Body).

with_dir(Fun) ->
    {ok, _} = application:ensure_all_started(crypto),
    Dir = filename:join(
        "/tmp",
        "damage-reload-test-" ++
            integer_to_list(erlang:unique_integer([positive, monotonic]))
    ),
    ok = file:make_dir(Dir),
    try
        Fun(Dir)
    after
        lists:foreach(
            fun(M) ->
                true = code:soft_purge(M),
                _ = code:delete(M),
                true = code:soft_purge(M)
            end,
            [reload_fixture_a, reload_fixture_b, reload_fixture_native]
        ),
        persistent_term:erase(reload_fixture_on_load),
        ok = file:del_dir_r(Dir)
    end.
