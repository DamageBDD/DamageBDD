%% Native GTKGS controls. A single vertical box owns all window content.
-module(erm_robotics_view).
-export([tree/1, css/0, updates/1, titles/1]).

tree(Rows) ->
    [{window,rit_window,[{title,"ECAI Robotics Lab"},
                         {wm_class,"erm_robotics"},{wm_instance,"erm_robotics"},
                         {width,1050},{height,820},{min_width,0},{min_height,0},
                         {class,"rit_window"}],[
      box(rit_content,vertical,"rit_base",0,[{expand,true}],[
        box(rit_top,horizontal,"rit_top",8,[],[
          label(rit_brand,"ECAI Robotics Lab","rit_brand"),
          label(rit_banner,"APITOR   /   SIMULATION ONLY","rit_mode"),
          btn(rit_lab_tab,"Experiment",{page,lab},"rit_tab"),
          btn(rit_live_tab,"Live kit",{page,live},"rit_tab"),
          btn(rit_code_tab,"Gherkin",{page,code},"rit_tab"),
          btn(rit_book_tab,"Notebook",{page,book},"rit_tab"),
          btn(rit_emergency,"STOP KIT",{ble,stop},"rit_emergency"),
          btn(rit_close,"Close",close,"rit_tab")]),
        {scrolled,rit_body,[{orient,vertical},{hscroll,automatic},{vscroll,automatic},{expand,true}],[
          box(rit_layout,horizontal,"rit_layout",12,[{margin,12},{expand,true}],[
            sidebar(Rows),
            box(rit_right,vertical,"rit_workspace",8,[{hexpand,true},{width,610}],[
              lab(),live(),code_panel(),notebook()])])]},
        box(rit_foot,horizontal,"rit_foot",8,[],[
          label(rit_status,"","rit_status"),label(rit_source,"","rit_meta")])])
    ]}].

sidebar(Rows) ->
    box(rit_rail,vertical,"rit_paper",9,[{width,214}],[
      label(rit_number,"","rit_kicker"),
      {listbox,rit_lessons,[{items,titles(Rows)},{selected_index,0},{selection,single},
        {height,290},{vexpand,true},{class,"rit_lessons"},{accessible_label,"Experiments"}]},
      btn(rit_next,"Next experiment",next,"rit_soft"),
      label(rit_target,"THE GOAL","rit_kicker"),hint(rit_goal),
      label(rit_change,"CHANGE ONE THING","rit_kicker"),hint(rit_try),
      label(rit_safe,"Offline. No robot commands.","rit_meta")]).

