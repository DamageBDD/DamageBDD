%% Owns the daemon name on a disposable session bus. No phones or KDE required.
-module(erm_panel_kdeconnect_bus_tests).
-include_lib("eunit/include/eunit.hrl").
-define(K, erm_panel_kdeconnect).
-define(BUS, <<"org.freedesktop.DBus">>).
-define(SERVICE, <<"org.kde.kdeconnect">>).
-define(ROOT, <<"/modules/kdeconnect">>).
-define(DAEMON, <<"org.kde.kdeconnect.daemon">>).
-define(DEVICE, <<"org.kde.kdeconnect.device">>).

bus_test_() ->
    case {os:getenv("ERM_PANEL_TEST_SESSION"), os:getenv("DBUS_SESSION_BUS_ADDRESS")} of
        {"1", Address} when is_list(Address), Address =/= [] ->
            {timeout, 20, fun lifecycle/0};
        _ -> []
    end.

owner() ->
    {ok, Bus} = erm_panel_dbus:open_link(self()),
    unlink(Bus),
    receive
        {dbus_ready, Bus, Name} ->
            name_call(Bus, <<"RequestName">>, <<"su">>, [?SERVICE, 4]),
            {Bus, Name}
    after 4000 -> error(no_test_bus)
    end.

name_call(Bus, Member, Sig, Args) ->
    Tag = make_ref(),
    erm_panel_dbus:call(Bus, ?BUS, <<"/org/freedesktop/DBus">>, ?BUS, Member, Sig, Args, Tag),
    receive {dbus_reply, Tag, Reply} -> ?assertEqual({ok, [1]}, Reply)
    after 4000 -> error({no_reply, Member})
    end.

method({Bus, Name}, Member, Path, Interface, Args) ->
    receive
        {dbus, Bus, #{type := call, member := Member} = Msg} ->
            ?assertMatch(#{destination := Name, path := Path, interface := Interface,
                           args := Args}, Msg),
            Msg;
        {dbus, Bus, #{type := call, member := Unexpected}}
          when Unexpected =/= <<"devices">>, Unexpected =/= <<"deviceNames">> ->
            error({unexpected_call, Unexpected})
    after 3000 -> error({missing_call, Member})
    end.

queries(Owner) ->
    {method(Owner, <<"deviceNames">>, ?ROOT, ?DAEMON, [true, false]),
     method(Owner, <<"devices">>, ?ROOT, ?DAEMON, [true, true])}.

answer({Bus, _}, {All, Paired}, Names, Connected) ->
    %% Exercise out-of-order replies.
    erm_panel_dbus:reply(Bus, Paired, <<"as">>, [Connected]),
    erm_panel_dbus:reply(Bus, All, <<"a{ss}">>, [Names]).

snapshot(State, Connected, Available) ->
    receive
        {panel_kdeconnect, #{state := State, connected := Connected, available := Available,
                             devices := Rows}} ->
            ?assertEqual(Connected + Available, length(Rows)),
            Rows;
        {panel_kdeconnect, _} -> snapshot(State, Connected, Available)
    after 3000 -> error({missing_snapshot, State, Connected, Available})
    end.

