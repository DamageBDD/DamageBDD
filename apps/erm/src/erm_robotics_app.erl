-module(erm_robotics_app).
-export([start_link/0,init/0]).
start_link()->proc_lib:start_link(?MODULE,init,[],10000).
init()->
    {Catalogue,Notice}=lessons(fun ecai_robotics_lessons:all/0),
    Available=simulator_available(damage_robotics_plan),
    Ready=case Available of true->Notice; false->simulator_notice() end,
    case gtkgs:create_tree(root,window_tree(Catalogue,Ready)) of
        {ok,[W]} ->
            case map_window(W) of
                ok ->
                    proc_lib:init_ack({ok,self()}),
                    loop([],traffic,Catalogue,Available);
                {error,_}=Error ->
                    try gtkgs:destroy(W) catch _:_ -> ok end,
                    proc_lib:init_ack(Error)
            end;
        {error,_}=Error ->
            %% GTKGS rolls back the partial tree. Keep the failed node in the reply.
            proc_lib:init_ack(Error)
    end.

map_window(W) ->
    case gtkgs:config(W,{map,true}) of
        ok ->
            case gtkgs:sync() of
                ok -> ok;
                {error,R} -> {error,{sync_failed,R}}
            end;
        {error,R} -> {error,{map_failed,R}}
    end.

window_tree(Catalogue,Ready) ->
    Buttons=[button(rit_red,"Red",{add,{led,red}}),button(rit_green,"Green",{add,{led,green}}),
      button(rit_blue,"Blue",{add,{led,blue}}),button(rit_motor1,"Motor 1",{add,{motor,1,1,1,500}}),
      button(rit_motor2,"Motor 2",{add,{motor,2,1,1,500}}),button(rit_wait,"Wait",{add,{wait,500}}),
      button(rit_undo,"Undo",undo),button(rit_clear,"Clear",clear)],
    Lessons=[Title || {_,Title,_,_}<-Catalogue],
    %% A GtkWindow accepts a single child. The vertical box owns all controls.
    [{window,rit_window,[{title,"ECAI Robotics Lab - Simulator"},{size,{760,720}}],[
     {frame,rit_content,[{orient,vertical},{expand,true}],[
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
      {label,rit_status,[{label,{text,Ready}}]}
     ]}
    ]}].

%% Keep the displayed order and click indices tied to the same snapshot.
lessons(Load)->
    try
        Rows=[Row || {_,_,_,Plan}=Row <- Load(), is_list(Plan)],
        case Rows of
            []->builtin_lessons();
            _->{Rows,"Ready"}
        end
    catch
        error:undef->builtin_lessons();
        error:{bad_generator,_}->builtin_lessons()
    end.

builtin_lessons()->
    {[{traffic,"Traffic lights","Which colour will the light show at the end?",
       [{led,red},{wait,500},{led,green}]}],
     "Using the built-in lesson. ECAI lessons are unavailable."}.

simulator_available(Module)->
    code:ensure_loaded(Module) =:= {module,Module} andalso
        lists:all(fun(F)->erlang:function_exported(Module,F,1) end,
                  [validate,step,gherkin,simulate]).

simulator_notice()->
    "Simulation unavailable. Install or update damage_robotics_plan.".

