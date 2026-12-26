%% The physical kit has its own page. Scanning never selects a device.
%% An adult reviews a frozen, completed simulation and approves one attempt.
-module(erm_robotics_live).
-export([new/0,busy/1,action/2,event/2,down/2,close/1,updates/1]).

new() -> #{phase=>idle,devices=>[],pick=>-1,job=>undefined,
           deadline=>0,step=>0,started=>false,until=>0,
           detail=>"Set up Bluetooth to turn it on and find your hub. Scanning alone sends no robot commands."}.

busy(#{radio:=#{phase:=Phase}}) -> Phase=/=idle.
close(#{radio:=#{job:=Job}}) -> erm_robotics_link:send(Job,stop).

action(stop,#{radio:=#{phase:=Phase}=B}=S) when Phase=/=idle ->
    close(S),
    set(S,B#{phase:=stopping},"Cancelling. Switch off the hub if it moves.");
action(setup,#{radio:=#{phase:=idle}}=S) ->
    start(setup,setup,S,new(),"Checking Bluetooth on this computer...");
action(scan,#{radio:=#{phase:=idle}}=S) ->
    start(scan,scanning,S,new(),"Scanning for Apitor hubs. No connection or motor commands...");
action({select,I},#{radio:=#{phase:=idle,devices:=Devices}=B}=S)
  when is_integer(I),I>=0,I<length(Devices) ->
    case valid_scan(B) of
        true -> set(S,B#{pick:=I},selection(lists:nth(I+1,Devices)));
        false -> set(S,new(),"Scan again to refresh the device list.")
    end;
action(approve,#{trial:=Trial,radio:=#{phase:=idle,pick:=I,devices:=D}=B}=S)
  when I>=0,I<length(D) ->
    Hub=lists:nth(I+1,D),
    case {valid_scan(B),erm_robotics_link:supported(Hub),eligibility(Trial)} of
        {false,_,_} -> set(S,new(),"Scan again to refresh the device list.");
        {_,false,_} -> set(S,B,selection(Hub));
        {true,true,ok} ->
            start({connect,Hub,Trial},approval,S,B,
                  "Adult, approve one trial in the system dialog. Stay at the power switch.");
        {_,_,Why} -> set(S,B,reason(Why))
    end;
action(go,#{trial:=Trial,radio:=#{phase:=ready,deadline:=End,job:=Job}=B}=S) ->
    case now_ms()<End andalso eligibility(Trial)=:=ok of
        true ->
            erm_robotics_link:send(Job,go),
            set(S,B#{phase:=playing,started:=true},
                "Live run. Keep hands clear and the power switch in reach.");
        false -> action(stop,S)
    end;
action(_,S) -> S.

hub_row({Address,Name}=Hub) ->
    Tag=case erm_robotics_link:supported(Hub) of
        true -> "Possible Robot J";
        false -> [erm_robotics_link:model(Name),"  /  scan only"]
    end,
    fmt("~ts     ~ts     ~ts",[Tag,Name,Address]).

selection({_,Name}=Hub) ->
    case erm_robotics_link:supported(Hub) of
        true -> "Possible Robot J. Ask an adult to check your blocks before requesting approval.";
        false -> fmt("~ts (~ts) is scan only. No commands sent. Use the simulator.",
                     [erm_robotics_link:model(Name),Name])
    end.

valid_scan(#{until:=Until}) -> now_ms()<Until.
now_ms() -> erlang:monotonic_time(millisecond).

eligibility(#{transport:=Info}) when Info=/=undefined -> used;
eligibility(#{observation:=O,values:=V}) when O=/= <<>>;V=/={<<>>,<<>>} -> notes;
eligibility(T) ->
    case erm_robotics_link:plan(T) of {ok,_}->ok; {error,E}->E end.

start(Request,Phase,S,B,Text) ->
    case erm_robotics_link:start(Request) of
        {ok,Job} -> set(S,B#{phase:=Phase,job:=Job,step:=0,started:=false},Text);
        {error,_} -> set(S,new(),reason(<<"missing">>))
    end.

set(S,B,Text) ->
    %% The persistent footer remains visible even with the live card scrolled away.
    Footer=case maps:get(phase,B) of
        setup -> "Your desktop may ask an administrator to start Bluetooth.";
        scanning -> "Scanning only. No connection will be made.";
        approval -> "Waiting for the system dialog. No robot commands sent.";
        connecting -> "Checking the selected device. Keep the power switch in reach.";
        ready -> "Run once starts the plan. STOP KIT cancels.";
        playing -> "Keep clear. Cut power immediately if the robot behaves unexpectedly.";
        _ -> Text
    end,
    S#{radio:=B#{detail:=Text},msg:=Footer}.

down(Mon,#{radio:=#{job:={_,Mon,_}}}=S) -> finish({error,<<"lost">>},S);
down(_,S) -> S.

event({Key,Event},#{radio:=#{job:={_,_,Key}}=B}=S) -> receive_event(Event,S,B);
event(_,S) -> S.

receive_event(service,S,#{phase:=setup}=B) ->
    set(S,B,"Starting Bluetooth. An adult may need to approve the system prompt.");
receive_event(power,S,#{phase:=setup}=B) ->
    set(S,B,"Turning on the Bluetooth adapter...");
receive_event(scanning,S,#{phase:=setup}=B) ->
    set(S,B#{phase:=scanning},"Bluetooth is on. Looking for nearby Apitor hubs...");
receive_event({device,{A,_}=Hub},S,#{phase:=scanning,devices:=D}=B) ->
    case erm_robotics_link:address(A) andalso length(D)<24 andalso not lists:keymember(A,1,D) of
        true -> S#{radio:=B#{devices:=D++[Hub]}};
        false -> S
    end;
receive_event(approved,S,#{phase:=approval}=B) ->
    set(S,B#{phase:=connecting},"Approved once. Checking the selected Robot J and requesting a motor stop...");
receive_event({ready,End},S,#{phase:=connecting}=B) ->
    countdown(S,B#{phase:=ready,deadline:=End});
receive_event(tick,S,#{phase:=ready}=B) ->
    countdown(S,B);
receive_event({step,N},#{trial:=#{plan:=P}}=S,#{phase:=playing,step:=Last}=B) ->
    case N=:=Last+1 andalso N=<length(P) of
        true ->
            Step=erm_robotics_kit:block(lists:nth(N,P)),
            set(S,B#{step:=N},fmt("Sending ~B of ~B    ~ts",[N,length(P),Step]));
        false -> action(stop,S)
    end;
receive_event(timeout,S,B) ->
    set(S,B#{phase:=stopping},"Timed out. Check the hub and switch off power.");
receive_event({finished,Result},S,_) -> finish(Result,S);
receive_event(_,S,_) -> S.

countdown(S,#{deadline:=End,job:={_,_,Key}}=B) ->
    case End-now_ms() of
        Left when Left>0 ->
            erlang:send_after(min(1000,Left),self(),{apitor,Key,tick}),
            set(S,B,fmt("Robot J services matched. Adult, press Run once within ~B s or cancel.",
                        [(Left+999) div 1000]));
        _ -> action(stop,S)
    end.

finish(Result,#{radio:=#{job:={_,Mon,_},phase:=Phase,started:=Ran,devices:=Devices,step:=N},
                trial:=#{plan:=P}=T}=S) ->
    erlang:demonitor(Mon,[flush]),
    case {Phase,Result} of
        {scanning,ok} ->
            Message=case Devices of
                [] -> "No Apitor hub found. Check power, close the phone app and scan again.";
                _ -> "Select your hub by name and address. Model names are estimates."
            end,
            set(S,(new())#{devices:=Devices,until:=now_ms()+120000},Message);
        {playing,ok} when N=:=length(P) ->
            record(S,T,accepted,N,"Writes accepted. Check the robot, switch it off and record what you saw.");
        _ ->
            Why=case Result of {error,R}->R; _-> <<"lost">> end,
            case Ran of
                true ->
                    Outcome=case Why of <<"stopped">>->interrupted;_->uncertain end,
                    record(S,T,Outcome,N,reason(Why));
                false -> set(S,new(),reason(Why))
            end
    end.

record(S,T,Outcome,N,Msg) ->
    %% No address, authentication data or physical success claim in the journal.
    Info=#{outcome=>Outcome,step=>N},
    set(S#{trial:=T#{kind:=manual,transport:=Info}},new(),Msg).

reason(simulate) -> "Finish simulating this plan, then return to Live kit.";
reason(notes) -> "Save or clear your existing observation before a live attempt.";
reason(saved) -> "Choose New trial and simulate again for a live attempt.";
reason(used) -> "One attempt per trial. Record what you saw, then start a new trial.";
reason(motors) -> "Use 500 or 1000 ms pulses and at most 3000 ms total motor time.";
reason(<<"denied">>) -> "Open Robotics as a regular desktop user.";
reason(<<"approval_denied">>) -> "Approval cancelled or refused. No robot commands sent. Scan again to retry.";
reason(<<"approval_unavailable">>) -> "System approval unavailable. Check the authentication agent in your ECAI Desktop session.";
reason(<<"approval_timeout">>) -> "Adult approval timed out. No robot commands sent. Scan again when ready.";
reason(<<"service_setup">>) -> "Bluetooth did not start. Check the system prompt and Bluetooth service, then retry setup.";
reason(<<"power_setup">>) -> "Bluetooth is blocked. Check airplane mode or the hardware switch, then retry setup.";
reason(<<"protocol">>) -> "Bluetooth helper version mismatch. Check hub power and update ECAI Desktop.";
reason(<<"missing">>) -> "Bluetooth helper unavailable. Repair ECAI Desktop or continue in simulation.";
reason(<<"no_bus">>) -> "Cannot reach the system D-Bus. Check the Bluetooth service.";
reason(<<"no_bluez">>) -> "Choose Set up Bluetooth to start the service and scan.";
reason(<<"no_adapter">>) -> "Choose Set up Bluetooth or check that a Bluetooth adapter is connected.";
reason(<<"discovery">>) -> "Bluetooth discovery failed. Check BlueZ permissions and scan again.";
reason(<<"not_found">>) -> "Hub unavailable. Check power, move closer and scan again.";
reason(<<"ambiguous">>) -> "More than one matching device. Isolate the intended hub and scan again.";
reason(<<"busy">>) -> "Hub or controller busy. Disconnect other controllers and phone apps.";
reason(<<"connect">>) -> "Could not connect. Switch off, check the hub and scan again.";
reason(<<"service">>) -> "Unsupported Robot J service or characteristics. Switch off the hub.";
reason(<<"notify">>) -> "Cannot subscribe to hub notifications. Switch off and check the kit.";
reason(<<"auth">>) -> "Robot J handshake failed. Switch off the hub.";
reason(<<"low_power">>) -> "Low battery. Switch off the robot now.";
reason(<<"expired">>) -> "Approval expired. Switch off and check the robot.";
reason(<<"stopped">>) -> "Cancelled. Check the robot and switch off the hub.";
reason(<<"stop_failed">>) -> "STOP unconfirmed. Turn the physical power switch OFF NOW.";
reason(<<"disconnect_failed">>) -> "Disconnect unconfirmed. Switch off the hub now.";
reason(<<"disconnected">>) -> "Bluetooth lost. Turn the physical power switch OFF NOW.";
reason(_) -> "Hub state unknown. Turn the physical power switch OFF NOW.".

fmt(F,A) -> unicode:characters_to_binary(io_lib:format(F,A)).
txt(Id,Value) -> {Id,[{label,Value}]}.
on(Id,B) -> {Id,[{enable,B}]}.

updates(#{radio:=#{phase:=Phase,detail:=Detail,pick:=I,devices:=D,step:=Step},
          page:=Page,trial:=#{plan:=P,title:=Title}=T}=S) ->
    Live=Page=:=live, Free=not busy(S), Ready=Phase=:=ready,
    CanSwitch=Free andalso maps:get(phase,T)=/=running,
    Supported=I>=0 andalso I<length(D) andalso erm_robotics_link:supported(lists:nth(I+1,D)),
    Eligibility=case Live of true->eligibility(T); false->simulate end,
    Limit=case Eligibility of
        ok -> fmt("~B blocks    ~B ms planned    ~B ms motor time",
                  [length(P),erm_robotics_trial:duration(P),lists:sum([Ms||{motor,_,_,_,Ms}<-P])]);
        _ -> reason(Eligibility)
    end,
    Tip=case Phase of
        setup -> "Starting Bluetooth is separate from approval to run the kit.";
        scanning -> "Searching by advertised name and Bluetooth service...";
        approval -> "Use the system dialog. Robotics never asks for your password.";
        connecting -> "Checking the hub name, address and Robot J services.";
        ready -> "Approved for one run only. Keep your hand near the switch.";
        playing -> "Stay at the switch. Cut power immediately if motion continues.";
        stopping -> "Check the model and switch it off.";
        idle when Supported -> "Confirm the address and printed model. Only Robot J supports live trials.";
        idle when D=:=[] -> "Close the phone app, switch on your hub and choose Set up Bluetooth.";
        idle -> "Close the phone app. Model names are estimates. Select your own hub."
    end,
    Banner=case {Live,Phase} of
        {false,_} -> "SIMULATION ONLY";
        {_,playing} -> "LIVE   /   ROBOT J";
        {_,ready} -> "CONNECTED";
        {_,stopping} -> "CHECK POWER";
        _ -> "APITOR   /   BLE"
    end,
    Status=case Phase of
        idle when Supported -> "Robot J selected";
        idle when D=/=[] -> "Discovery complete";
        idle -> "Live kit idle";
        setup -> "Setting up";
        approval -> "Waiting for an adult";
        scanning -> "Scanning";
        connecting -> "Connecting";
        ready -> "Approved for one run";
        playing -> "Live";
        stopping -> "Stopping"
    end,
    [{rit_live,[{show,Live}]},txt(rit_banner,Banner),
     {rit_live_tab,[{classes,case Live of true->"rit_tab rit_current";false->"rit_tab" end},
                    {enable,CanSwitch}]},
     on(rit_lab_tab,Free),on(rit_code_tab,CanSwitch),on(rit_book_tab,CanSwitch),
     on(rit_rail,Free),on(rit_back_lab,Free),
     {rit_emergency,[{show,not Free},{label,case Phase of
        setup -> "Cancel setup"; scanning -> "Cancel scan"; approval -> "Cancel approval";
        _ -> "STOP KIT" end}]},
     on(rit_scan,Free),on(rit_setup,Free),txt(rit_radio_hint,Tip),
     {rit_hubs,[{items,[hub_row(H) || H<-D]},{selected_index,I},{enable,Free}]},
     {rit_rehearse,[{show,Eligibility=:=simulate},{enable,Free andalso P=/=[]}]},
     on(rit_request,Free andalso Supported andalso Eligibility=:=ok),on(rit_go,Ready),
     txt(rit_live_status,Status),txt(rit_detail,Detail),
     txt(rit_live_title,fmt("2   Review ~ts",[Title])),
     txt(rit_live_limit,Limit),
     {rit_live_blocks,[{items,[fmt("~2..0B    ~ts",[J,erm_robotics_kit:block(X)]) ||
                                  {J,X}<-lists:enumerate(P)]},{selected_index,Step-1}]},
     txt(rit_safe,case Live of true->"Adult at power switch"; false->"Simulator only" end)].

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

stale_job_test() ->
    B=(new())#{phase:=connecting,job:={self(),make_ref(),make_ref()}},
    S=#{radio=>B,msg=>""},
    ?assertEqual(S,event({make_ref(),{ready,now_ms()+5000}},S)),
    ?assertEqual(S,down(make_ref(),S)).
approval_order_test() ->
    Key=make_ref(),B=(new())#{phase:=approval,job:={self(),make_ref(),Key}},
    S=#{radio=>B,msg=>""},
    ?assertEqual(S,event({Key,{ready,now_ms()+500}},S)),
    ?assertEqual(S,action(go,S)),
    Connected=event({Key,approved},S),
    ?assertMatch(#{radio:=#{phase:=connecting}},Connected),
    Cancelled=action(stop,Connected),
    receive {Key,stop}->ok after 100 -> error(no_stop) end,
    ?assertEqual(Cancelled,event({Key,{ready,now_ms()+500}},Cancelled)),
    ?assertEqual(Cancelled,event({Key,approved},Cancelled)).
expired_test() ->
    Key=make_ref(),B=(new())#{phase:=ready,job:={self(),make_ref(),Key},deadline:=now_ms()-1},
    S=#{radio=>B,trial=>#{},msg=>""},
    ?assertMatch(#{radio:=#{phase:=stopping}},action(go,S)),
    receive {Key,stop}->ok; {Key,go}->error(stale_approval) after 100 -> error(no_stop) end.
single_use_test() ->
    T=erm_robotics_trial:new(hd(erm_robotics_kit:lessons())),
    {ok,R}=erm_robotics_kit:simulate(maps:get(plan,T)),
    Ready=T#{phase:=done,result:=R},
    ?assertEqual(ok,eligibility(Ready)),
    ?assertEqual(notes,eligibility(Ready#{observation:= <<"Existing">>})),
    ?assertEqual(used,eligibility(Ready#{transport:=#{outcome=>uncertain}})),
    ?assertEqual(simulate,eligibility(T)).
-endif.
