-module(erm_robotics_app).
-export([start_link/0,init/0]).
start_link()->proc_lib:start_link(?MODULE,init,[],10000).
init()->
    S=gtkgs:server(),
    Buttons=[button(rit_red,"Red",{add,{led,red}}),button(rit_green,"Green",{add,{led,green}}),
      button(rit_blue,"Blue",{add,{led,blue}}),button(rit_motor1,"Motor 1",{add,{motor,1,1,1,500}}),
      button(rit_motor2,"Motor 2",{add,{motor,2,1,1,500}}),button(rit_wait,"Wait",{add,{wait,500}}),
      button(rit_undo,"Undo",undo),button(rit_clear,"Clear",clear)],
    Lessons=[Title || {_,Title,_,_}<-ecai_robotics_lessons:all()],
    {ok,[W]}=gtkgs:create_tree(S,[{window,rit_window,[{title,"ECAI Robotics Lab - Simulator"},{size,{760,720}},{orient,vertical}],[
      {label,rit_banner,[{label,{text,"SIMULATION ONLY | No physical robot connected"}},{border,8}]},
      {listbox,rit_lessons,[{items,Lessons},{proportion,1},{expand,true}]},
      {label,rit_question,[{label,{text,"Choose a lesson or build your own blocks."}}]},
      {frame,rit_blocks,[{orient,horizontal},{border,6}],Buttons},
      {listbox,rit_plan,[{items,[]},{proportion,1},{expand,true}]},
      {editor,rit_gherkin,[{text,""},{proportion,1},{expand,true}]},
      {entry,rit_prediction,[{text,""},{border,4}]},
      {entry,rit_observation,[{text,""},{border,4}]},
      {label,rit_note_hint,[{label,{text,"Prediction (first field) / observation (second field); saved locally only."}}]},
      {frame,rit_actions,[{orient,horizontal}],[
       button(rit_run,"Simulate",run),button(rit_save,"Save notebook",save),button(rit_stop,"STOP / clear",clear),button(rit_close,"Close",close)]},
      {label,rit_status,[{label,{text,"Ready"}}]}
    ]}]),
    ok=gtkgs:config(W,{map,true}),ok=gtkgs:sync(),proc_lib:init_ack({ok,self()}),loop([],traffic).
button(Id,Title,Data)->{button,Id,[{label,Title},{data,Data},{border,6}]}.
loop(P,Id)->
    receive
      {gtkgs,rit_lessons,click,_,[Index,_,true]} when is_integer(Index)->
          %% Existing GTKGS lists use zero-based indices.
          case catch lists:nth(Index+1,ecai_robotics_lessons:all()) of
              {I,_,Q,Plan}->gtkgs:config(rit_question,{label,{text,Q}}),show(Plan),loop(Plan,I);
              _->loop(P,Id)
          end;
      {gtkgs,_,click,{add,B},_}->P1=P++[B],case damage_robotics_plan:validate(P1) of
          ok->show(P1),loop(P1,Id);_->status("Plan too long or invalid"),loop(P,Id) end;
      {gtkgs,_,click,undo,_}->P1=case P of []->[];_->lists:droplast(P) end,show(P1),loop(P1,Id);
      {gtkgs,_,click,clear,_}->show([]),status("Cleared. No physical robot connected."),loop([],Id);
      {gtkgs,_,click,run,_}->case damage_robotics_plan:simulate(P) of {ok,#{duration_ms:=Ms,led:=Led}}->status(io_lib:format("Simulation complete: ~B ms model time, LED ~p, motors stopped.",[Ms,Led])); _->status("Add at least one valid block.") end,loop(P,Id);
      {gtkgs,_,click,save,_}->
          Result=try ecai_robotics_notebook:save(Id,read(rit_prediction),read(rit_observation)) catch _:_->{error,save_failed} end,
          status(io_lib:format("Notebook: ~p",[Result])),loop(P,Id);
      {gtkgs,_,click,close,_}->gtkgs:destroy(rit_window),ok;
      {gtkgs,rit_window,destroy,_,_}->ok;
      _->loop(P,Id)
    end.
read(W)->unicode:characters_to_binary(gtkgs:read(W,text)).
show(P)->
    gtkgs:config(rit_plan,{items,[lists:flatten(damage_robotics_plan:step(B))||B<-P]}),
    T=case damage_robotics_plan:gherkin(P) of {ok,G}->binary_to_list(G);_->"" end,
    gtkgs:config(rit_gherkin,{text,T}).
status(T)->gtkgs:config(rit_status,{label,{text,lists:flatten(T)}}).
