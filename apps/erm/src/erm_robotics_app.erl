%% Simulation is the default. Only the separate Live kit page can request a port.
-module(erm_robotics_app).
-export([start_link/0,init/0]).

start_link() -> proc_lib:start_link(?MODULE,init,[],10000).

init() ->
    {Rows,Source}=erm_robotics_kit:catalogue(),
    S=initial(Rows,Source),
    case gtkgs:create_tree(root,erm_robotics_view:tree(Rows)) of
        {ok,[W]} ->
            case show_window(W,S) of
                {ok,Ready} ->
                    Mon=monitor(process,gtkgs:server()),
                    proc_lib:init_ack({ok,self()}),
                    loop(Ready#{monitor=>Mon});
                {error,_}=Error ->
                    try gtkgs:destroy(W) catch _:_ -> ok end,
                    proc_lib:init_ack(Error)
            end;
        {error,_}=Error ->
            %% GTKGS rolls back the partial tree. Preserve the failed node.
            proc_lib:init_ack(Error)
    end.

initial(Rows,Source) ->
    #{rows=>Rows,source=>Source,idx=>0,trial=>erm_robotics_trial:new(hd(Rows)),
      radio=>erm_robotics_live:new(),drafts=>#{},notes=>[],page=>lab,timer=>undefined,ui=>#{},
      msg=>"Your starter is ready. Make a prediction or try Step."}.

show_window(W,S) ->
    try gtkgs:set_stylesheet(?MODULE,erm_robotics_view:css())
    catch _:_ -> ok
    end,
    try render(S) of
        Ready ->
            case gtkgs:config(W,{map,true}) of
                ok ->
                    case gtkgs:sync() of
                        ok -> {ok,Ready};
                        {error,R} -> {error,{sync_failed,R}}
                    end;
                {error,R} -> {error,{map_failed,R}}
            end
    catch error:R -> {error,{initial_render_failed,R}}
    end.