lab() ->
    box(rit_lab,vertical,"rit_workspace",8,[{expand,true}],[
      box(rit_intro,vertical,"rit_paper",5,[],[
        row(rit_head,[label(rit_title,"","rit_title"),btn(rit_reset,"Restore starter",reset,"rit_soft")]),
        label(rit_question,"","rit_question"),
        row(rit_predict_row,[label(rit_predict_caption,"1   Predict","rit_step"),
           field(rit_prediction,"Prediction","I think the robot will...")])]),
      box(rit_edit,horizontal,"rit_paper",14,[],[
        box(rit_sequence,vertical,"rit_group",6,[{hexpand,true}],[
          row(rit_planhead,[label(rit_count,"","rit_step"),btn(rit_clear,"Clear",clear)]),
          {listbox,rit_plan,[{items,[]},{selection,single},{class,"rit_plan"},
             {height,195},{expand,true},{accessible_label,"Block sequence"}]},
          row(rit_order,[btn(rit_up,"Up",{move,-1}),btn(rit_down,"Down",{move,1}),
              btn(rit_delete,"Remove",delete),btn(rit_undo,"Undo",undo)])]),
        box(rit_palette,vertical,"rit_group",8,[{hexpand,true}],[
          row(rit_tools,[label(rit_tools_title,"Block editor","rit_step"),
                         btn(rit_replace,"Replace selected",replace,"rit_soft")]),
          label(rit_add_hint,"","rit_meta"),
          row(rit_lights,[lamp(rit_red,"Red",red),lamp(rit_yellow,"Yellow",yellow),
            lamp(rit_green,"Green",green),lamp(rit_blue,"Blue",blue),lamp(rit_off,"Off",off)]),
          row(rit_motors,[btn(rit_motor1,"Motor 1",{motor,1}),btn(rit_motor2,"Motor 2",{motor,2}),
                          btn(rit_wait,"Wait",wait),btn(rit_halt,"Stop block",{add,stop})]),
          label(rit_settings,"MOTOR SETTINGS   /   TIME ALSO SETS WAIT","rit_kicker"),
          row(rit_params,[btn(rit_dir,"Direction 1",direction),btn(rit_speed,"Speed 1",speed),
                          btn(rit_ms,"500 ms",time)]),
          label(rit_limit,"Up to 16 blocks and 10 seconds.","rit_meta")])]),
      box(rit_board,vertical,"rit_board",6,[],[
          row(rit_stats,[label(rit_phase,"","rit_phase"),label(rit_led,"","rit_lamp rit_off"),
              label(rit_m1,"","rit_reading"),label(rit_m2,"","rit_reading"),
              label(rit_timer,"","rit_reading")]),
          label(rit_result,"","rit_output"),
          label(rit_previous,"","rit_baseline"),
          row(rit_actions,[btn(rit_run,"Simulate",run,"rit_go"),btn(rit_step,"Step",step),
            btn(rit_stop,"Stop",stop,"rit_stop"),btn(rit_again,"New trial",again)])]),
      box(rit_notes,vertical,"rit_paper",4,[],[
          row(rit_record,[label(rit_observe_caption,"3   Observe","rit_step"),
             label(rit_from,"Source","rit_meta"),
             btn(rit_sim,"Simulation",{kind,simulation},"rit_soft"),
             btn(rit_kind,"My kit",{kind,manual},"rit_soft")]),
          box(rit_measure,horizontal,"rit_row",8,[{show,false}],[
              label(rit_caption_a,"","rit_hint"),reading(rit_value_a,"First measurement"),
              label(rit_caption_b,"","rit_hint"),reading(rit_value_b,"Second measurement")]),
          label(rit_observe_hint,"","rit_hint"),
          row(rit_note_row,[field(rit_observation,"Observation","What did you notice?"),
              btn(rit_save,"Save trial",save,"rit_primary")])])]).

live() ->
    box(rit_live,vertical,"rit_workspace",8,[{show,false},{expand,true}],[
        box(rit_device,vertical,"rit_paper",6,[],[
            row(rit_scan_row,[label(rit_find_label,"1   Find your Apitor","rit_step"),
                btn(rit_setup,"Set up Bluetooth",{ble,setup},"rit_primary"),
                btn(rit_scan,"Scan only",{ble,scan},"rit_soft")]),
            label(rit_radio_hint,"","rit_hint"),
            {listbox,rit_hubs,[{items,[]},{selection,single},{height,86},{class,"rit_hubs"},
                {accessible_label,"Model estimate, Bluetooth name and address"}]}]),
        box(rit_live_top,vertical,"rit_paper",6,[],[
            row(rit_live_head,[label(rit_live_title,"","rit_step"),
                btn(rit_back_lab,"Back to experiment",{page,lab},"rit_soft"),
                btn(rit_rehearse,"Simulate plan",{ble,simulate},"rit_primary")]),
            label(rit_live_limit,"","rit_hint"),
            {listbox,rit_live_blocks,[{items,[]},{selection,single},{height,118},
                {vexpand,true},{enable,false},{class,"rit_preview"},{accessible_label,"Plan for Robot J"}]}]),
        box(rit_safety,vertical,"rit_caution",5,[],[
            label(rit_safety_title,"3   Adult safety check","rit_step"),
            label(rit_safety_hint,"Secure the model with wheels lifted. Keep hands and hair clear. Stay at the power switch.","rit_hint"),
            label(rit_cut,"If motion continues or Bluetooth drops, switch the hub OFF immediately.","rit_danger")]),
        box(rit_live_board,vertical,"rit_board",9,[],[
            row(rit_live_row,[label(rit_live_status,"","rit_phase"),
                              label(rit_live_model,"JUNIOR   /   BLUETOOTH","rit_mode")]),
            label(rit_detail,"","rit_output"),
            row(rit_approval,[label(rit_confirm,"An administrator approves in the system dialog","rit_baseline"),
                btn(rit_request,"Ask an adult",{ble,approve},"rit_soft"),
                btn(rit_go,"Run once",{ble,go},"rit_go")])]),
        label(rit_live_bottom,"Switch the hub off before handling the model. Record what you saw in Experiment.","rit_hint")]).

