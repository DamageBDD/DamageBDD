%% Read one consistent NetworkManager object tree. The status bar never
%% enumerates saved profiles. Only the open picker needs their public settings.
-module(erm_panel_wifi_scan).
-export([snapshot/2]).

-define(ROOT, <<"/org/freedesktop/NetworkManager">>).
-define(NM, <<"org.freedesktop.NetworkManager">>).
-define(DEVICE, <<"org.freedesktop.NetworkManager.Device">>).
-define(WIFI, <<"org.freedesktop.NetworkManager.Device.Wireless">>).
-define(AP, <<"org.freedesktop.NetworkManager.AccessPoint">>).
-define(PROFILE, <<"org.freedesktop.NetworkManager.Settings.Connection">>).

snapshot(Call,Detail) when Detail=:=summary; Detail=:=full ->
    case Call(<<"/org/freedesktop">>,<<"org.freedesktop.DBus.ObjectManager">>,
              <<"GetManagedObjects">>,<<>>,[]) of
        {ok,[#{?ROOT:=#{?NM:=NM}}=Objects]} when is_map(NM) ->
            Devices = paths(NM,<<"Devices">>,<<"Devices">>,64),
            Adapters = [adapter(Path,D,W) || Path <- Devices,
                #{?DEVICE:=D,?WIFI:=W} <- [maps:get(Path,Objects,none)],
                is_map(D), is_map(W), prop(D,<<"DeviceType">>,2)=:=2,
                prop(D,<<"Real">>,true)=:=true, prop(D,<<"Managed">>,true)=:=true],
            case lists:sort(Adapters) of
                [] -> empty(no_adapter);
                [Best|_] -> view(Best,NM,Objects,Call,Detail)
            end;
        _ -> empty(unavailable)
    end.

empty(State) -> #{state=>State,ssid=><<>>,strength=>0,rows=>[]}.

prop(Map,Key,Default) ->
    case maps:get(Key,Map,undefined) of {_,Value} -> Value; _ -> Default end.

paths(Map,Key,Kind,Limit) ->
    case prop(Map,Key,[]) of
        L when is_list(L) -> [P || P <- lists:sublist(L,Limit),valid_path(P,Kind)];
        _ -> []
    end.

valid_path(P,Kind) when is_binary(P),byte_size(P)<96 ->
    Prefix = <<?ROOT/binary,"/",Kind/binary,"/">>,
    N = byte_size(Prefix),
    case P of
        <<Prefix:N/binary,Id/binary>> when Id=/= <<>> ->
            lists:all(fun(C) -> C>=$0 andalso C=<$9 end,binary_to_list(Id));
        _ -> false
    end;
valid_path(_,_) -> false.

adapter(Path,D,W) ->
    %% Prioritize the active adapter over the order returned by the daemon.
    Rank = case prop(D,<<"State">>,0) of
        100 -> 0;
        N when is_integer(N), N>=40, N=<90 -> 1;
        30 -> 2;
        _ -> 3
    end,
    {Rank,Path,D,W}.

view({Rank,Path,D,W},NM,Objects,Call,Detail) ->
    Enabled = prop(NM,<<"WirelessEnabled">>,false)=:=true,
    Hardware = prop(NM,<<"WirelessHardwareEnabled">>,true)=:=true,
    State = case {Enabled andalso Hardware,prop(NM,<<"NetworkingEnabled">>,true),Rank} of
        {false,_,_} -> off;
        {_,false,_} -> unavailable;
        {_,_,0} -> connected;
        {_,_,1} -> connecting;
        _ -> disconnected
    end,
    View = (empty(State))#{device=>Path,interface=>display(prop(D,<<"Interface">>,<<>>)),
                           enabled=>Enabled,hardware_enabled=>Hardware,
                           last_scan=>prop(W,<<"LastScan">>,undefined),detail=>Detail},
    case State of
        off -> View;
        unavailable -> View;
        _ ->
            Active = prop(W,<<"ActiveAccessPoint">>,<<"/">>),
            APs = case Detail of
                summary -> [];
                full -> paths(W,<<"AccessPoints">>,<<"AccessPoint">>,256)
            end,
            Paths = case valid_path(Active,<<"AccessPoint">>) andalso Rank<2 of
                true -> [Active | lists:delete(Active,APs)];
                false -> APs
            end,
            Rows = [row(Id,AP,Ssid,Rank=:=0 andalso Active=:=Id) || Id <- Paths,
                #{?AP:=AP} <- [maps:get(Id,Objects,none)],is_map(AP),
                Ssid <- [prop(AP,<<"Ssid">>,undefined)],is_binary(Ssid),
                byte_size(Ssid)>0,byte_size(Ssid)=<32],
            Status = case Rows of
                [#{id:=Active,ssid:=Name,strength:=Strength,raw:=Raw,security:=Sec}|_] when Rank=:=0 ->
                    View#{ssid=>Name,strength=>Strength,active_id=>Active,
                          active_raw=>Raw,active_security=>Sec};
                [#{id:=Active,ssid:=Name,strength:=Strength}|_] when Rank=:=1 ->
                    View#{ssid=>Name,strength=>Strength};
                _ -> View
            end,
            case Detail=:=full andalso Rows=/=[] of
                true ->
                    Profiles = profiles(Call,paths(D,<<"AvailableConnections">>,<<"Settings">>,32)),
                    Status#{rows=>group(Rows,Profiles)};
                false -> Status
            end
    end.

row(Id,AP,Raw,Active) ->
    Strength = case prop(AP,<<"Strength">>,0) of
        N when is_integer(N) -> min(100,max(0,N));
        _ -> 0
    end,
    #{id=>Id,raw=>Raw,ssid=>display(Raw),active=>Active,strength=>Strength,
      bssid=>display(prop(AP,<<"HwAddress">>,<<>>)),security=>security(AP)}.

%% Preserve raw SSID bytes for matching and activation. Control characters,
%% bidi overrides and invalid UTF-8 must not alter the appearance of the list.
display(<<>>) -> <<>>;
display(B) when is_binary(B),byte_size(B)=<64 ->
    case unicode:characters_to_binary(B) of
        B ->
            case re:run(B,"[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]",[unicode,{capture,none}]) of
                nomatch -> B;
                match -> hex(B)
            end;
        _ -> hex(B)
    end;
display(_) -> <<>>.

hex(B) -> <<"0x",(binary:encode_hex(B))/binary>>.

%% NM80211ApSecurityFlags. Never infer an open network from an unknown
%% security mode, missing flags, or a legacy privacy-only (WEP) beacon.
security(AP) ->
    case {prop(AP,<<"Mode">>,2),prop(AP,<<"Flags">>,undefined),
          prop(AP,<<"WpaFlags">>,undefined),prop(AP,<<"RsnFlags">>,undefined)} of
        {2,F,W,R} when is_integer(F),is_integer(W),is_integer(R) ->
            K = W bor R,
            if
                K band 16#2200 =/= 0 -> enterprise;
                K band 16#100 =/= 0 -> wpa_psk;
                K band 16#400 =/= 0 -> sae;
                K band 16#1800 =/= 0 -> owe;
                K=:=0,F band 1=:=0 -> open;
                true -> unsupported
            end;
        _ -> unsupported
    end.

profiles(_,[]) -> [];
profiles(Call,[Path|Rest]) ->
    case Call(Path,?PROFILE,<<"GetSettings">>,<<>>,[]) of
        {ok,[#{<<"802-11-wireless">>:=Wifi}=Settings]} when is_map(Wifi) ->
            case prop(Wifi,<<"mode">>,<<"infrastructure">>) of
                <<"infrastructure">> ->
                    [{prop(Wifi,<<"ssid">>,undefined),key_type(Settings),
                      prop(Wifi,<<"bssid">>,undefined),Path}|profiles(Call,Rest)];
                _ -> profiles(Call,Rest)
            end;
        {error,timeout} -> [];
        {error,unavailable} -> [];
        _ -> profiles(Call,Rest)
    end.

key_type(#{<<"802-11-wireless-security">>:=Security}) when is_map(Security) ->
    case prop(Security,<<"key-mgmt">>,undefined) of
        <<"wpa-psk">> -> wpa_psk;
        <<"sae">> -> sae;
        <<"owe">> -> owe;
        <<"wpa-eap">> -> enterprise;
        <<"wpa-eap-suite-b-192">> -> enterprise;
        _ -> unsupported
    end;
key_type(#{<<"802-11-wireless-security">>:=_}) -> unsupported;
key_type(_) -> open.

%% Multiple radios advertising the same SSID and authentication scheme
%% share one row. Never collapse an open copy into a protected network.
group(Rows,Profiles) ->
    Sorted = lists:sort([{not A,-S,Name,Id,Row} ||
        #{active:=A,strength:=S,ssid:=Name,id:=Id}=Row <- Rows]),
    {_,Result} = lists:foldl(fun({_,_,_,_,#{raw:=Raw,security:=Sec,bssid:=Mac}=R},{Seen,Acc}) ->
        K = {Raw,Sec},
        case maps:is_key(K,Seen) of
            true -> {Seen,Acc};
            false ->
                Saved = [P || {N,T,B,P} <- Profiles,N=:=Raw,T=:=Sec,
                              T=/=unsupported,match_bssid(B,Mac)],
                {Seen#{K=>true},[R#{saved=>case Saved of [P|_] -> P; _ -> undefined end}|Acc]}
        end
    end,{#{},[]},Sorted),
    lists:reverse(Result).

match_bssid(undefined,_) -> true;
match_bssid(<<_:48>>=B,Mac) ->
    binary:encode_hex(B)=:=string:uppercase(binary:replace(Mac,<<":">>,<<>>,[global]));
match_bssid(_,_) -> false.
