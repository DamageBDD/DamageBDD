#!/usr/bin/env escript
%%! +S 2
%% Isolated tests: no relay, wallet, microphone or desktop service is started.
main(_) ->
    App = filename:dirname(filename:dirname(filename:absname(escript:script_name()))),
    Out = filename:join([App, "_build", "lens_tests", "ebin"]),
    ok = filelib:ensure_dir(filename:join(Out, "placeholder")),
    true = code:add_patha(Out),
    Sources = filelib:wildcard(filename:join([App, "src", "erm_lens*.erl"])) ++
        [filename:join([App, "src", N ++ ".erl"]) || N <-
            ["erm_sup", "erm_optional_services", "erm_log", "gtknode4_backend", "gtknode4_fake",
             "gtknode4", "gtknode4_port", "gtknode4_sup", "gtkgs"]],
    Tests = filelib:wildcard(filename:join([App, "test", "erm_lens*_tests.erl"])),
    lists:foreach(fun(File) ->
        case compile:file(File, [{outdir, Out}, {d, 'TEST'}, report_errors, report_warnings,
                                 {i, filename:join(App, "src")}]) of
            {ok, _} -> ok;
            Other -> io:format(standard_error, "Compile failed: ~ts ~p~n", [File, Other]), halt(1)
        end
    end, Sources ++ Tests),
    {ok, _} = application:ensure_all_started(crypto),
    Modules = [list_to_atom(filename:basename(F, ".erl")) || F <- Tests],
    case eunit:test(Modules, [verbose]) of
        ok -> halt(0);
        _ -> halt(1)
    end.
