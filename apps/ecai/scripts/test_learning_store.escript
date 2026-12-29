#!/usr/bin/env escript
%%! +S 4:4 +A 4 -noinput -no_dot_erlang
%% SPDX-License-Identifier: Apache-2.0
%% Isolated regression suite. No release, registry or production data required.
-mode(compile).

main([]) -> run();
main(["--large"]) ->
    true = os:putenv("ECAI_LARGE_STORE_TEST", "1"),
    run();
main(_) ->
    io:format(standard_error, "Usage: test_learning_store.escript [--large]~n", []),
    halt(64).

run() ->
    App = filename:dirname(filename:dirname(filename:absname(escript:script_name()))),
    Source = [ecai_code_paths, ecai_code_graph, ecai_relation, ecai_learning_legacy,
              ecai_learning_segments, ecai_learning_store],
    Tests = [ecai_learning_store_tests, ecai_learning_migration_tests,
             ecai_learning_segments_tests, ecai_learning_capacity_tests],
    lists:foreach(fun(M) -> compile_one(App, "src", M) end, Source),
    lists:foreach(fun(M) -> compile_one(App, "test", M) end, Tests),
    %% Several tests deliberately stop the server on rejected writes/opens.
    ok = logger:set_primary_config(level, critical),
    case eunit:test(Tests, [verbose]) of
        ok -> ok;
        error -> halt(1)
    end.

compile_one(App, Directory, Module) ->
    File = filename:join([App, Directory, atom_to_list(Module) ++ ".erl"]),
    {ok, Module, Beam} = compile:file(File, [binary, {d, 'TEST'}, report, warnings_as_errors]),
    {module, Module} = code:load_binary(Module, File, Beam).
