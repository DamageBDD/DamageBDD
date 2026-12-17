%% D-Bus activated, private GTKGS renderer for the ERM X11 session.
-module(erm_portal).
-export([main/0]).

main() ->
    process_flag(sensitive,true),
    process_flag(trap_exit,true),
    ok = logger:set_primary_config(level,none),
    ok = application:set_env(erm,log_to_file,false),
    Exit = try
        renderer_path(),
        Config = erm_panel_sup:renderer(erm_portal),
        {ok,Sup} = gtknode4_sup:start_link(Config#{gs=>#{event_log_limit=>0}}),
        ok = gtknode4:await_ready(6000),
        {ok,Bus} = erm_portal_backend:start_link(),
        receive
            {'EXIT',_,shutdown} -> 0;
            {'EXIT',Bus,{shutdown,disconnected}} -> 0;
            {'EXIT',Bus,_} -> 1;
            {'EXIT',Sup,_} -> 1
        end
    catch _:_ -> 1 end,
    case Exit of
        0 -> ok;
        _ -> io:put_chars(standard_error,"ERM portal stopped. Check the session bus, DISPLAY and GTKGS.\n")
    end,
    halt(Exit).

-ifdef(TEST).
renderer_path() ->
    case os:getenv("ERM_PANEL_TEST_GTK") of
        false -> ok;
        Path -> application:set_env(erm,gtknode4_cnode_executable,Path)
    end.
-else.
renderer_path() -> ok.
-endif.