code_panel() ->
    box(rit_code,vertical,"rit_paper",12,[{show,false},{expand,true}],[
       label(rit_scenario_title,"","rit_title"),
       label(rit_code_hint,"Generated from your blocks. This scenario runs in the simulator only.","rit_hint"),
       text_panel(rit_code_scroll,rit_gherkin,"Generated Gherkin"),
       btn(rit_back,"Back to experiment",{page,lab},"rit_primary")]).

notebook() ->
    box(rit_book,vertical,"rit_paper",10,[{show,false},{expand,true}],[
      label(rit_book_title,"My notebook","rit_title"),
      label(rit_private,"Up to 20 recent trials. Notes stay on this computer.","rit_hint"),
      {listbox,rit_history,[{height,140},{items,[]},{selection,single},
          {accessible_label,"Saved trials"},{class,"rit_plan"}]},
      text_panel(rit_saved_scroll,rit_saved_note,"Saved experiment"),
      btn(rit_to_lab,"Back to experiment",{page,lab},"rit_primary")]).

text_panel(Id,Name,Title) ->
    {scrolled,Id,[{expand,true},{height,330},{orient,vertical},{vscroll,automatic}],[
      {editor,Name,[{text,""},{editable,false},{wrap,true},{class,"rit_code"},
                    {accessible_label,Title},{expand,true}]}]}.

box(Id,Orientation,Class,Gap,Extra,Children) ->
    {frame,Id,[{orient,Orientation},{class,Class},{spacing,Gap}|Extra],Children}.
row(Id,Children) -> box(Id,horizontal,"rit_row",6,[],Children).
hint(Id) -> {label,Id,[{label,""},{align,fill},{wrap,true},{max_width_chars,22},{class,"rit_hint"}]}.
label(Id,Text,Class) ->
    Flex=case lists:member(Id,[rit_brand,rit_status,rit_title,rit_live_title,rit_find_label,rit_live_status,rit_confirm,rit_count,rit_tools_title,rit_observe_caption,rit_phase]) of
        true -> [{hexpand,true}]; false -> [] end,
    {label,Id,[{label,Text},{align,fill},{wrap,not lists:member(Id,[rit_banner,rit_caption_a,rit_caption_b,rit_from,rit_live_model])},{max_width_chars,72},{class,Class}|Flex]}.
reading(Id,Name) ->
    {entry,Id,[{accessible_label,Name},{change_events,true},{width_chars,5},
               {placeholder,"0"},{text,""},{hexpand,true}]}.
field(Id,Label,Hint) ->
    {entry,Id,[{placeholder,Hint},{text,""},{accessible_label,Label},{hexpand,true}]}.
lamp(Id,Name,C) -> btn(Id,Name,{add,{led,C}},"rit_"++atom_to_list(C)).
btn(Id,Text,Action) -> btn(Id,Text,Action,"rit_btn").
btn(Id,Text,Action,Class) ->
    Stretch=lists:member(Id,[rit_red,rit_yellow,rit_green,rit_blue,rit_off,rit_motor1,rit_motor2,
        rit_wait,rit_halt,rit_dir,rit_speed,rit_ms,rit_up,rit_down,rit_delete,rit_undo,rit_run,rit_step,rit_stop,rit_again]),
    {button,Id,[{label,Text},{class,Class},{data,Action},{hexpand,Stretch}]}.

