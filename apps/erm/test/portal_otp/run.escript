#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).

%% Keep the user's code path and build tree untouched. Optional integration
%% tests require explicitly opting into a disposable X and D-Bus session.
main([]) ->
    Here = filename:dirname(filename:absname(escript:script_name())),
    Src = filename:join([Here,"..","..","src"]),
    Files = filelib:wildcard(filename:join(Src,"erm_portal*.erl")) ++
            [filename:join(Src,F) || F <- [
                "erm_panel_dbus.erl","erm_panel_dbus_wire.erl","erm_panel_x11.erl",
                "erm_panel_x11_wire.erl","erm_panel_sup.erl","erm_menu_x11.erl",
                "erm_menu_exec.erl","erm_dm_ops.erl","erm_theme.erl","gtkgs.erl","erm_log.erl",
                "gtknode4.erl","gtknode4_sup.erl","gtknode4_port.erl"]],
    [build(F) || F <- Files],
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
