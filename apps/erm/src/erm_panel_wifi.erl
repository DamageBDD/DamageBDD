%% Keep all NetworkManager I/O off the GTK owner. A manual action can
%% preempt a status query, but two changes must never run concurrently.
-module(erm_panel_wifi).
-export([poll/1, opened/1, request/2, finish/3, stop/1]).
-ifdef(TEST).
-export([confirmed/2]).
-endif.

poll(#{popup:=Popup}=S) ->
    Delay = case Popup of #{kind:=wifi} -> 8000; _ -> 15000 end,
    erlang:send_after(Delay,self(),wifi_poll),
    case maps:is_key(wifi_job,S) of
        true -> S;
        false -> start(S,summary,summary)
    end.

opened(#{wifi_job:={_,write}}=S) -> S;
opened(S) -> start(stop(S),read,full).

request(#{wifi_job:={_,write}}=S,_) -> S;
request(#{wifi:=View}=S,Action) ->
    {Busy,Text} = case Action of
        {join,_,Row,_} -> {joining,["Connecting to ",maps:get(ssid,Row),"…"]};
        {disconnect,_,_} -> {disconnecting,"Disconnecting…"};
        {radio,true} -> {enabling,"Turning Wi-Fi on…"};
        {radio,false} -> {disabling,"Turning Wi-Fi off…"};
        scan -> {scanning,"Scanning for networks…"}
    end,
    Updated = View#{busy=>Busy,notice=>erm_panel_view:bin(Text)},
    start(publish(stop(S),Updated),write,Action).

start(S,Kind,Action) ->
    Owner = self(),
    Pid = spawn_link(fun() ->
        process_flag(sensitive,true),
        Result = try run(Action) catch _:_ -> {error,unavailable} end,
        Owner ! {wifi_result,self(),Result}
    end),
    S#{wifi_job=>{Pid,Kind}}.

stop(#{wifi_job:={Pid,_}}=S) ->
    exit(Pid,shutdown),
    maps:remove(wifi_job,S);
stop(S) -> S.

run(Mode) when Mode=:=summary; Mode=:=full -> erm_panel_wifi_nm:run(Mode);
run(Action) ->
    Goal = case Action of
        {join,D,#{raw:=Raw,security:=Security},_} -> {joined,D,Raw,Security};
        _ -> Action
    end,
    case erm_panel_wifi_nm:run(Action) of
        ok -> check(Goal);
        {scanning,_,_}=Scan -> check(Scan);
        Error -> Error
    end.

%% An accepted activation does not mean the password was accepted.
%% Report connected only after NM identifies the selected network as active.
check(scan) ->
    %% Compatibility fallback for services without the LastScan property.
    timer:sleep(2200),
    erm_panel_wifi_nm:run(full);
check(Goal) ->
    erlang:garbage_collect(),
    Duration = case Goal of
        {joined,_,_,_} -> 30000;
        {scanning,_,_} -> 12000;
        _ -> 6000
    end,
    await(Goal,erlang:monotonic_time(millisecond)+Duration).

await(Goal,Until) ->
    timer:sleep(900),
    View = erm_panel_wifi_nm:run(summary),
    case {confirmed(Goal,View),erlang:monotonic_time(millisecond)>=Until} of
        {true,_} -> erm_panel_wifi_nm:run(full);
        {false,false} -> await(Goal,Until);
        {false,true} when element(1,Goal)=:=scanning -> {error,scan_timeout};
        {false,true} -> {error,unconfirmed}
    end.

confirmed({joined,D,Raw,Sec},#{state:=connected,device:=D,active_raw:=Raw,active_security:=Sec}) -> true;
confirmed({scanning,D,Before},#{device:=D,last_scan:=After}) ->
    is_integer(After) andalso After>Before;
confirmed({radio,On},#{enabled:=On}) -> true;
confirmed({disconnect,D,_},#{state:=State,device:=D}) -> State=:=disconnected orelse State=:=off;
confirmed(_,_) -> false.

finish(#{wifi_job:={Pid,Kind},wifi:=Old}=S,Pid,Result) ->
    Next = maps:remove(wifi_job,S),
    case Result of
        #{state:=_} when Kind=:=summary ->
            %% A periodic signal change should not move the list under a
            %% finger, reset its scroll position or invalidate a password.
            Stable = [device,state,active_raw,active_id,active_security,hardware_enabled],
            %% A just-enabled adapter may have an empty list until its first scan.
            Keys = case Old of
                #{rows:=[]} -> [last_scan|Stable];
                _ -> Stable
            end,
            case {maps:get(popup,S),maps:with(Keys,Result)=:=maps:with(Keys,Old)} of
                {#{kind:=wifi},true} -> bars(Next,Result);
                {#{kind:=wifi},false} -> start(Next,read,full);
                _ -> publish(Next,Result)
            end;
        #{state:=_} -> publish(Next,Result);
        {error,Why} when Kind=:=write ->
            publish(Next,(maps:remove(busy,Old))#{notice=>message(Why)});
        _ -> publish(Next,#{state=>unavailable,rows=>[]})
    end;
finish(S,_,_) -> S.

bars(#{bars:=Bars}=S,View) ->
    S#{bars=>[erm_panel_view:wifi(B,View) || B <- Bars]}.

publish(#{popup:=P}=S,View) ->
    (bars(S,View))#{wifi=>View,popup=>erm_panel_wifi_ui:update(P,View)}.

message(permission) -> <<"NetworkManager denied this action. Check your session permissions.">>;
message(stale) -> <<"The network changed. Refresh and select it again.">>;
message(invalid_password) -> <<"Check the Wi-Fi password and try again.">>;
message(unconfirmed) -> <<"Change not confirmed. Check the signal and saved credentials.">>;
message(scan_timeout) -> <<"Scan still pending. Reopen the picker for the latest networks.">>;
message(timeout) -> <<"NetworkManager timed out. Refresh to check the connection.">>;
message(_) -> <<"NetworkManager could not complete the request. Refresh and try again.">>.
