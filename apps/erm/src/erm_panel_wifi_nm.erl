%% NetworkManager actions run in short-lived workers, never in the GTK owner.
%% Only the test build may substitute a private session bus for the system bus.
-module(erm_panel_wifi_nm).
-export([run/1, valid_password/2]).
-ifdef(TEST).
-export([run/2, profile/3, execute/2]).
-endif.

-define(BUS, <<"org.freedesktop.DBus">>).
-define(NM, <<"org.freedesktop.NetworkManager">>).
-define(ROOT, <<"/org/freedesktop/NetworkManager">>).
-define(WLAN, <<"802-11-wireless">>).
-define(SEC, <<"802-11-wireless-security">>).

-ifdef(TEST).
run(Action) ->
    case os:getenv("ERM_PANEL_TEST_SESSION") of
        "1" -> run(session,Action);
        _ -> run(system,Action)
    end.
open(session) -> erm_panel_dbus:open_link(self());
open(system) -> erm_panel_dbus:open_system_link(self()).
-else.
run(Action) -> run(system,Action).
open(system) -> erm_panel_dbus:open_system_link(self()).
-endif.

run(Bus,Action) ->
    Old = process_flag(sensitive,true),
    try
        {ok,Pid} = open(Bus),
        Monitor = monitor(process,Pid),
        try
            Deadline = erlang:monotonic_time(millisecond)+10000,
            receive
                {dbus_ready,Pid,_} -> ok;
                {'DOWN',Monitor,process,Pid,_} -> throw(unavailable)
            after 3500 -> throw(timeout)
            end,
            %% Resolve the current unique name first. A replaced daemon must
            %% not be able to inherit a selection halfway through an action.
            Send = fun(Dest,Path,Interface,Method,Sig,Args) ->
                Ref = make_ref(),
                Timeout = max(0,Deadline-erlang:monotonic_time(millisecond)),
                case Timeout of 0 -> throw(timeout); _ -> ok end,
                erm_panel_dbus:call(Pid,Dest,Path,Interface,Method,Sig,Args,Ref),
                receive
                    {dbus_reply,Ref,Response} -> Response;
                    {'DOWN',Monitor,process,Pid,_} -> throw(unavailable)
                after Timeout -> throw(timeout)
                end
            end,
            {ok,[<<$:, _/binary>>=Owner]} = Send(?BUS,<<"/org/freedesktop/DBus">>,
                                             ?BUS,<<"GetNameOwner">>,<<"s">>,[?NM]),
            Call = fun(P,I,M,S,A) -> Send(Owner,P,I,M,S,A) end,
            execute(Call,Action)
        after
            demonitor(Monitor,[flush]),
            unlink(Pid),
            catch gen_server:stop(Pid,normal,500)
        end
    catch
        throw:timeout -> {error,timeout};
        _:_ -> {error,unavailable}
    after
        process_flag(sensitive,Old)
    end.

execute(Call,Mode) when Mode=:=summary; Mode=:=full ->
    erm_panel_wifi_scan:snapshot(Call,Mode);