notice(Text) ->
    receive {panel_kdeconnect, #{notice := Text}} -> ok
    after 3000 -> error({missing_notice, Text})
    end.

lifecycle() ->
    {Bus, _} = Old = owner(),
    {ok, Worker} = ?K:start_link(),
    try
        ok = ?K:subscribe(),
        Names = #{<<"tablet">> => <<"Tablet">>, <<"phone">> => <<"Phone">>},
        answer(Old, queries(Old), Names, [<<"phone">>]),
        Rows = snapshot(ready, 1, 1),
        #{version := OldVersion} = ?K:status(),
        ?assertEqual([{<<"phone">>, <<"Phone">>, connected}, {<<"tablet">>, <<"Tablet">>, available}],
                     lists:sort([{I,N,S} || #{id := I, name := N, status := S} <- Rows])),
        erm_panel_dbus:signal(Bus, ?ROOT, ?DAEMON, <<"deviceListChanged">>, <<>>, []),
        answer(Old, queries(Old), Names, [<<"phone">>, <<"tablet">>]),
        snapshot(ready, 2, 0),
        ?K:action(refresh),
        Scan = method(Old, <<"forceOnNetworkChange">>, ?ROOT, ?DAEMON, []),
        erm_panel_dbus:reply(Bus, Scan, <<>>, []),
        Late = queries(Old),
        name_call(Bus, <<"ReleaseName">>, <<"s">>, [?SERVICE]),
        snapshot(offline, 0, 0),
        {NewBus, _} = New = owner(),
        try
            Current = queries(New),
            answer(Old, Late, Names, [<<"phone">>, <<"tablet">>]),
            answer(New, Current, Names, [<<"phone">>]),
            snapshot(ready, 1, 1),
            %% The new daemon has identical IDs. An old click must still expire.
            ?K:action(OldVersion, {ping, <<"phone">>}),
            ?assertNotEqual(OldVersion, maps:get(version, ?K:status())),
            transfers(New),
            actions(New),
            cancel_on_disconnect(New,Names),
            %% Simulate losing pairing between a click and the send.
            ?K:action({clipboard, <<"phone">>}),
            revalidate(New, []),
            notice(<<"Device disconnected">>),
            answer(New, queries(New), Names, []),
            snapshot(ready, 0, 2)
        after exit(NewBus, shutdown)
        end
    after
        gen_server:stop(Worker),
        exit(Bus, shutdown)
    end.

transfers({Bus, _} = Owner) ->
    ?K:action({clipboard, <<"phone">>}),
    revalidate(Owner, [<<"phone">>]),
    Clipboard = method(Owner, <<"sendClipboard">>, <<"/modules/kdeconnect/devices/phone/clipboard">>,
                       <<"org.kde.kdeconnect.device.clipboard">>, []),
    erm_panel_dbus:reply(Bus, Clipboard, <<>>, []),
    notice(<<"Clipboard send requested">>),
    Prefix = filename:absname(filename:join(os:getenv("TMPDIR", "/tmp"),
        lists:concat(["erm-kde-", os:getpid(), "-", erlang:unique_integer([positive])]))),
    Path = Prefix ++ " #%.txt",
    ok = file:write_file(Path, <<"fixture">>, [exclusive]),
    try
        ?K:action({file, <<"phone">>, unicode:characters_to_binary(Path)}),
        revalidate(Owner, [<<"phone">>]),
        Uri = unicode:characters_to_binary(["file://", uri_string:quote(Prefix, "/"), "%20%23%25.txt"]),
        Share = method(Owner, <<"shareUrls">>, <<"/modules/kdeconnect/devices/phone/share">>,
                       <<"org.kde.kdeconnect.device.share">>, [[Uri]]),
        ?assertEqual(<<"as">>, maps:get(signature, Share)),
        erm_panel_dbus:reply(Bus, Share, <<>>, []),
        notice(<<"File transfer requested">>)
    after file:delete(Path)
    end.

revalidate({Bus, _} = Owner, Paired) ->
    Check = method(Owner, <<"devices">>, ?ROOT, ?DAEMON, [true, true]),
    erm_panel_dbus:reply(Bus, Check, <<"as">>, [Paired]).

actions({Bus, _} = Owner) ->
    %% The first call of each kind must target an eligible device.
    ?K:action({ping, <<"tablet">>}),
    ?K:action({ping, <<"phone">>}),
    Ping = method(Owner, <<"sendPing">>, <<"/modules/kdeconnect/devices/phone/ping">>,
                  <<"org.kde.kdeconnect.device.ping">>, []),
    erm_panel_dbus:reply(Bus, Ping, <<>>, []),
    notice(<<"Ping requested">>),
    ?K:action({pair, <<"phone">>}),
    ?K:action({pair, <<"missing">>}),
    ?K:action({pair, <<"tablet">>}),
    Pair = method(Owner, <<"requestPairing">>, <<"/modules/kdeconnect/devices/tablet">>, ?DEVICE, []),
    erm_panel_dbus:reply(Bus, Pair, <<>>, []),
    Key = method(Owner, <<"Get">>, <<"/modules/kdeconnect/devices/tablet">>,
                 <<"org.freedesktop.DBus.Properties">>, [?DEVICE, <<"verificationKey">>]),
    erm_panel_dbus:reply(Bus, Key, <<"v">>, [{<<"s">>, <<"ABC123">>}]),
    notice(<<"Compare ABC123  ·  Tablet"/utf8>>).

cancel_on_disconnect({Bus,_}=Owner,Names) ->
    name_call(Bus, <<"RequestName">>, <<"su">>, [<<"org.freedesktop.portal.Desktop">>,4]),
    ?K:action({file, <<"phone">>}),
    Open = receive
        {dbus, Bus, #{type := call, member := <<"OpenFile">>} = Msg} -> Msg
    after 3000 -> error(no_file_chooser)
    end,
    #{sender := <<$:,Unique/binary>>, args := [_,_,#{<<"handle_token">> := {_,Token}}]} = Open,
    Part = binary:replace(Unique, <<".">>, <<"_">>, [global]),
    Path = <<"/org/freedesktop/portal/desktop/request/",Part/binary,"/",Token/binary>>,
    erm_panel_dbus:reply(Bus,Open,<<"o">>,[Path]),
    erm_panel_dbus:signal(Bus,?ROOT,?DAEMON,<<"deviceListChanged">>,<<>>,[]),
    answer(Owner,queries(Owner),#{},[]),
    snapshot(ready,0,0),
    Close = method(Owner,<<"Close">>,Path,<<"org.freedesktop.portal.Request">>,[]),
    erm_panel_dbus:reply(Bus,Close,<<>>,[]),
    erm_panel_dbus:signal(Bus,?ROOT,?DAEMON,<<"deviceListChanged">>,<<>>,[]),
    answer(Owner,queries(Owner),Names,[<<"phone">>]),
    snapshot(ready,1,1),
    ?assertNot(maps:is_key(notice,?K:status())).