titles(Rows) -> numbered([Title || {_,Title,_,_}<-Rows]).
numbered(L) -> [fmt("~2..0B   ~ts",[I,T]) || {I,T}<-lists:enumerate(L)].
fmt(F,A) -> unicode:characters_to_binary(io_lib:format(F,A)).
txt(Id,T) -> {Id,[{label,T}]}.
on(Id,Enabled) -> {Id,[{enable,Enabled}]}.

%% Only changed GTK properties are sent by the controller. Editable draft
%% fields are populated on a lesson switch, never on a timer refresh.
updates(#{rows:=Rows,idx:=I,trial:=T,page:=Page,source:=Source,msg:=Msg}=S) ->
    #{id:=Id,title:=Title,question:=Q,plan:=P,phase:=Phase,pick:=Pick,display:=Show,
      cursor:=Cur,replace:=Replace,speed:=Speed,direction:=Dir,ms:=Time,kind:=Kind}=T,
    #{goal:=Goal,try_next:=Try,observe:=Observation}=erm_robotics_kit:guide(Id),
    #{led:=Led,wheel_units:=#{1:=A,2:=B},duration_ms:=Elapsed}=Show,
    N=length(P), Live=Phase=:=running, Done=Phase=:=done, CanEdit=not Live,
    Has= N>0, HasPick=Has andalso Pick>=0 andalso Pick<N,
    {PhaseText,Output}=readout(Phase,Cur,N,P,Show),
    Measure=Kind=:=manual andalso Done andalso (Id=:=gears orelse Id=:=friction),
    {CaptionA,CaptionB}=case Id of
        gears -> {"Driving teeth","Driven teeth"};
        _ -> {"Paper (cm)","Cloth (cm)"}
    end,
    G=case erm_robotics_kit:gherkin(P) of {ok,X}->X; _-> <<"Add a block to create a scenario.">> end,
    Prior=case maps:get(previous,T) of
        undefined->[];
        #{led:=C,duration_ms:=Ms,wheel_units:=#{1:=M1,2:=M2}} ->
            fmt("Last trial    LED ~p     M1 ~B     M2 ~B     ~B ms",[C,M1,M2,Ms])
    end,
    RowsText=case Source of local->"Built-in lessons"; ecai->"ECAI lessons"; mixed->"ECAI + built-in lessons" end,
    Selected=case Replace of true->"Cancel replace";false->"Replace selected" end,
    Help=case Replace of
        true->fmt("Pick a block below to replace step ~B.",[Pick+1]);
        false->"Choose a colour or action to add a block."
    end,
    [{rit_lab,[{show,Page=:=lab}]},{rit_book,[{show,Page=:=book}]},{rit_code,[{show,Page=:=code}]},
     tab(rit_lab_tab,Page=:=lab),tab(rit_code_tab,Page=:=code),tab(rit_book_tab,Page=:=book),
     txt(rit_source,RowsText),txt(rit_number,fmt("EXPERIMENT   ~2..0B / ~2..0B",[I+1,length(Rows)])),
     {rit_lessons,[{selected_index,I},{enable,CanEdit}]},on(rit_next,CanEdit),
     txt(rit_goal,Goal),txt(rit_try,Try),txt(rit_title,Title),txt(rit_question,Q),
     txt(rit_count,fmt("2   Build    ~B / 16",[N])),
     {rit_plan,[{items,numbered([erm_robotics_kit:block(X)||X<-P])},{selected_index,Pick},{enable,CanEdit}]},
     txt(rit_ms,fmt("~B ms",[Time])),txt(rit_speed,fmt("Speed ~B",[Speed])),
     txt(rit_dir,fmt("Direction ~B",[Dir])),txt(rit_add_hint,Help),txt(rit_replace,Selected),
     txt(rit_limit,fmt("Plan time   ~B / 10000 ms",[erm_robotics_trial:duration(P)])),
     txt(rit_phase,PhaseText),
     {rit_led,[{label,fmt("LED  ~s",[string:uppercase(atom_to_list(Led))])},
               {classes,"rit_lamp rit_"++atom_to_list(Led)}]},
     txt(rit_m1,fmt("M1   ~B",[A])), txt(rit_m2,fmt("M2   ~B",[B])),
     txt(rit_timer,fmt("~B ms",[Elapsed])),txt(rit_result,Output),
     {rit_previous,[{show,Prior=/=[]},{label,Prior}]},
     txt(rit_run,case Phase of paused->"Continue"; done->"Run again"; _->"Simulate" end),
     {rit_measure,[{show,Measure},{enable,not maps:get(saved,T)}]},
     txt(rit_caption_a,CaptionA),txt(rit_caption_b,CaptionB),
     txt(rit_observe_hint,observation(T,Observation)),
     source_button(rit_sim,Kind=:=simulation,not Live andalso not maps:get(saved,T) andalso maps:get(transport,T)=:=undefined),
     source_button(rit_kind,Kind=:=manual,not Live andalso not maps:get(saved,T) andalso maps:get(transport,T)=:=undefined),
     {rit_gherkin,[{text,G}]},txt(rit_scenario_title,fmt("~ts  /  Gherkin",[Title])),
     on(rit_reset,CanEdit),on(rit_palette,CanEdit),on(rit_order,CanEdit),
     on(rit_prediction,Phase=:=ready),on(rit_clear,CanEdit andalso Has),
     on(rit_undo,maps:get(history,T)=/=[]),on(rit_replace,HasPick),
     on(rit_delete,HasPick),on(rit_up,HasPick andalso Pick>0),on(rit_down,HasPick andalso Pick<N-1),
     on(rit_run,CanEdit andalso Has),on(rit_step,CanEdit andalso Has),
     on(rit_again,Done),on(rit_stop,Live orelse Phase=:=paused),
     on(rit_save,Done andalso not maps:get(saved,T)),
     on(rit_observation,Done andalso not maps:get(saved,T)),
     txt(rit_status,Msg)] ++ erm_robotics_live:updates(S).

