%% Only the disposable session bus. The fixture never touches system Wi-Fi.
-module(erm_panel_wifi_bus_tests).
-include_lib("eunit/include/eunit.hrl").
-define(BUS, <<"org.freedesktop.DBus">>).
-define(NM, <<"org.freedesktop.NetworkManager">>).
-define(ROOT, <<"/org/freedesktop/NetworkManager">>).
-define(DEV, <<"/org/freedesktop/NetworkManager/Devices/2">>).
-define(LIVE, <<"/org/freedesktop/NetworkManager/AccessPoint/1">>).
-define(SAVED, <<"/org/freedesktop/NetworkManager/AccessPoint/2">>).
-define(NEW, <<"/org/freedesktop/NetworkManager/AccessPoint/3">>).
-define(PROFILE, <<"/org/freedesktop/NetworkManager/Settings/1">>).
-define(ACTIVE, <<"/org/freedesktop/NetworkManager/ActiveConnection/3">>).
-define(SSID, <<"Café: $guest"/utf8>>).
-define(PSK, <<" test:fixture! ">>).

bus_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"),os:getenv("DBUS_SESSION_BUS_ADDRESS")} of
        {"1",[_|_]} -> {timeout,45,fun session/0};
        _ -> []
    end.

session() ->
    {ok,Bus} = erm_panel_dbus:open_link(self()),
    unlink(Bus),
    try
        Owner = receive {dbus_ready,Bus,Name} -> Name after 4000 -> error(no_test_bus) end,
        erm_panel_dbus:call(Bus,?BUS,<<"/org/freedesktop/DBus">>,?BUS,
                            <<"RequestName">>,<<"su">>,[?NM,4],own),
        receive {dbus_reply,own,Result} -> ?assertEqual({ok,[1]},Result)
        after 4000 -> error(no_test_name)
        end,
        Run = fun(Action,Write) -> request(Bus,Owner,Action,Write) end,
        ?assertMatch(#{state:=connected,ssid:= <<"Current">>,strength:=77},Run(summary,none)),
        #{device:=?DEV,rows:=Rows} = Run(full,none),
        [Saved] = [R || #{id:=?SAVED}=R <- Rows],
        [New] = [R || #{id:=?NEW}=R <- Rows],
        ?assertMatch(#{saved:=?PROFILE},Saved),
        ?assertMatch(#{security:=wpa_psk,raw:=?SSID,saved:=undefined},New),
        ?assertEqual({scanning,?DEV,12345},Run(scan,scan)),
        ?assertEqual(ok,Run({radio,false},radio)),
        [Live] = [R || #{active:=true}=R <- Rows],
        ?assertEqual(ok,Run({disconnect,?DEV,Live},disconnect)),
        ?assertEqual({error,stale},Run({disconnect,?DEV,Saved},none)),
        ?assertEqual(ok,Run({join,?DEV,Saved,<<>>},saved)),
        ?assertEqual(ok,Run({join,?DEV,New,?PSK},{new,<<"volatile">>})),
        ?assertEqual(ok,Run({join,?DEV,New#{remember=>true},?PSK},{new,<<"disk">>})),
        %% Recycled paths, a changed identity or a security downgrade must
        %% never cause a write, even if the displayed name still matches.
        [?assertEqual({error,stale},Run({join,?DEV,Old,?PSK},none))
            || Old <- [New#{raw=><<"Old">>},New#{bssid=><<"02:00:00:00:00:04">>},
                       New#{security=>open},Saved#{saved=>undefined}]],
        ?assertEqual({error,invalid_password},Run({join,?DEV,New,<<"short">>},none)),
        ?assertEqual({error,permission},Run({join,?DEV,New,?PSK},denied))
    after
        gen_server:stop(Bus)
    end.

%% The test process serves the real wire calls and tracks allowed mutations.
request(Bus,Owner,Action,Write) ->
    {Pid,Ref} = spawn_monitor(fun() -> exit({result,erm_panel_wifi_nm:run(session,Action)}) end),
    try serve(Bus,Owner,Ref,Write)
    after
        exit(Pid,kill),
        demonitor(Ref,[flush])
    end.

serve(Bus,Owner,Ref,Write) ->
    receive
        {'DOWN',Ref,process,_,{result,Result}} ->
            ?assertEqual(none,Write),
            Result;
        {'DOWN',Ref,process,_,Why} -> error({worker_exit,Why});
        {dbus,Bus,#{type:=call,destination:=Dest,member:=Member}=Msg} ->
            ?assertEqual(Owner,Dest),
            Next = case Member of
                <<"GetManagedObjects">> ->
                    ?assertMatch(#{path:= <<"/org/freedesktop">>,args:=[],
                                   interface:= <<"org.freedesktop.DBus.ObjectManager">>},Msg),
                    erm_panel_dbus:reply(Bus,Msg,<<"a{oa{sa{sv}}}">>,[objects()]),
                    Write;
                <<"GetSettings">> ->
                    ?assertMatch(#{path:=?PROFILE,args:=[],
                                   interface:= <<"org.freedesktop.NetworkManager.Settings.Connection">>},Msg),
                    erm_panel_dbus:reply(Bus,Msg,<<"a{sa{sv}}">>,[profile()]),
                    Write;
                _ -> write(Bus,Msg,Write),none
            end,
            serve(Bus,Owner,Ref,Next)
    after 7000 -> error({missing_response,Write})
    end.

write(Bus,Msg,scan) ->
    ?assertMatch(#{path:=?DEV,interface:= <<"org.freedesktop.NetworkManager.Device.Wireless">>,
                   member:= <<"RequestScan">>,signature:= <<"a{sv}">>,args:=[#{}]},Msg),
    erm_panel_dbus:reply(Bus,Msg,<<>>,[]);
write(Bus,Msg,radio) ->
    ?assertMatch(#{path:=?ROOT,interface:= <<"org.freedesktop.DBus.Properties">>,
                   member:= <<"Set">>,signature:= <<"ssv">>,
                   args:=[?NM,<<"WirelessEnabled">>,{<<"b">>,false}]},Msg),
    erm_panel_dbus:reply(Bus,Msg,<<>>,[]);
write(Bus,Msg,disconnect) ->
    ?assertMatch(#{path:=?DEV,interface:= <<"org.freedesktop.NetworkManager.Device">>,
                   member:= <<"Disconnect">>,args:=[]},Msg),
    erm_panel_dbus:reply(Bus,Msg,<<>>,[]);
write(Bus,Msg,saved) ->
    ?assertMatch(#{path:=?ROOT,interface:=?NM,member:= <<"ActivateConnection">>,
                   signature:= <<"ooo">>,args:=[?PROFILE,?DEV,?SAVED]},Msg),
    erm_panel_dbus:reply(Bus,Msg,<<"o">>,[?ACTIVE]);
write(Bus,Msg,{new,Persist}) ->
    ?assertMatch(#{path:=?ROOT,interface:=?NM,member:= <<"AddAndActivateConnection2">>,
                   signature:= <<"a{sa{sv}}ooa{sv}">>},Msg),
    [Settings,?DEV,?NEW,Options] = maps:get(args,Msg),
    ?assertMatch(#{<<"persist">>:={<<"s">>,Persist}},Options),
    {ok,Username} = erm_dm_ops:run("/usr/bin/id",["-un"],1500),
    Permission = <<"user:",Username/binary,":">>,
    Remember = Persist=:= <<"disk">>,
    ?assertMatch(#{<<"connection">>:=#{<<"permissions">>:={<<"as">>,[Permission]},
                                     <<"autoconnect">>:={<<"b">>,Remember}},
                   <<"802-11-wireless">>:=#{<<"ssid">>:={<<"ay">>,?SSID}},
                   <<"802-11-wireless-security">>:=#{<<"key-mgmt">>:={<<"s">>,<<"wpa-psk">>},
                                                      <<"psk">>:={<<"s">>,?PSK}}},Settings),
    erm_panel_dbus:reply(Bus,Msg,<<"ooa{sv}">>,
        [<<"/org/freedesktop/NetworkManager/Settings/2">>,?ACTIVE,#{}]);
write(Bus,#{member:= <<"AddAndActivateConnection2">>}=Msg,denied) ->
    %% Simulate an untrusted error string. It must never reach the UI.
    erm_panel_dbus:error_reply(Bus,Msg,<<"org.freedesktop.NetworkManager.PermissionDenied">>,?PSK);
write(_,#{member:=Member},Expected) -> error({unexpected_mutation,Member,Expected}).

objects() ->
    #{?ROOT=>#{?NM=>#{<<"NetworkingEnabled">>=>{<<"b">>,true},
                     <<"WirelessHardwareEnabled">>=>{<<"b">>,true},
                     <<"WirelessEnabled">>=>{<<"b">>,true},<<"Devices">>=>{<<"ao">>,[?DEV]}}},
      ?DEV=>#{<<"org.freedesktop.NetworkManager.Device">>=>
                  #{<<"DeviceType">>=>{<<"u">>,2},<<"State">>=>{<<"u">>,100},
                    <<"Managed">>=>{<<"b">>,true},<<"Interface">>=>{<<"s">>,<<"wlan0">>},
                    <<"AvailableConnections">>=>{<<"ao">>,[?PROFILE]}},
              <<"org.freedesktop.NetworkManager.Device.Wireless">>=>
                  #{<<"LastScan">>=>{<<"x">>,12345},
                    <<"AccessPoints">>=>{<<"ao">>,[?LIVE,?SAVED,?NEW]},
                    <<"ActiveAccessPoint">>=>{<<"o">>,?LIVE}}},
      ?LIVE=>ap(<<"Current">>,77,<<"02:00:00:00:00:01">>),
      ?SAVED=>ap(<<"Saved">>,63,<<"02:00:00:00:00:02">>),
      ?NEW=>ap(?SSID,95,<<"02:00:00:00:00:03">>)}.

ap(Name,Strength,BSSID) ->
    #{<<"org.freedesktop.NetworkManager.AccessPoint">>=>
        #{<<"Ssid">>=>{<<"ay">>,Name},<<"Strength">>=>{<<"y">>,Strength},
          <<"HwAddress">>=>{<<"s">>,BSSID},<<"Mode">>=>{<<"u">>,2},
          <<"Flags">>=>{<<"u">>,1},<<"WpaFlags">>=>{<<"u">>,0},
          <<"RsnFlags">>=>{<<"u">>,16#100}}}.

profile() ->
    #{<<"connection">>=>#{<<"type">>=>{<<"s">>,<<"802-11-wireless">>}},
      <<"802-11-wireless">>=>#{<<"ssid">>=>{<<"ay">>,<<"Saved">>}},
      <<"802-11-wireless-security">>=>#{<<"key-mgmt">>=>{<<"s">>,<<"wpa-psk">>}}}.