%% Avoid replacing the lists (and their selections) during timer ticks.
render(#{ui:=Old}=S) ->
    UI=lists:foldl(fun({Id,Opts},Cache) ->
        Diff=[{K,V} || {K,V}<-Opts, maps:get({Id,K},Cache,undefined)=/=V],
        case Diff of
            [] -> Cache;
            _ ->
                Patch=case lists:keymember(items,1,Diff) of true->Opts;false->Diff end,
                case gtkgs:config(Id,Patch) of
                    ok -> lists:foldl(fun({K,V},A) -> A#{{Id,K}=>V} end,Cache,Patch);
                    {error,R} -> error({config_failed,Id,R})
                end
        end
    end,Old,erm_robotics_view:updates(S)),
    %% A native listbox is scrolled. Let GTK measure new rows before
    %% following a highlight beyond the first screen of a long sequence.
    #{plan:=Plan,pick:=Pick}=maps:get(trial,S),
    case length(Plan)>5 andalso (maps:get({rit_plan,selected_index},Old,-1)=/=Pick
            orelse maps:get({rit_plan,items},Old,[])=/=maps:get({rit_plan,items},UI)) of
        true -> erlang:send_after(50,self(),{follow,Pick});
        false -> ok
    end,
    S#{ui:=UI}.

follow(I,N) ->
    case {gtkgs:read(rit_plan,scroll_max),gtkgs:read(rit_plan,viewport_height)} of
        {Max,H} when is_number(Max),Max>0,is_number(H),H>0 ->
            Center=(I+0.5)*(Max+H)/N-H/2,
            gtkgs:config(rit_plan,{scroll_y,max(0,min(Max,Center))});
        _ -> ok
    end.

loop(#{monitor:=Mon,timer:=Timer,trial:=Trial}=S) ->
    receive
        {'DOWN',Mon,process,_,_} -> erm_robotics_live:close(S);
        {'DOWN',Other,process,_,_} -> loop(render(erm_robotics_live:down(Other,S)));
        %% All desktop launch paths share this GTK owner. Present the current
        %% window without changing lessons, replaying a command or starting BLE.
        present -> gtkgs:config(rit_window,{show,true}),loop(S);
        {apitor,Key,Event} -> loop(render(erm_robotics_live:event({Key,Event},S)));
        {gtkgs,rit_window,destroy,_,_} -> erm_robotics_live:close(S);
        {gtkgs,rit_close,click,close,_} ->
            erm_robotics_live:close(S),gtkgs:destroy(rit_window),ok;
        {follow,I} when I=:=map_get(pick,Trial),I>=0 ->
            follow(I,length(maps:get(plan,Trial))),loop(S);
        {timeout,Timer,advance} when is_reference(Timer) ->
            loop(render(playback(erm_robotics_trial:advance(Trial),S#{timer:=undefined})));
        {gtkgs,Field,change,_,_} when Field=:=rit_value_a; Field=:=rit_value_b ->
            loop(render(capture(S)));
        {gtkgs,Name,Event,_,[Index,_,true]} when (Event=:=select orelse Event=:=click),
                                               is_integer(Index),Index>=0 ->
            loop(render(select(Name,Index,S)));
        {gtkgs,_,click,Action,_} when Action=/=undefined ->
            loop(render(action(Action,S)));
        _ -> loop(S)
    end.

select(rit_hubs,I,#{page:=live}=S) -> erm_robotics_live:action({select,I},S);
select(_,_,#{radio:=#{phase:=Phase}}=S) when Phase=/=idle -> S;
select(rit_history,I,#{page:=book,notes:=Notes}=S) when I<length(Notes) ->
    {_,Body}=lists:nth(I+1,Notes),
    gtkgs:config(rit_saved_note,{text,Body}), S;
select(_,_,#{trial:=#{phase:=running}}=S) -> S;
select(rit_lessons,I,#{rows:=Rows,idx:=J}=S) when I<length(Rows),I=/=J ->
    switch(I,capture(S));
select(rit_plan,I,#{page:=lab,trial:=#{pick:=P}}=S) when I=/=P -> edit({pick,I},S);
select(_,_,S) -> S.

%% Only the active lesson owns the entry widgets. Hold the others in memory
%% for this session, including any paused replay and unsaved observation.
switch(I,S) ->
    Next=restore(I,S),
    fields(maps:get(trial,Next)),
    gtkgs:config(rit_body,{scroll_y,0}),
    Next.
restore(I,#{rows:=Rows,idx:=J,trial:=T,drafts:=Drafts}=S) ->
    Trial=maps:get(I,Drafts,erm_robotics_trial:new(lists:nth(I+1,Rows))),
    S#{idx:=I,trial:=Trial,radio:=erm_robotics_live:new(),drafts:=maps:remove(I,Drafts#{J=>T}),page:=lab,
       msg:="Experiment ready. Try changing one block at a time."}.

capture(#{trial:=#{phase:=ready}=T}=S) ->
    S#{trial:=T#{prediction:=read(rit_prediction)}};
capture(#{trial:=#{phase:=done,saved:=false}=T}=S) ->
    Values=case T of
        #{kind:=manual,id:=Id} when Id=:=gears;Id=:=friction -> {read(rit_value_a),read(rit_value_b)};
        _ -> maps:get(values,T)
    end,
    S#{trial:=T#{observation:=read(rit_observation),values:=Values}};
capture(S) -> S.

read(Id) -> unicode:characters_to_binary(gtkgs:read(Id,text)).
fields(#{prediction:=P,observation:=O,values:={A,B}}) ->
    gtkgs:config(rit_value_a,{text,A}),
    gtkgs:config(rit_value_b,{text,B}),
    gtkgs:config(rit_prediction,{text,P}),
    gtkgs:config(rit_observation,{text,O}).

action({ble,simulate},#{page:=live,radio:=#{phase:=idle},trial:=#{phase:=Phase}}=S)
  when Phase=:=ready;Phase=:=paused ->
    action(run,action({page,lab},S));
action({ble,Command},#{page:=live}=S) -> erm_robotics_live:action(Command,S);
action(_,#{radio:=#{phase:=Phase}}=S) when Phase=/=idle -> S;
action(stop,#{timer:=Timer,trial:=#{phase:=Phase}=T}=S) when Phase=:=running; Phase=:=paused ->
    case Timer of undefined -> ok; _ -> erlang:cancel_timer(Timer) end,
    S#{timer:=undefined,trial:=erm_robotics_trial:stop(T),msg:="Stopped. Your blocks and prediction are still here."};
action(_,#{trial:=#{phase:=running}}=S) -> S;
action({page,live},#{page:=live}=S) -> S;
action({page,live},S) ->
    gtkgs:config(rit_body,{scroll_y,0}),
    %% A scan before rehearsal remains useful for two minutes. Never reconnect.
    (capture(S))#{page:=live,msg:="An adult must supervise every live trial. Start with lights only."};
action({page,Page},S) when Page=:=lab; Page=:=code; Page=:=book ->
    gtkgs:config(rit_body,{scroll_y,0}),
    case Page of
        book -> notebook(S#{page:=book});
        code -> S#{page:=code,msg:="The scenario changes when you edit the blocks."};
        lab ->
            Text=case maps:get(transport,maps:get(trial,S)) of
                undefined -> "Back to your experiment.";
                _ -> "Switch off the robot. Record your own observation and save this trial."
            end,
            S#{page:=lab,msg:=Text}
    end;
action(next,#{idx:=I,rows:=Rows}=S) -> switch((I+1) rem length(Rows),capture(S));
action(_,#{page:=Page}=S) when Page=/=lab -> S;
action({kind,_},#{trial:=#{transport:=Info}}=S) when Info=/=undefined ->
    S#{msg:="This trial has a live attempt. Record your own observation."};
action({kind,K},#{trial:=#{saved:=false}}=Old) when K=:=simulation; K=:=manual ->
    #{trial:=T}=S=capture(Old),
    case K=:=simulation andalso erm_robotics_trial:measurement(T)=/=none of
        true -> explain(unsaved,S);
        false -> S#{trial:=T#{kind:=K},msg:="Record where your observation came from."}
    end;
action(save,S) -> save(capture(S));
action(Mode,S) when Mode=:=run;Mode=:=step ->
    #{trial:=T}=Captured=capture(S),
    case {unsaved(T),byte_size(maps:get(prediction,T))>4096} of
        {true,_} -> explain(unsaved,Captured);
        {_,true} -> explain(too_long,Captured);
        _ ->
            Result=erm_robotics_trial:play(Mode,T),
            Next=playback(Result,Captured),
            case {maps:get(phase,T),Result} of
                {done,{error,_}} -> ok;
                {done,_} -> fields(maps:get(trial,Next));
                _ -> ok
            end,
            Next
    end;
action(Action,S) -> edit(Action,capture(S)).

unsaved(#{phase:=done,saved:=false,observation:=Obs}=T) ->
    string:trim(Obs)=/= <<>> orelse erm_robotics_trial:measurement(T)=/=none;
unsaved(_) -> false.

edit(Action,#{trial:=T}=S) ->
    case erm_robotics_trial:edit(Action,T) of
        {ok,New} ->
            Reset=maps:get(phase,T)=:=done andalso maps:get(phase,New)=/=done,
            case {Reset,unsaved(T)} of
                {true,true} -> explain(unsaved,S);
                {true,false} ->
                    fields(New),
                    S#{trial:=New,msg:="New trial. Predict again and compare with your last result."};
                _ -> S#{trial:=New,msg:=edit_tip(Action)}
            end;
        {error,Reason} -> explain(Reason,S)
    end.
edit_tip(clear) -> "Plan cleared. Add a block, Undo or Restore starter.";
edit_tip(reset) -> "Starter blocks restored.";
edit_tip({pick,_}) -> "Choose Replace selected to change this block.";
edit_tip(_) -> "Change one thing, then compare the results.".

playback({after_ms,Delay,T},S) ->
    S#{timer:=erlang:start_timer(Delay,self(),advance),trial:=T,msg:="Running in the simulator. Stop keeps your blocks."};
playback({paused,T},S) -> S#{trial:=T,msg:="Paused. Step again or continue the simulation."};
playback({done,T},S) -> S#{trial:=T,msg:="Complete. Write what you noticed, then save the trial."};
playback({error,R},#{trial:=#{phase:=running}=T}=S) ->
    explain(R,S#{trial:=erm_robotics_trial:stop(T),timer:=undefined});
playback({error,R},S) -> explain(R,S).

save(#{trial:=#{saved:=true}}=S) -> S;
save(#{trial:=T}=S) ->
    case erm_robotics_trial:record(T) of
        {ok,Note} ->
            case erm_robotics_journal:save(Note) of
                {ok,_} -> S#{trial:=T#{saved:=true},msg:="Saved on this computer. Open Notebook to compare trials."};
                {error,R} -> S#{msg:=io_lib:format("Could not save (~p). Your note is still here.",[R])}
            end;
        {error,R} -> explain(R,S)
    end.

notebook(S) ->
    {Notes,Body,Message}=case erm_robotics_journal:recent(20) of
        {ok,[]} -> {[],"Save a completed trial to see your first note here.","No saved trials yet."};
        {ok,[{_,Text}|_]=L} -> {L,Text,"Select a trial to read your prediction and results."};
        {error,R} -> {[],"Your notebook could not be opened.",io_lib:format("Notebook unavailable (~p).",[R])}
    end,
    Items=[note_label(B) || {_,B}<-Notes],
    gtkgs:config(rit_history,[{items,Items},{selected_index,case Notes of [] -> -1; _ -> 0 end}]),
    gtkgs:config(rit_saved_note,{text,Body}),
    S#{notes:=Notes,msg:=Message}.

note_label(B) ->
    [First|Rest]=binary:split(B,<<"\n">>,[global]),
    Name=case First of <<"Lesson: ",Title/binary>> -> Title; _ -> First end,
    Stamp=case Rest of [<<"Saved: ",Date:10/binary,"T",Time:8/binary,_/binary>>|_] ->
        [Date," ",Time," UTC   "]; _ -> [] end,
    unicode:characters_to_binary([Stamp,string:slice(Name,0,55)]).

explain(Reason,S) -> S#{msg:=message(Reason)}.
message(limit) -> "Keep the plan within 16 blocks and 10 seconds.";
message(empty) -> "Add a block or restore the starter first.";
message(unsaved) -> "Save your observation or clear your notes and measurements first.";
message(measurement) -> "Fill both measurements with whole numbers or clear both.";
message(observation) -> "Write an observation before saving.";
message(unfinished) -> "Finish a simulation before saving.";
message(stale) -> "The plan changed. Run it again to save a matching result.";
message(too_long) -> "Shorten your note. Each field holds up to 4096 bytes.";
message(_) -> "That control is unavailable for this step.".

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

tree_test() ->
    Rows=erm_robotics_kit:lessons(),
    [{window,rit_window,Window,[{frame,rit_content,Opts,_}]}]=Tree=erm_robotics_view:tree(Rows),
    ?assertEqual("ECAI Robotics Lab",proplists:get_value(title,Window)),
    ?assertEqual("erm_robotics",proplists:get_value(wm_class,Window)),
    ?assertEqual(vertical,proplists:get_value(orient,Opts)),
    Names=names(Tree),
    ?assertEqual(length(Names),length(lists:usort(Names))),
    S=initial(Rows,local),
    ?assert(lists:all(fun({Id,_})->lists:member(Id,Names) end,erm_robotics_view:updates(S))),
    ?assertMatch(#{trial:=#{id:=traffic,plan:=[{led,red}|_]}},S).
names([]) -> [];
names([{_,Id,_,Kids}|Tail]) -> [Id|names(Kids)++names(Tail)];
names([{_,Id,_}|Tail]) -> [Id|names(Tail)].

rejected_prefix_test() ->
    S=initial(erm_robotics_kit:lessons(),local),
    T=maps:get(trial,S),
    ?assertMatch(#{trial:=#{phase:=ready,result:=undefined},timer:=undefined},
                 playback({error,limit},S#{trial:=T#{phase:=running}})).

drafts_test() ->
    #{trial:=T}=S=initial(erm_robotics_kit:lessons(),local),
    Second=restore(1,S#{trial:=T#{prediction:= <<"green">>}}),
    ?assertMatch(#{trial:=#{id:=pulse,prediction:= <<>>}},Second),
    ?assertMatch(#{trial:=#{id:=traffic,prediction:= <<"green">>}},restore(0,Second)).

note_label_test() ->
    ?assertEqual(<<"traffic">>,note_label(<<"Lesson: traffic\nOld format">>)),
    ?assertEqual(<<"2026-12-25 14:12:01 UTC   Traffic lights">>,
        note_label(<<"Lesson: Traffic lights\nSaved: 2026-12-25T14:12:01.123Z\n">>)).
-endif.