observation(#{transport:=#{outcome:=accepted}},_) ->
    "Bluetooth writes accepted. Switch power off. What actually happened?";
observation(#{transport:=Info},_) when Info=/=undefined ->
    "Run interrupted. Switch power off and describe what you observed.";
observation(#{kind:=simulation,id:=Id},_) when Id=:=gears;Id=:=friction ->
    "Choose My kit for a hands-on comparison with the power off.";
observation(#{kind:=simulation},Hint) -> Hint;
observation(#{id:=Id}=T,_) ->
    case {Id,erm_robotics_trial:measurement(T)} of
        {gears,none} -> "With power off, count the teeth of two meshing gears.";
        {friction,none} -> "Roll a loose wheel by hand. Measure both distances in whole centimetres.";
        {gears,invalid} -> "Use 1 to 9999 teeth for each gear or leave both blank.";
        {_,invalid} -> "Use 0 to 9999 cm for each roll or leave both blank.";
        {_,none} -> "Describe what you saw on your powered-off model.";
        {_,Reading} -> Reading
    end.

source_button(Id,Active,Enabled) ->
    {Id,[{enable,Enabled},{classes,case Active of true->"rit_primary";false->"rit_btn" end}]}.

tab(Id,Active) -> {Id,[{classes,case Active of true->"rit_tab rit_current";false->"rit_tab" end}]}.

readout(ready,_,_,[],_) -> {"Empty plan","Choose a block or restore the starter."};
readout(ready,_,_,_,_) -> {"Ready","Simulate all blocks or try Step. Motor units = speed x milliseconds."};
readout(done,_,_,_,_) -> {"Complete","Motors stopped. Compare the result with your prediction."};
readout(Phase,I,N,P,_) ->
    Name=case Phase of running->"Running";paused->"Step" end,
    {fmt("~s   ~B / ~B",[Name,I,N]),erm_robotics_kit:block(lists:nth(I,P))}.

css() -> <<
".rit_window, .rit_base { background: #eef2f4; color: #182c42; font-size: 14px; }\n"
".rit_top, .rit_board { background: #112d3b; color: #ffffff; padding: 9px 16px; }\n"
".rit_brand { font-size: 20px; font-weight: 800; color: #ffffff; }\n"
".rit_mode { font-size: 11px; font-weight: 700; letter-spacing: 1px; color: #80efd1; margin-right: 12px; }\n"
".rit_paper { background: #ffffff; color: #182c42; border: 1px solid #d9e2e7; border-radius: 14px; padding: 9px 12px; }\n"
".rit_board { border-radius: 14px; }\n"
".rit_title { font-size: 23px; font-weight: 800; color: #163447; }\n"
".rit_step, .rit_question { font-size: 15px; font-weight: 700; color: #173f52; }\n"
".rit_kicker { font-size: 11px; font-weight: 800; color: #08685c; letter-spacing: 1px; }\n"
".rit_hint, .rit_meta { font-size: 13px; color: #455d6c; }\n"
".rit_phase { color: #8cf5d3; font-size: 17px; font-weight: 800; }\n"
".rit_reading, .rit_lamp { padding: 5px 11px; border-radius: 8px; font-weight: 700; font-size: 14px; }\n"
".rit_reading { background: #24495a; color: #ffffff; }\n"
".rit_output { color: #e9f6fa; } .rit_baseline { color: #a9c7d3; font-size: 13px; }\n"
".rit_window list { background: #f1f6f8; color: #173447; border-radius: 9px; }\n"
".rit_window row { padding: 0; font-size: 13px; background: transparent; color: #203e52; border-radius: 7px; }\n"
".rit_window row:hover { background: #e1eef4; }\n"
".rit_window row:selected { background: #c1f3e3; color: #074f46; font-weight: 700; }\n"
".rit_window button { background: #e6eef3; color: #17394e; border: 1px solid #d7e2e8; border-radius: 8px; padding: 5px 10px; min-height: 23px; box-shadow: none; font-weight: 600; }\n"
".rit_window button.rit_tab { background: #244858; color: #e6f2f6; border-color: #406072; }\n"
".rit_window button.rit_tab.rit_current, .rit_window button.rit_go { background: #86f1c5; color: #073c36; border-color: #86f1c5; }\n"
".rit_window button.rit_soft { background: #dff5ef; color: #08685c; border-color: #c4e7db; }\n"
".rit_window button.rit_primary { background: #066c61; color: #ffffff; border-color: #066c61; }\n"
".rit_window button.rit_stop, .rit_window .rit_red { background: #ffe1dc; color: #922925; border-color: #f7beb4; }\n"
".rit_window .rit_yellow { background: #ffefb3; color: #754600; border-color: #f3d98a; }\n"
".rit_window .rit_green { background: #c4f1db; color: #0a5b3c; border-color: #a1e5c2; }\n"
".rit_window .rit_blue { background: #dceaff; color: #204989; border-color: #bacef0; }\n"
".rit_window .rit_off { background: #e9ecee; color: #384b56; border-color: #cedae1; }\n"
".rit_window button:hover { border-color: #087669; box-shadow: inset 0 0 0 1px #087669; }\n"
".rit_window button:disabled { opacity: 0.48; }\n"
".rit_window entry { background: #f6f9fb; color: #162e3d; border: 1px solid #c1d1db; padding: 4px 10px; border-radius: 8px; min-height: 26px; }\n"
".rit_window entry:focus-within { border-color: #087669; }\n"
".rit_window entry placeholder { color: #657985; }\n"
".rit_code, .rit_code text { background: #f4f8fa; color: #142f42; font-family: monospace; padding: 8px; }\n"
".rit_foot { background: #ffffff; border-top: 1px solid #dce4ea; padding: 7px 16px; }\n"
".rit_window .rit_preview row label:disabled, .rit_window .rit_hubs row label:disabled { color: #213e50; opacity: 1; }\n"
".rit_window button.rit_emergency { background: #b42327; color: #ffffff; border: 2px solid #ffb7ac; font-weight: 800; }\n"
".rit_caution { background: #fff6e2; border: 1px solid #efcc82; border-radius: 12px; padding: 12px; }\n"
".rit_danger { color: #90231e; font-weight: 700; }\n"
".rit_status { color: #135a55; font-weight: 600; }\n">>.
