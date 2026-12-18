-module(erm_gym_ui_tests).
-include_lib("eunit/include/eunit.hrl").

%% Only the isolated runner supplies a disposable home and a fake renderer.
-ifdef(ERM_GYM_ISOLATED).
gym_ui_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
     [fun solo/0, fun supervised/0, fun open_sets/0, fun resume_and_correct/0,
      fun validation/0, fun discard/0, fun stale_writer/0,
      fun plan_reuse/0, fun plan_solo/0, fun plan_with_trainer/0, fun resume_plan/0, fun stale_plan/0]}.

setup() ->
    Dir = filename:join(os:getenv("XDG_STATE_HOME"), integer_to_list(erlang:unique_integer([positive]))),
    true = os:putenv("ERM_GYM_STATE_DIR", Dir),
    {ok,Sup} = gtknode4_sup:start_link(#{mode => fake, backend => erm_games_ui_fake}),
    unlink(Sup),
    ok = gtknode4:await_ready(1000),
    Sup.

cleanup(Sup) ->
    ok = erm_gym:close(),
    gen_server:stop(Sup),
    os:unsetenv("ERM_GYM_STATE_DIR"),
    os:unsetenv("ERM_GYM_PROGRAM").

ref(Name) -> gen_server:call(gtkgs:server(), {read,whereis(erm_gym),Name,id}).
tree(R) -> [R | lists:append([tree(C) || C <- gtkgs:read(R,children)])].
button(Action) ->
    Buttons = [{A,R} || R <- tree(ref(gym_window)), gtkgs:read(R,type) =:= button,
                       {_,A} <- [gtkgs:read(R,data)]],
    case lists:keyfind(Action,1,Buttons) of
        {_,R} -> R;
        false -> error({missing_button,Action,[K || {K,_} <- Buttons]})
    end.

%% The owner receives a GTKGS event before it enters the event log. Await the
%% event, then use a synchronous status call as a barrier for the next gesture.
inject(R, Event, Payload) ->
    Cursor = gtkgs:event_cursor(),
    ok = gtkgs:inject(R,Event,Payload),
    wait(fun() -> lists:any(fun(E) -> maps:get(object,E) =:= R end,
                            gtkgs:events_since(Cursor)) end, 100),
    erm_gym:status().

wait(Check,N) ->
    case Check() of
        true -> ok;
        false when N > 0 -> timer:sleep(10), wait(Check,N-1);
        false -> error({timeout,erm_gym:status()})
    end.

click(Action) -> inject(button(Action),clicked,#{}).
type(Name,Text) -> inject(ref(Name),changed,#{text => Text}).
text(Name) -> gtkgs:read(ref(Name),text).
saved() ->
    {ok,_,M} = erm_gym_store:open(maps:get(id,erm_gym_program:demo())),
    M.

solo() ->
    {ok,Pid} = gymapp_gtkgs:start(),
    ?assertEqual({ok,Pid},erm_gym:show()),
    ?assertMatch(#{view := plan, sessions := 0},erm_gym:status()),
    ?assertMatch(#{view := guide},click(guide)),
    ?assertMatch(#{view := plan},click(back)),
    ?assertMatch(#{view := choose},click(choose)),
    click({day,2}),
    click({rest,60}),
    ?assertMatch(#{view := live, mode := solo, sets := 0},click(start)),
    ?assertMatch(#{selection := {1,2}},saved()),
    click(use_plan),
    ?assertEqual(<<"8">>,text(gym_reps)),
    type(gym_rpe, <<"7.5">>),
    Last = gtkgs:read(button(log),data),
    ?assertMatch(#{sets := 1, index := 1, remaining := 60},click(log)),
    %% Simulate a queued click delivered after the page was replaced.
    type(gym_reps, <<"7">>),
    Pid ! {gtkgs,ignored,click,Last,[]},
    ?assertMatch(#{sets := 1, index := 1},erm_gym:status()),
    ?assertMatch(#{remaining := 0},click(skip_rest)),
    ?assertMatch(#{remaining := 30},click(extend)),
    ?assertMatch(#{remaining := 60},click(restart_rest)),
    ?assertMatch(#{sets := 2, index := 2},click(log)),
    [begin type(gym_reps,<<"8">>), click(log) end || _ <- lists:seq(1,4)],
    ?assertMatch(#{view := review, done := 3, sets := 6},erm_gym:status()),
    type(gym_summary, <<"Solo notes">>),
    ?assertMatch(#{view := {record,1}, sessions := 1},click({finish,solo})),
    ok = gymapp_gtkgs:stop(Pid),
    ?assertEqual(#{open => false},erm_gym:status()),
    {ok,_} = erm_gym:show(),
    ?assertMatch(#{view := history, sessions := 1},click(history)),
    ?assertMatch(#{view := {record,1}},click({record,1})),
    ?assertMatch(#{active := undefined,history := [#{mode := solo,day := 2,
        note := <<"Solo notes">>,exercises := [#{logs := [#{rpe := <<"7.5">>},#{reps := <<"7">>}]}|_]}]},saved()).

supervised() ->
    {ok,_} = erm_gym:show(),
    ?assertMatch(#{mode := coach},click({mode,coach})),
    ?assertMatch(#{view := plan},click(start)),
    type(gym_coach, <<"Mira">>),
    ?assertMatch(#{mode := coach,view := live},click(start)),
    type(gym_reps, <<"6">>),
    type(gym_load, <<"Band">>),
    click({effort,7}),
    ?assertEqual(<<"7">>,text(gym_rpe)),
    type(gym_note, <<"Trainer cue">>),
    ?assertMatch(#{sets := 1},click(log)),
    ?assertMatch(#{view := review},click(review)),
    type(gym_summary, <<"Trainer review">>),
    ?assertMatch(#{view := live},click(live)),
    click(review),
    ?assertEqual(<<"Trainer review">>,text(gym_summary)),
    ?assertMatch(#{sessions := 1,view := {record,1}},click({finish,coach})),
    ?assertMatch(#{history := [#{mode := coach,coach := <<"Mira">>, note := <<"Trainer review">>,
        exercises := [#{status := partial,logs := [#{note := <<"Trainer cue">>,load := <<"Band">>}]},
                      #{status := skipped},#{status := skipped}]}]},saved()),
    click(export),
    [begin
        [Path] = filelib:wildcard(filename:join([os:getenv("HOME"),"Org","workouts","*."++Ext])),
        {ok,Bytes} = file:read_file(Path),
        [?assertNotEqual(nomatch,binary:match(Bytes,Value)) ||
            Value <- [<<"Mira">>,<<"Trainer review">>,<<"Trainer cue">>]]
    end || Ext <- ["csv","org"]].

open_sets() ->
    %% This tiny imported program has two distinct columns named Week 4.
    Row = #{name => <<"Row">>,sets => <<>>,reps => <<"20">>,load => <<"BW">>,
            result => <<"12,8">>,rpe => <<"7">>},
    Day = #{week => 4, day => 1, exercises => [Row]},
    Cycle = #{label => <<"Test cycle">>,
              workouts => [Day#{variant => <<"A">>},Day#{variant => <<"B">>}]},
    Program = #{version => 1, label => <<"Test plan">>,cycles => [Cycle],
                strength => [[<<"7">>,<<"Test guide">>]],aerobic => []},
    File = filename:join(os:getenv("HOME"),"open.json"),
    ok = file:write_file(File,json:encode(Program)),
    true = os:putenv("ERM_GYM_PROGRAM",File),
    {ok,#{id := Id}} = erm_gym_program:load(),
    {ok,_} = erm_gym:show(),
    click(choose), click({day,2}), click({rest,0}), click(start),
    ?assertEqual(<<>>,text(gym_reps)),
    type(gym_reps,<<"10Ea">>),
    ?assertMatch(#{sets := 1,remaining := 0,pending := 1},click(log)),
    type(gym_reps,<<"10">>),
    ?assertMatch(#{sets := 2,pending := 1},click(log)),
    ?assertMatch(#{view := review,done := 1},click(skip)),
    click({finish,solo}),
    ?assertMatch({ok,_,#{history := [#{variant := <<"B">>,exercises :=
        [#{result := <<"12,8">>,logs := [_,_]}]}]}},erm_gym_store:open(Id)).

resume_and_correct() ->
    {ok,_} = erm_gym:show(),
    click(start),
    type(gym_reps, <<"6">>),
    click(log),
    ?assertMatch(#{sets := 0},click(undo)),
    ?assertEqual(<<"6">>,text(gym_reps)),
    type(gym_reps, <<"7">>),
    click(log),
    ?assertMatch(#{paused := true},click(pause)),
    ?assertMatch(#{paused := false},click(pause)),
    type(gym_note, <<"Draft">>),
    wait(fun() ->
        case saved() of
            #{active := #{exercises := [#{draft := #{note := <<"Draft">>}}|_]}} -> true;
            _ -> false
        end
    end,200),
    %% The GTK4 WM close handler hides the window before notifying its owner.
    %% Close before the next debounce fires and verify the last edit survives.
    type(gym_note, <<"Latest draft">>),
    Monitor = monitor(process,whereis(erm_gym)),
    ok = gtkgs:inject(ref(gym_window),hidden,#{}),
    receive
        {'DOWN',Monitor,process,_,normal} -> ok
    after 2000 -> error(window_still_open) end,
    {ok,_} = erm_gym:show(),
    ?assertMatch(#{view := live,paused := true,sets := 1},erm_gym:status()),
    click(pause),
    ?assertEqual(<<"Latest draft">>,text(gym_note)),
    ?assertMatch(#{active := #{exercises := [#{logs := [#{reps := <<"7">>}]}|_]}},saved()).

validation() ->
    {ok,_} = erm_gym:show(),
    click(start),
    type(gym_reps, <<"8-10">>),
    ?assertMatch(#{view := live,sets := 0},click(log)),
    ?assertEqual(true,gtkgs:read(ref(gym_notice),show)),
    ?assertEqual(<<"8-10">>,text(gym_reps)),
    type(gym_reps, <<"8">>),
    type(gym_rpe, <<"11">>),
    ?assertMatch(#{sets := 0},click(log)),
    type(gym_rpe, <<"8">>),
    ?assertMatch(#{sets := 1},inject(ref(gym_note),activate,#{key => return,text => <<"Entered">>})),
    ?assertMatch(#{active := #{exercises := [#{logs := [#{note := <<"Entered">>}]}|_]}},saved()).

discard() ->
    {ok,_} = erm_gym:show(),
    click(start),
    click(pause),
    ?assertMatch(#{view := discard},click(discard)),
    ?assertMatch(#{active := #{}},saved()),
    ?assertMatch(#{view := plan,sessions := 0},click(confirm_discard)),
    ?assertMatch(#{active := undefined,history := []},saved()).

stale_writer() ->
    {ok,_} = erm_gym:show(),
    click(start),
    {ok,Other,M} = erm_gym_store:open(maps:get(id,erm_gym_program:demo())),
    ok = erm_gym_store:save(Other,M#{active := undefined}),
    type(gym_reps, <<"7">>),
    ?assertMatch(#{sets := 0},click(log)),
    ?assertEqual(true,gtkgs:read(ref(gym_notice),show)),
    ok = erm_gym:close(),
    ?assertMatch(#{active := undefined},saved()).

draft_day() ->
    #{plan_draft := #{selection := Key} = Draft} = saved(),
    {_,Day} = erm_gym_session:workout(Draft,Key),
    Day.

plan_reuse() ->
    {ok,_} = erm_gym:show(),
    click(edit_plan),
    click({form,add_cycle}), type(gym_plan_cycle,<<"New block">>), click(save_form),
    click(movement_library),
    click({library_page,2}), click({library_page,1}),
    type(gym_plan_search,<<"not present">>), click(find_movement),
    type(gym_plan_search,<<"BAND ROW">>), click(find_movement),
    click({reuse,1}),
    ?assertEqual(<<"Band row">>,text(gym_plan_name)),
    ?assertEqual(<<"8">>,text(gym_plan_reps)),
    type(gym_plan_load,<<"Light">>),
    click(save_form),
    #{exercises := [#{name := <<"Band row">>,uid := Id}]} = draft_day(),
    click({form,copy_day}),
    ?assertEqual(<<"2">>,text(gym_plan_day)),
    type(gym_plan_variant,<<"A">>), click(save_form),
    #{exercises := [#{uid := NewId,load := <<"Light">>}]} = draft_day(),
    ?assertNotEqual(Id,NewId),
    click(browse_plan), click({plan_cycle,1}), click({plan_day,2}),
    click(browse_plan), click({plan_cycle,2}), click({plan_day,2}),
    click(review_plan),
    click({review_change,2}), click({review_change,1}), click(publish_plan),
    click({mode,coach}), type(gym_coach,<<"Ada">>),
    ?assertMatch(#{view := live,mode := coach},click(start)),
    ?assertMatch(#{active := #{day := 2,variant := <<"A">>,coach := <<"Ada">>,
                    plan_info := #{mode := solo},exercises := [#{uid := NewId}] }},saved()).

plan_solo() ->
    {ok,_} = erm_gym:show(),
    ?assertMatch(#{view := planner},click(edit_plan)),
    click({form,add_day}),
    type(gym_plan_title,<<"Pull">>),
    type(gym_plan_note,<<"Use the cable station">>),
    type(gym_plan_week,<<"1">>),
    type(gym_plan_day,<<"1">>),
    click(save_form),
    ?assertEqual(true,gtkgs:read(ref(gym_notice),show)),
    ?assertEqual(<<"Pull">>,text(gym_plan_title)),
    type(gym_plan_day,<<"4">>),
    click(save_form),
    ?assertMatch(#{day := 4,exercises := []},draft_day()),
    click(review_plan),
    ?assertEqual(true,gtkgs:read(ref(gym_notice),show)),
    click({form,add_movement}),
    type(gym_plan_name,<<"Row">>),
    type(gym_plan_sets,<<"0">>),
    type(gym_plan_reps,<<"8">>),
    type(gym_plan_load,<<"25">>),
    type(gym_plan_rpe,<<"7.5">>),
    type(gym_plan_cue,<<"Pause at the top">>),
    click(save_form),
    ?assertEqual(true,gtkgs:read(ref(gym_notice),show)),
    ?assertEqual(<<"Row">>,text(gym_plan_name)),
    type(gym_plan_sets,<<"1">>),
    click(save_form),
    click({copy_movement,1}),
    click({form,{edit_movement,2}}),
    ?assertEqual(<<"Row">>,text(gym_plan_name)),
    type(gym_plan_name,<<"Cable row">>),
    type(gym_plan_reps,<<"10">>),
    click(save_form),
    click({move,2,up}),
    click({confirm,{delete_movement,2}}),
    click(cancel_form),
    ?assertMatch(#{exercises := [#{name := <<"Cable row">>},#{name := <<"Row">>}]},draft_day()),
    click({confirm,{delete_movement,2}}),
    click(confirm_edit),
    click(review_plan),
    ?assertMatch(#{view := plan},click(publish_plan)),
    ?assertNot(maps:is_key(plan_draft,saved())),
    ok = erm_gym:close(),
    {ok,_} = erm_gym:show(),
    ?assertMatch(#{view := live,mode := solo,total := 1},click(start)),
    ?assertMatch(#{active := #{day := 4,title := <<"Pull">>,day_note := <<"Use the cable station">>,
        plan_info := #{mode := solo,revision := 1},exercises := [#{name := <<"Cable row">>,
        cue := <<"Pause at the top">>,rpe := <<"7.5">>}]}},saved()),
    click(use_plan),
    ?assertEqual(<<"10">>,text(gym_reps)),
    ?assertEqual(<<"25">>,text(gym_load)),
    ?assertMatch(#{view := review,sets := 1},click(log)),
    ?assertMatch(#{sessions := 1},click({finish,solo})),
    %% Publishing a second revision can remove this day without rewriting the log.
    #{history := [Record]} = saved(),
    click(plan), click(edit_plan),
    click({confirm,delete_day}), click(confirm_edit),
    click(review_plan), click(publish_plan),
    ok = erm_gym:close(),
    {ok,_} = erm_gym:show(),
    ?assertMatch(#{plan_info := #{revision := 2},history := [Record],
                   custom_cycles := [#{workouts := [_,_,_]}]},saved()),
    click(history),
    ?assertMatch(#{view := {record,1}},click({record,1})).

plan_with_trainer() ->
    {ok,_} = erm_gym:show(),
    click(edit_plan),
    click({plan_mode,coach}),
    click({form,edit_day}),
    type(gym_plan_title,<<"Strength">>),
    click(save_form),
    click(review_plan),
    ?assertEqual(true,gtkgs:read(ref(gym_notice),show)),
    type(gym_plan_coach,<<"Mira">>),
    click({form,copy_week}),
    type(gym_plan_week,<<"3">>),
    click(save_form),
    ?assertMatch(#{view := plan},click(save_draft)),
    click(edit_plan),
    ?assertEqual(<<"Mira">>,text(gym_plan_coach)),
    click(review_plan),
    ?assertMatch(#{view := plan,mode := solo},click(publish_plan)),
    ?assertMatch(#{view := live,mode := solo},click(start)),
    ?assertMatch(#{active := #{mode := solo,coach := <<>>,week := 3,title := <<"Strength">>,
        plan_info := #{mode := coach,coach := <<"Mira">>,revision := 1}}},saved()).

resume_plan() ->
    {ok,_} = erm_gym:show(),
    click(edit_plan),
    click({form,add_cycle}),
    type(gym_plan_cycle,<<"Next cycle">>),
    click(save_form),
    ok = erm_gym:close(),
    {ok,_} = erm_gym:show(),
    %% An unfinished draft cannot replace the plan used for training.
    click(start),
    ?assertMatch(#{active := #{cycle := <<"Starter week">>},plan_draft := #{selection := {2,1}}},saved()),
    click(pause), click(discard), click(confirm_discard),
    click(edit_plan),
    click({form,rename_cycle}),
    ?assertEqual(<<"Next cycle">>,text(gym_plan_cycle)),
    click(cancel_form),
    click({confirm,discard_plan}),
    ?assertMatch(#{view := plan},click(confirm_edit)),
    ?assertEqual(#{},maps:with([plan_draft,custom_cycles,plan_info],saved())).

stale_plan() ->
    {ok,_} = erm_gym:show(),
    click(edit_plan),
    click({copy_movement,1}),
    click(review_plan),
    {ok,Other,M} = erm_gym_store:open(maps:get(id,erm_gym_program:demo())),
    Changed = M#{selection := {1,2}},
    ok = erm_gym_store:save(Other,Changed),
    ?assertMatch(#{view := planner},click(publish_plan)),
    ?assertEqual(true,gtkgs:read(ref(gym_notice),show)),
    ok = erm_gym:close(),
    ?assertEqual(Changed,saved()).
-endif.
