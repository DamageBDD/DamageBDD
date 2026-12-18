#!/usr/bin/env escript
%%! +S 2
main(_) ->
    App = filename:dirname(filename:dirname(filename:absname(escript:script_name()))),
    Out = filename:join([App, "_build", "cli_tests", "ebin"]),
    ok = filelib:ensure_dir(filename:join(Out, "placeholder")),
    true = code:add_patha(Out),
    Sources = filelib:wildcard(filename:join([App, "src", "erm_cli*.erl"])) ++
              [filename:join([App, "src", File]) ||
                  File <- ["erm_locate_watch.erl", "erm_locate_schedule.erl"]],
    Tests = filelib:wildcard(filename:join([App, "test", "erm_cli*_tests.erl"])),
    lists:foreach(fun(File) ->
        case compile:file(File, [{outdir, Out}, {d, 'TEST'}, report_errors, report_warnings]) of
            {ok, _} -> ok;
            Other -> io:format(standard_error, "Compile failed: ~ts ~p~n", [File, Other]), halt(1)
        end
    end, Sources ++ Tests),
    Modules = [list_to_atom(filename:basename(File, ".erl")) || File <- Tests],
    case eunit:test(Modules, [verbose]) of
        ok -> halt(0);
        _ -> halt(1)
    end.
