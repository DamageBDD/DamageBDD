%% Sends real keyboard events. Opt in only on a disposable X display.
-module(erm_portal_native_tests).
-include_lib("eunit/include/eunit.hrl").

native_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"), os:getenv("ERM_PANEL_TEST_GTK"),
          os:getenv("DISPLAY"), os:find_executable("xdotool")} of
        {"1", [_|_] = GTK, [_|_], [_|_]} ->
            {timeout, 30, fun() -> smoke(filename:absname(GTK)) end};
        _ -> []
    end.

smoke(GTK) ->
    Suffix = binary:encode_hex(crypto:strong_rand_bytes(8)),
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), <<"erm-portal-", Suffix/binary>>),
    ok = file:make_dir(Dir),
    ok = application:set_env(erm, gtknode4_cnode_executable, GTK),
    try
        Target = filename:join(Dir, <<"Zinnia #1.txt">>),
        ok = file:write_file(filename:join(Dir, <<"Another.txt">>), <<>>),
        ok = file:write_file(Target, <<>>),
        Config = erm_panel_sup:renderer(erm_portal),
        {ok, Sup} = gtknode4_sup:start_link(Config#{gs => #{event_log_limit => 0}}),
        unlink(Sup),
        try
            ok = gtknode4:await_ready(6000),
            URI = <<"file://", (uri_string:quote(Target, "/"))/binary>>,
            ?assertEqual({0, #{<<"uris">> => {<<"as">>, [URI]}}}, choose(Dir, "Select")),
            ?assertEqual({1, #{}}, choose(Dir, "Cancel"))
        after gen_server:stop(Sup) end
    after
        application:unset_env(erm, gtknode4_cnode_executable),
        file:del_dir_r(Dir)
    end.

choose(Dir, Title) ->
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        Options = #{<<"current_folder">> => {<<"ay">>, <<Dir/binary, 0>>}},
        Result = erm_portal_dialog:run(open, <<>>, <<>>, list_to_binary(Title), Options),
        Parent ! {self(), Result}
    end),
    try
        %% Match the specific request so a closing window cannot receive new input.
        Id = xd(["search", "--sync", "--onlyvisible", "--name", "^" ++ Title ++ "$"]),
        Id = xd(["search", "--onlyvisible", "--class", "^erm_portal$"]),
        xd(["windowfocus", "--sync", Id]),
        case Title of
            "Select" -> xd(["type", "zinnia"]), xd(["key", "Return"]);
            "Cancel" -> xd(["key", "Escape"])
        end,
        receive
            {Pid, Result} -> Result;
            {'DOWN', Ref, process, Pid, Reason} -> error({dialog_exit, Reason})
        after 3000 -> error(dialog_timeout)
        end
    after
        demonitor(Ref, [flush]),
        exit(Pid, kill)
    end.

xd(Args) ->
    {ok, Bytes} = erm_menu_exec:run("xdotool", Args, 3000, 256),
    string:trim(binary_to_list(Bytes)).
