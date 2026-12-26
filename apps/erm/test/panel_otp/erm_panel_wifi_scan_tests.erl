-module(erm_panel_wifi_scan_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S,erm_panel_wifi_scan).
-define(ROOT, <<"/org/freedesktop/NetworkManager">>).
-define(NM, <<"org.freedesktop.NetworkManager">>).
-define(DEV, <<"org.freedesktop.NetworkManager.Device">>).
-define(WLAN, <<"org.freedesktop.NetworkManager.Device.Wireless">>).
-define(AP, <<"org.freedesktop.NetworkManager.AccessPoint">>).

path(Type,I) -> <<?ROOT/binary,"/",Type/binary,"/",(integer_to_binary(I))/binary>>.
dev(I) -> path(<<"Devices">>,I).
ap(I) -> path(<<"AccessPoint">>,I).
profile(I) -> path(<<"Settings">>,I).

device(State,Active,Ids,Saved) ->
    #{?DEV=>#{<<"State">>=>{<<"u">>,State},<<"DeviceType">>=>{<<"u">>,2},
              <<"Interface">>=>{<<"s">>,<<"wlan0">>},<<"Managed">>=>{<<"b">>,true},
              <<"AvailableConnections">>=>{<<"ao">>,[profile(I) || I <- Saved]}},
      ?WLAN=>#{<<"ActiveAccessPoint">>=>{<<"o">>,Active},
               <<"AccessPoints">>=>{<<"ao">>,[ap(I) || I <- Ids]}}}.

beacon(Name,S,Flags,Rsn) ->
    #{?AP=>#{<<"Ssid">>=>{<<"ay">>,Name},<<"Strength">>=>{<<"y">>,S},
             <<"Flags">>=>{<<"u">>,Flags},<<"WpaFlags">>=>{<<"u">>,0},
             <<"RsnFlags">>=>{<<"u">>,Rsn},<<"Mode">>=>{<<"u">>,2},
             <<"HwAddress">>=>{<<"s">>,<<"aa:bb:cc:dd:ee:ff">>}}}.

objects(Devices,APs,Options) ->
    NM = #{<<"Devices">>=>{<<"ao">>,lists:sort(maps:keys(Devices))},
           <<"WirelessEnabled">>=>{<<"b">>,true},
           <<"WirelessHardwareEnabled">>=>{<<"b">>,true}},
    (maps:merge(Devices,APs))#{?ROOT=>#{?NM=>maps:merge(NM,Options)}}.

