#!/usr/bin/env escript
%%! +S 2:2 -noinput -start_epmd false
%% Compile the native Workbench and tests without booting a desktop or a node.
-mode(compile).

main([]) ->
    App = filename:dirname(filename:dirname(filename:absname(escript:script_name()))),
    Tmp = filename:join("/tmp", "erm-tests-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16)))),
    ok = file:make_dir(Tmp),
    try
        ok = file:change_mode(Tmp, 8#700),
        true = code:add_patha(Tmp),
        Files = fun(Pattern) -> filelib:wildcard(filename:join(App, Pattern)) end,
        Source = [filename:join(App,"src/erm_work.erl")] ++ Files("src/erm_work_*.erl")
                 ++ Files("src/erm_codex_*.erl"),
        Tests = Files("test/erm_work*_tests.erl") ++ Files("test/erm_codex*_tests.erl"),
        Ecai = [filename:join([filename:dirname(App),"ecai","src",M ++ ".erl"]) ||
                 M <- ["ecai_code_graph","ecai_semantic_merge","ecai_merge_forms",
                       "ecai_merge_structured","ecai_merge_clauses","ecai_index_job_codec"]],
        Compile = fun(File) ->
            {ok, Module} = compile:noenv_file(File,[report,warnings_as_errors,{d,'TEST'},{outdir,Tmp}]),
            Module
        end,
        lists:foreach(Compile, Ecai ++ Source),
        ok = eunit:test(lists:map(Compile, Tests), [verbose])
    after file:del_dir_r(Tmp) end.
