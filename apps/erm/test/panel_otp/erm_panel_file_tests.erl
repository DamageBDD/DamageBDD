-module(erm_panel_file_tests).
-include_lib("eunit/include/eunit.hrl").
-define(BUS, <<"org.freedesktop.DBus">>).
-define(PORTAL, <<"org.freedesktop.portal.Desktop">>).
-define(REQUEST, <<"org.freedesktop.portal.Request">>).

local_file_test() ->
    with_file(fun(Path, Uri) ->
        ?assertEqual({ok, Uri}, erm_panel_file:local_uri(unicode:characters_to_list(Path))),
        ?assertMatch({_,_}, binary:match(Uri, <<"%20%23%25%3F%20%C3%A9">>))
    end),
    [?assertEqual({error, invalid_file}, erm_panel_file:local_uri(Bad)) ||
        Bad <- ["relative", "/tmp", "/dev/null", <<"file:///etc/passwd">>, <<"/a",0>>, <<"/",255>>]].

with_file(Fun) ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "erm-file-" ++
                        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(10)))),
    ok = file:make_dir(Dir),
    Path = unicode:characters_to_binary(filename:join(Dir, "a #%? é")),
    try
        ok = file:write_file(Path, <<>>),
        {ok, Uri} = erm_panel_file:local_uri(Path),
        Fun(Path, Uri)
    after file:delete(Path), file:del_dir(Dir)
    end.

%% Only claim the desktop portal name on an explicitly isolated test bus.
portal_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"),os:getenv("DBUS_SESSION_BUS_ADDRESS")} of
        {"1",[_|_]} -> {timeout,20,fun portal/0};
        _ -> []
    end.

portal() ->
    {ok, Bus} = erm_panel_dbus:open_link(self()),
    try
        Name = receive {dbus_ready, Bus, N} -> N after 4000 -> error(no_bus) end,
        erm_panel_dbus:call(Bus, ?BUS, <<"/org/freedesktop/DBus">>, ?BUS,
                            <<"RequestName">>, <<"su">>, [?PORTAL,4], own),
        receive {dbus_reply, own, Reply} -> ?assertEqual({ok,[1]}, Reply)
        after 4000 -> error(no_name)
        end,
        with_file(fun(_, Uri) ->
            ?assertEqual({ok,Uri}, pick(Bus,Name,0,[Uri])),
            ?assertEqual(cancelled, pick(Bus,Name,1,[])),
            ?assertEqual(cancelled, pick(Bus,Name,cancel,[])),
            ?assertEqual({error,invalid_file}, pick(Bus,Name,0,[Uri,Uri])),
            ?assertEqual({error,invalid_file}, pick(Bus,Name,0,[<<"file://remote/tmp/f">>])),
            ?assertEqual({error,invalid_file}, pick(Bus,Name,0,[<<"file:///%FF">>]))
        end)
    after gen_server:stop(Bus)
    end.

pick(Bus, Name, Code, Uris) ->
    {Pid, Ref} = spawn_monitor(fun() -> exit({picked,erm_panel_file:choose(<<"Phone">>)}) end),
    receive
        {dbus, Bus, #{type := call, member := <<"OpenFile">>} = Msg} ->
            #{sender := <<$:, Sender/binary>>, destination := Name,
              path := <<"/org/freedesktop/portal/desktop">>, interface := <<"org.freedesktop.portal.FileChooser">>,
              args := [<<>>, <<"Send a file to Phone">>,
                       #{<<"handle_token">> := {<<"s">>,Token}, <<"accept_label">> := {<<"s">>,<<"Send">>},
                         <<"multiple">> := {<<"b">>,false}}]} = Msg,
            Part = binary:replace(Sender, <<".">>, <<"_">>, [global]),
            Path = <<"/org/freedesktop/portal/desktop/request/", Part/binary, "/", Token/binary>>,
            case Code of
                cancel ->
                    Pid ! cancel,
                    erm_panel_dbus:reply(Bus, Msg, <<"o">>, [Path]),
                    receive {dbus, Bus, #{type := call, member := <<"Close">>, path := Path,
                                         interface := ?REQUEST, destination := Name}} -> ok
                    after 3000 -> error(no_close)
                    end;
                _ ->
                    %% Prompt response can arrive before OpenFile returns its handle.
                    erm_panel_dbus:signal(Bus, Path, ?REQUEST, <<"Response">>, <<"ua{sv}">>,
                                          [Code, #{<<"uris">> => {<<"as">>,Uris}}]),
                    erm_panel_dbus:reply(Bus, Msg, <<"o">>, [Path])
            end;
        {'DOWN',Ref,process,Pid,Why} -> error({no_open_file, Why})
    after 4000 -> error(no_open_file)
    end,
    receive {'DOWN',Ref,process,Pid,{picked,Result}} -> Result after 4000 -> error(no_pick) end.