%% Exercise the panel's real nested-variant codec, including binary SSIDs.
reply(Signature,Body) ->
    Bytes = erm_panel_dbus_wire:encode(#{type=>return,serial=>1,reply_serial=>2,
                                         signature=>Signature,args=>[Body]}),
    {ok,#{args:=Args},<<>>} = erm_panel_dbus_wire:next(Bytes),
    {ok,Args}.

scan(Objects,Profiles,Detail) ->
    Call = fun
        (<<"/org/freedesktop">>,<<"org.freedesktop.DBus.ObjectManager">>,
             <<"GetManagedObjects">>,<<>>,[]) -> reply(<<"a{oa{sa{sv}}}">>,Objects);
        (Path,<<"org.freedesktop.NetworkManager.Settings.Connection">>,
             <<"GetSettings">>,<<>>,[]) ->
            case maps:get(Path,Profiles) of
                {error,_}=E -> E;
                Settings -> reply(<<"a{sa{sv}}">>,Settings)
            end
    end,
    ?S:snapshot(Call,Detail).

unavailable_test() ->
    ?assertMatch(#{state:=unavailable,rows:=[]},
        ?S:snapshot(fun(_,_,_,_,_) -> {error,timeout} end,summary)),
    ?assertMatch(#{state:=no_adapter},scan(objects(#{},#{},#{}),#{},full)),
    D = #{dev(1)=>device(30,<<"/">>,[1],[1])},
    ?assertMatch(#{state:=off,enabled:=false,rows:=[]},
        scan(objects(D,#{},#{<<"WirelessEnabled">>=>{<<"b">>,false}}),#{},full)),
    ?assertMatch(#{state:=off,hardware_enabled:=false},
        scan(objects(D,#{},#{<<"WirelessHardwareEnabled">>=>{<<"b">>,false}}),#{},full)),
    ?assertMatch(#{state:=disconnected,rows:=[]},scan(objects(D,#{},#{}),#{},full)).

active_first_test() ->
    D = #{dev(1)=>device(30,<<"/">>,[],[]),dev(2)=>device(100,ap(1),[3,2,1],[1])},
    APs = #{ap(1)=>beacon(<<"Home">>,41,1,16#100),
            ap(2)=>beacon(<<"Home">>,82,1,16#100),
            ap(3)=>beacon(<<"Home">>,98,0,0)},
    O = objects(D,APs,#{}),
    %% summary must not issue any profile calls, even with an active network.
    #{state:=connected,device:=Device,interface:= <<"wlan0">>,
      ssid:= <<"Home">>,strength:=41,rows:=[],active_raw:= <<"Home">>,active_id:=Weak,
      active_security:=wpa_psk} = scan(O,#{},summary),
    ?assertEqual(dev(2),Device),
    #{active_id:=Weak,active_raw:= <<"Home">>,active_security:=wpa_psk,
      rows:=[#{active:=true,strength:=41,security:=wpa_psk,id:=Weak,saved:=Saved},
             #{active:=false,strength:=98,security:=open,saved:=undefined}]} =
        scan(O,#{profile(1)=>settings(<<"Home">>,<<"wpa-psk">>,#{})},full),
    ?assertEqual(ap(1),Weak),
    ?assertEqual(profile(1),Saved).

settings(Name,Key,Opts) ->
    WiFi = #{<<"802-11-wireless">>=>Opts#{<<"ssid">>=>{<<"ay">>,Name}}},
    case Key of
        open -> WiFi;
        _ -> WiFi#{<<"802-11-wireless-security">>=>#{<<"key-mgmt">>=>{<<"s">>,Key}}}
    end.

profiles_test() ->
    D = #{dev(1)=>device(30,<<"/">>,[1,2,3,4,5,6,7,8],lists:seq(1,7))},
    APs = #{ap(1)=>beacon(<<"Home">>,10,1,16#100),
            ap(2)=>beacon(<<"Home">>,90,1,16#100),
            ap(3)=>beacon(<<"Other">>,80,1,16#400),
            ap(4)=>beacon(<<"Office">>,70,1,16#200),
            ap(5)=>beacon(<<"Guest">>,60,0,16#800),
            ap(6)=>beacon(<<"Legacy">>,50,1,0),
            ap(7)=>beacon(<<"Lobby">>,40,0,0),
            ap(8)=>beacon(<<"Guest">>,30,0,0)},
    Profiles = #{profile(1)=>{error,denied},
                 profile(2)=>settings(<<"Home">>,<<"wpa-psk">>,
                                      #{<<"bssid">>=>{<<"ay">>,<<0:48>>}}),
                 profile(3)=>settings(<<"Other">>,<<"sae">>,#{}),
                 profile(4)=>settings(<<"Office">>,<<"wpa-eap">>,#{}),
                 profile(5)=>settings(<<"Guest">>,<<"owe">>,#{}),
                 profile(6)=>settings(<<"Lobby">>,open,#{<<"mode">>=>{<<"s">>,<<"ap">>}}),
                 profile(7)=>settings(<<"Lobby">>,open,
                                      #{<<"bssid">>=>{<<"ay">>,<<16#aabbccddeeff:48>>}})},
    #{rows:=Rows} = scan(objects(D,APs,#{}),Profiles,full),
    ?assertEqual([{ap(2),wpa_psk,undefined},{ap(3),sae,profile(3)},{ap(4),enterprise,profile(4)},
                  {ap(5),owe,profile(5)},{ap(6),unsupported,undefined},{ap(7),open,profile(7)},
                  {ap(8),open,undefined}],
                 [{I,S,P} || #{id:=I,security:=S,saved:=P} <- Rows]).

untrusted_names_test() ->
    Raw = <<"Coffee",10,16#202E/utf8,0>>,
    D = #{dev(1)=>device(60,ap(1),lists:seq(1,5),[])},
    APs = #{ap(1)=>beacon(Raw,121,1,16#500),ap(2)=>beacon(<<255>>,81,0,0),
            ap(3)=>beacon(<<>>,80,0,0),ap(4)=>beacon(binary:copy(<<"x">>,33),75,0,0),
            ap(5)=>beacon(<<"東京"/utf8>>,58,1,16#40)},
    #{state:=connecting,ssid:=Name,rows:=[#{ssid:=Name,raw:=Raw,strength:=100},
        #{ssid:= <<"0xFF">>,raw:= <<255>>},#{ssid:= <<"東京"/utf8>>,security:=unsupported}]} =
        scan(objects(D,APs,#{}),#{},full),
    ?assertEqual(<<"0x",(binary:encode_hex(Raw))/binary>>,Name).

bounded_lookups_test() ->
    D = #{dev(1)=>device(30,<<"/">>,[1],lists:seq(1,200))},
    O = objects(D,#{ap(1)=>beacon(<<"one">>,50,0,0)},#{}),
    Denied = maps:from_list([{profile(N),{error,denied}} || N <- lists:seq(1,32)]),
    ?assertMatch(#{rows:=[#{saved:=undefined}]},scan(O,Denied,full)),
    ?assertMatch(#{rows:=[#{saved:=undefined}]},scan(O,#{profile(1)=>{error,timeout}},full)).