button(Id,Title,Data)->{button,Id,[{label,Title},{data,Data},{border,6}]}.
loop(P,Id,Catalogue,Available)->
    receive
      {gtkgs,rit_lessons,Event,_,[Index,_,true]}
        when (Event=:=select orelse Event=:=click),
             is_integer(Index),Index>=0,Index<length(Catalogue)->
          %% Existing GTKGS lists use zero-based indices.
          {I,_,Q,Plan}=lists:nth(Index+1,Catalogue),
          gtkgs:config(rit_question,{label,{text,Q}}),
          case Available of
              true->show(Plan);
              false->status(simulator_notice())
          end,
          loop(Plan,I,Catalogue,Available);
      {gtkgs,_,click,save,_}->
          Result=try ecai_robotics_notebook:save(Id,read(rit_prediction),read(rit_observation)) catch _:_->{error,save_failed} end,
          status(io_lib:format("Notebook: ~p",[Result])),loop(P,Id,Catalogue,Available);
      {gtkgs,_,click,close,_}->gtkgs:destroy(rit_window),ok;
      {gtkgs,_,click,_,_} when not Available->
          status(simulator_notice()),loop(P,Id,Catalogue,Available);
      {gtkgs,_,click,{add,B},_}->P1=P++[B],case damage_robotics_plan:validate(P1) of
          ok->show(P1),loop(P1,Id,Catalogue,Available);_->status("Plan too long or invalid"),loop(P,Id,Catalogue,Available) end;
      {gtkgs,_,click,undo,_}->P1=case P of []->[];_->lists:droplast(P) end,show(P1),loop(P1,Id,Catalogue,Available);
      {gtkgs,_,click,clear,_}->show([]),status("Cleared. No physical robot connected."),loop([],Id,Catalogue,Available);
      {gtkgs,_,click,run,_}->case damage_robotics_plan:simulate(P) of {ok,#{duration_ms:=Ms,led:=Led}}->status(io_lib:format("Simulation complete: ~B ms model time, LED ~p, motors stopped.",[Ms,Led])); _->status("Add at least one valid block.") end,loop(P,Id,Catalogue,Available);
      {gtkgs,rit_window,destroy,_,_}->ok;
      _->loop(P,Id,Catalogue,Available)
    end.
read(W)->unicode:characters_to_binary(gtkgs:read(W,text)).
show(P)->
    gtkgs:config(rit_plan,{items,[lists:flatten(damage_robotics_plan:step(B))||B<-P]}),
    T=case damage_robotics_plan:gherkin(P) of {ok,G}->binary_to_list(G);_->"" end,
    gtkgs:config(rit_gherkin,{text,T}).
status(T)->gtkgs:config(rit_status,{label,{text,lists:flatten(T)}}).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

single_window_child_test()->
    {Catalogue,Notice}=builtin_lessons(),
    [{window,rit_window,_,[{frame,rit_content,Opts,Controls}]}]=window_tree(Catalogue,Notice),
    ?assertEqual(vertical,proplists:get_value(orient,Opts)),
    ?assertMatch({label,rit_banner,_},lists:keyfind(rit_banner,2,Controls)),
    ?assertMatch({listbox,rit_plan,_},lists:keyfind(rit_plan,2,Controls)),
    {label,rit_status,StatusOpts}=lists:keyfind(rit_status,2,Controls),
    ?assertEqual({text,Notice},proplists:get_value(label,StatusOpts)).

lesson_list_order_test()->
    Catalogue=[{second,"Blue","Blue?",[{led,blue}]},{first,"Red","Red?",[{led,red}]}],
    [{window,_,_,[{frame,_,_,Controls}]}]=window_tree(Catalogue,simulator_notice()),
    {listbox,rit_lessons,Opts}=lists:keyfind(rit_lessons,2,Controls),
    ?assertEqual(["Blue","Red"],proplists:get_value(items,Opts)).

missing_lessons_test()->
    {Rows,_}=lessons(fun()->erlang:error(undef) end),
    ?assertMatch([{traffic,_,_,[_|_]}],Rows),
    ?assertEqual(builtin_lessons(),lessons(fun()->[] end)).

lesson_order_test()->
    A={first,"First","Red?",[{led,red}]},
    B={second,"Second","Blue?",[{led,blue}]},
    ?assertEqual({[A,B],"Ready"},lessons(fun()->[A,invalid,B] end)).

missing_simulator_test()->
    ?assertNot(simulator_available(erm_missing_robotics_plan)),
    ?assertNot(simulator_available(?MODULE)).
-endif.
