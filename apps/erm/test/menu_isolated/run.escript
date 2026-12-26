#!/usr/bin/env escript
%%! +S 2:2
-mode(compile).

%% Compile in memory, with no parent project dependencies or display.
main([]) ->
    Here = filename:dirname(filename:absname(escript:script_name())),
    Src = filename:join([Here,"..","..","src"]),
    [build(filename:join(Src,atom_to_list(M) ++ ".erl")) || M <-
        [gtkgs,erm_theme,erm_window_layout,erm_dm_ops,erm_menu_exec,erm_menu_model,erm_menu_x11,erm_menu_view,erm_menu,erm_menu_session,
         erm_appmenu,erm_cli_apps,erm_launcher_catalog,erm_passmenu,erm_clipmenu]],
    Tests = [build(F) || F <- filelib:wildcard(filename:join(Here,"*_tests.erl"))],
    case eunit:test(Tests,[verbose]) of ok -> ok; _ -> halt(1) end.

build(Path) ->
    {ok,M,Beam} = compile:file(Path,[binary,report,warnings_as_errors,{d,'TEST'}]),
    {module,M} = code:load_binary(M,Path,Beam),
    M.