execute(Call,scan) ->
    case execute(Call,summary) of
        #{device:=D,enabled:=true,hardware_enabled:=true,last_scan:=Before} ->
            case result(Call(D,<<"org.freedesktop.NetworkManager.Device.Wireless">>,
                             <<"RequestScan">>,<<"a{sv}">>,[#{}])) of
                ok when is_integer(Before) -> {scanning,D,Before};
                Result -> Result
            end;
        _ -> {error,unavailable}
    end;
execute(Call,{radio,On}) when is_boolean(On) ->
    result(Call(?ROOT,<<"org.freedesktop.DBus.Properties">>,<<"Set">>,<<"ssv">>,
                [?NM,<<"WirelessEnabled">>,{<<"b">>,On}]));
execute(Call,{disconnect,Device,#{id:=AP,raw:=Raw,security:=Security}}) ->
    case execute(Call,summary) of
        #{device:=Device,state:=connected,active_id:=AP,active_raw:=Raw,active_security:=Security} ->
            result(Call(Device,<<"org.freedesktop.NetworkManager.Device">>,
                        <<"Disconnect">>,<<>>,[]));
        _ -> {error,stale}
    end;
execute(Call,{join,Device,Selected,Password}) ->
    %% Never act on a list index or a display label. Reject stale objects,
    %% including a security downgrade or a recycled AP path.
    case execute(Call,full) of
        #{device:=Device,rows:=Rows} ->
            Keys = [id,raw,bssid,security,saved],
            Match = maps:with(Keys,Selected),
            case [R || #{active:=false}=R <- Rows,maps:with(Keys,R)=:=Match] of
                [Row] -> join(Call,Device,Row#{remember=>maps:get(remember,Selected,false)},
                              Password);
                _ -> {error,stale}
            end;
        _ -> {error,stale}
    end.

join(Call,D,#{id:=AP,saved:=Profile},<<>>) when is_binary(Profile) ->
    result(Call(?ROOT,?NM,<<"ActivateConnection">>,<<"ooo">>,[Profile,D,AP]));
join(Call,D,#{id:=AP,saved:=undefined,security:=Security,remember:=Save}=Row,Password) ->
    case valid_password(Security,Password) of
        true ->
            case erm_dm_ops:run("/usr/bin/id",["-un"],1500) of
                {ok,User} when byte_size(User)>0 ->
                    case binary:match(User,[<<":">>,<<"\n">>,<<0>>]) of
                        nomatch ->
                            Settings = profile(Row,Password,User),
                            Persist = case Save of true -> <<"disk">>; false -> <<"volatile">> end,
                            result(Call(?ROOT,?NM,<<"AddAndActivateConnection2">>,
                                        <<"a{sa{sv}}ooa{sv}">>,
                                        [Settings,D,AP,#{<<"persist">>=>{<<"s">>,Persist}}]));
                        _ -> {error,permission}
                    end;
                _ -> {error,permission}
            end;
        false -> {error,invalid_password}
    end;
join(_,_,_,_) -> {error,stale}.

valid_password(open,<<>>) -> true;
valid_password(owe,<<>>) -> true;
valid_password(wpa_psk,P) when is_binary(P),byte_size(P)=:=64 ->
    re:run(P,<<"^[0-9A-Fa-f]{64}$">>,[{capture,none}])=:=match;
valid_password(S,P) when is_binary(P),byte_size(P)=<63,
        ((S=:=wpa_psk andalso byte_size(P)>=8) orelse (S=:=sae andalso byte_size(P)>=1)) ->
    binary:match(P,<<0>>)=:=nomatch andalso unicode:characters_to_binary(P)=:=P;
valid_password(_,_) -> false.

profile(#{ssid:=Name,raw:=Raw,security:=Kind,remember:=Save},Password,User) ->
    Conn = #{<<"id">>=>{<<"s">>,Name},<<"type">>=>{<<"s">>,?WLAN},
             <<"permissions">>=>{<<"as">>,[<<"user:",User/binary,":">>]},
             <<"autoconnect">>=>{<<"b">>,Save}},
    Settings = #{<<"connection">>=>Conn,?WLAN=>#{<<"ssid">>=>{<<"ay">>,Raw},
                                              <<"mode">>=>{<<"s">>,<<"infrastructure">>}}},
    case Kind of
        open -> Settings;
        owe -> Settings#{?SEC=>#{<<"key-mgmt">>=>{<<"s">>,<<"owe">>}}};
        _ ->
            Mgmt = case Kind of wpa_psk -> <<"wpa-psk">>; sae -> <<"sae">> end,
            Settings#{?SEC=>#{<<"key-mgmt">>=>{<<"s">>,Mgmt},<<"psk">>=>{<<"s">>,Password}}}
    end.

%% Error text can include submitted settings. Return only fixed categories.
result({ok,_}) -> ok;
result({error,timeout}) -> {error,timeout};
result({error,{Name,_}}) when is_binary(Name) ->
    case binary:match(Name,[<<"Denied">>,<<"NotAuthorized">>,<<"Permission">>]) of
        nomatch -> {error,failed};
        _ -> {error,permission}
    end;
result(_) -> {error,unavailable}.
