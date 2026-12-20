#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).

%% Keep the user's code path and build tree untouched. Optional integration
%% tests require explicitly opting into a disposable X and D-Bus session.
main([]) ->
    Here = filename:dirname(filename:absname(escript:script_name())),
    Src = filename:join([Here,"..","..","src"]),
    Files = filelib:wildcard(filename:join(Src,"erm_panel*.erl")) ++
            [filename:join(Src,F) || F <- ["erm_window_layout.erl","erm_launcher_catalog.erl",
                 "erm_dm_ops.erl","hlwm_events.erl","erm_theme.erl","gtkgs.erl"]],
    [build(F) || F <- Files],
    case os:getenv("ERM_PANEL_TEST_GTK") of
        false -> ok;
        _ ->
            [build(filename:join(Src,F)) || F <- [
                "gtknode4_sup.erl","gtknode4.erl","gtknode4_port.erl","erm_log.erl"]]
    end,
    Tests = [build(F) || F <- filelib:wildcard(filename:join(Here,"*_tests.erl"))],
    case os:getenv("ERM_PANEL_TEST_SESSION") of
        "1" -> io:format("Including private X11 and D-Bus checks~n");
        _ -> io:format("Skipping private X11 and D-Bus checks~n")
    end,
    case eunit:test(Tests,[verbose]) of ok -> ok; error -> halt(1) end.

build(Path) ->
    {ok,M,Bytes} = compile:file(Path,[binary,report,warnings_as_errors,{d,'TEST'}]),
    {module,M} = code:load_binary(M,Path,Bytes),
    M.
