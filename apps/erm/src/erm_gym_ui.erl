%% GTKGS view. Row numbers refer to the displayed draft or workout snapshot.
-module(erm_gym_ui).
-export([open/0, close/0, draw/1, notice/1, clock/1, text/1]).

open() ->
    Priv = case code:priv_dir(erm) of
        {error,_} ->
            case filelib:is_dir("apps/erm/priv/erm_gym") of
                true -> "apps/erm/priv";
                false -> "priv"
            end;
        Dir -> Dir
    end,
    {ok,Css} = file:read_file(filename:join([Priv,"erm_gym","gym.css"])),
    ok = gtkgs:set_themed_stylesheet(erm_gym_style,Css),
    {gtkgs_ref,_,_} = gtkgs:create(window,gym_window,gtkgs:server(),
        [{title,"ERM Gym"},{wm_class,"erm_gym"},{wm_instance,"erm_gym"},
         {width,1110},{height,805},{min_width,700},{min_height,480},
         {class,"erm_gym"},{show,false}]),
    {gtkgs_ref,_,_} = gtkgs:create(frame,gym_root,gym_window,[{orient,vertical}]),
    ok.

close() ->
    try gtkgs:destroy(gym_window) catch _:_ -> ok end,
    try gtkgs:remove_stylesheet(erm_gym_style) catch _:_ -> ok end,
    ok.

text(Name) ->
    case gtkgs:read(Name,text) of
        T when is_binary(T) -> T;
        _ -> error({entry_unavailable,Name})
    end.

draw(#{rev := Rev,view := V,model := #{active := A} = M} = S) ->
    _ = gtkgs:destroy(gym_screen),
    Root = w(frame,gym_screen,{gym_root,Rev},[{orient,vertical},{expand,true}]),
    header(Root,V,A),
    w(label,gym_notice,Root,[{class,"notice"},{align,fill},{wrap,true},{show,false}]),
    Scroll = w(scrolled,gym_scroll,Root,[{orient,vertical},{expand,true},
        {hscroll,automatic},{vscroll,automatic}]),
    Page = col(Scroll,18,"page"),
    case V of
        plan -> plan(Page,S);
        planner -> planner(Page,S);
        choose -> choose(Page,S);
        live -> live(Page,A,maps:get(program,S),maps:get(history,M));
        guide -> guide(Page,maps:get(program,S));
        review -> summary(Page,A,true);
        discard -> discard(Page);
        history -> history(Page,maps:get(history,M),maps:get(page,S));
        {record,N} -> summary(Page,lists:nth(N,maps:get(history,M)),false)
    end,
    ok.

notice(T) -> gtkgs:config(gym_notice,[{label,T},{show,true}]).

header(Root,V,A) ->
    H = row(Root,8,"header"),
    Mark = box(H,horizontal,2,"logo",[{valign,center}]),
    [w(frame,undefined,Mark,[{class,"bar"},{min_height,Height},{min_width,Width},
        {valign,center}]) || {Width,Height} <- [{3,12},{4,20},{10,4},{4,20},{3,12}]],
    label(H,"ERM Gym","brand"),
    case A of
        undefined when V =:= planner ->
            label(H,"Plan editor","badge");
        undefined ->
            btn(H,"Training plan",plan,tab(V =:= plan orelse V =:= choose)),
            btn(H,"History",history,tab(V =:= history orelse is_tuple(V)));
        #{mode := Mode} ->
            label(H,mode(Mode),"badge"),
            label(H,short(day_label(A),32),"muted")
    end,
    space(H),
    case V of
        planner -> label(H,"DRAFT    /    Changes go live when you publish","muted");
        plan ->
            w(button,gym_appearance,H,[{icon_name,"preferences-system-symbolic"},
                 {class,"line"},{tooltip,"Theme & Appearance"},{accessible_label,"Theme & Appearance"},
                 {data,appearance}]),
            btn(H,"RPE guide",guide,"line");
        guide -> btn(H,"Back",back,"primary");
        live ->
            btn(H,"RPE guide",guide,"quiet"),
            w(label,gym_elapsed,H,[{label,clock_text(maps:get(elapsed,A))},{class,"time"}]),
            btn(H,case maps:get(paused,A) of true -> "Resume"; false -> "Pause" end,pause,"line"),
            btn(H,"Review",review,"primary");
        discard -> ok;
        _ -> btn(H,"RPE guide",guide,"line")
    end.

plan(Page,#{program := Program,model := #{selection := {_,W} = Key,mode := Mode}} = S) ->
    {Cycle,Day} = erm_gym_session:workout(Program,Key),
    Exercises = maps:get(exercises,Day),
    Title = row(Page,8,""),
    Heading = col(Title,4,""),
    M = maps:get(model,S),
    PlanName = case {maps:get(id,Program),is_map_key(custom_cycles,M)} of
        {<<"demo-v1">>,true} -> <<"My training plan">>;
        _ -> maps:get(label,Program)
    end,
    wrapped(Heading,PlanName,"title",32),
    attribution(Heading,maps:get(plan_info,M,#{})),
    btn(Title,[short(maps:get(label,Cycle),23),"    /    ",short(week(Day),17),"     ▾"],choose,"line"),
    Edit = case maps:is_key(plan_draft,M) of true -> "Resume draft"; false -> "Edit plan" end,
    btn(Title,Edit,edit_plan,"primary"),
    Split = row(Page,22,""),
    Left = box(Split,vertical,14,"",[{hexpand,true},{valign,start}]),
    Days = flow(Left,6,6),
    [btn(Days,["Day ",n(maps:get(day,D))],{day,I},tab(I =:= W)) ||
        {I,D} <- lists:enumerate(maps:get(workouts,Cycle)), same_week(D,Day)],
    extra(Left,"",maps:get(note,Day,<<>>),"instruction"),
    TableScroll = w(scrolled,undefined,Left,[{orient,vertical},{hexpand,true},
        {hscroll,automatic},{vscroll,never}]),
    Table = box(TableScroll,vertical,0,"card",[{hexpand,true},{min_width,535}]),
    Head = row(Table,6,"tablehead"),
    cell(Head,"#",30,"micro"),
    flex(Head,"MOVEMENT","micro"),
    [cell(Head,T,L,"micro") || {T,L} <- cols()],
    [plan_row(Table,I,E) || {I,E} <- lists:enumerate(Exercises)],
    wrapped(Left,"Result shows the workbook entry. New sets are saved in History.","muted",44),
    Right = box(Split,vertical,0,"side",[{valign,start},{min_width,310},{hexpand,false}]),
    Hero = col(Right,9,"hero"),
    label(Hero,"SESSION  /  " ++ string:uppercase(unicode:characters_to_list(week(Day))),"over"),
    label(Hero,["Day ",n(maps:get(day,Day))],"big"),
    extra(Hero,"",maps:get(title,Day,<<>>),"ivory"),
    wrapped(Hero,[quantity(length(Exercises),"movement"),"   ·   ",volume(Exercises)],"ivory",28),
    Options = col(Right,15,"options"),
    label(Options,"Train today","section"),
    Modes = box(Options,horizontal,4,"seg",[{homogeneous,true}]),
    btn(Modes,"Solo",{mode,solo},pill(Mode =:= solo)),
    btn(Modes,"With trainer",{mode,coach},pill(Mode =:= coach)),
    case Mode of
        solo -> wrapped(Options,"Log each set, rest and move straight to the next target.","body",27);
        coach ->
            wrapped(Options,"One device for trainer cues, set confirmation and final review.","body",27),
            entry(Options,gym_coach,maps:get(coach,S),"Trainer name",14)
    end,
    label(Options,"REST AFTER EACH SET","micro"),
    Presets = box(Options,horizontal,4,"",[{homogeneous,true}]),
    [btn(Presets,L,{rest,R},preset(R =:= maps:get(rest,S))) ||
        {R,L} <- [{0,"Off"},{60,"1m"},{90,"90s"},{120,"2m"},{180,"3m"}]],
    btn(Options,case Mode of solo -> "Start solo session    →"; coach -> "Start with trainer    →" end,
        start,"cta").

volume(Exercises) ->
    Targets = [erm_gym_session:target(E) || E <- Exercises],
    Total = lists:sum([N || N <- Targets,is_integer(N)]),
    Open = length([ok || open <- Targets]),
    case Open of
        0 -> quantity(Total,"planned set");
        _ -> [sets_text(Total),"   +   ",n(Open)," open"]
    end.

cols() -> [{"SETS",44},{"REPS",60},{"LOAD",73},{"RPE",45},{"RESULT",64}].

plan_row(Table,I,E) ->
    R = row(Table,6,"tr"),
    cell(R,pad(I),30,"index"),
    Name = box(R,vertical,3,"",[{hexpand,true},{valign,center}]),
    wrapped(Name,maps:get(name,E),"movement",22),
    extra(Name,"",maps:get(cue,E,<<>>),"muted"),
    warning(Name,E),
    [cell(R,display(maps:get(K,E)),L,"data") ||
        {K,{_,L}} <- lists:zip([sets,reps,load,rpe,result],cols())].

warning(P,#{warning := W}) when W =/= <<>> -> wrapped(P,W,"warn",24);
warning(_,_) -> ok.

%% Fixed-width value columns are independent of the lengths of source
%% strings. Wrap series (e.g. 70,72.5,75) instead of truncating a load.
cell(P,T,Width,C) ->
    w(label,undefined,P,[{label,T},{class,C},{min_width,Width},{max_width_chars,1},
                         {align,center},{wrap,true},{valign,center}]).

choose(Page,#{program := P,model := #{selection := Key}}) ->
    picker(Page,P#{selection => Key},plan).

picker(Page,#{cycles := Cycles,selection := {C,W} = Key} = Program,View) ->
    {Cycle,_} = erm_gym_session:workout(Program,Key),
    {Heading,Back,CycleAction,DayAction} = case View of
        planner -> {"Choose a day to edit",cancel_form,plan_cycle,plan_day};
        plan -> {"Choose a workout",plan,cycle,day}
    end,
    Title = row(Page,10,""),
    label(Title,Heading,"title"), space(Title),
    btn(Title,"Back",Back,"line"),
    Grid = row(Page,24,""),
    Left = box(Grid,vertical,12,"card pad",[{hexpand,true},{valign,start}]),
    label(Left,"Training cycles","section"),
    F = flow(Left,6,3),
    [btn(F,short(maps:get(label,Cy),24),{CycleAction,N},pill(C =:= N)) ||
        {N,Cy} <- lists:enumerate(Cycles)],
    Right = box(Grid,vertical,10,"card pad",[{min_width,350},{hexpand,true},{valign,start}]),
    wrapped(Right,maps:get(label,Cycle),"section",30),
    Ws = lists:enumerate(maps:get(workouts,Cycle)),
    Weeks = unique([{maps:get(week,D),maps:get(variant,D)} || {_,D} <- Ws]),
    [begin
        wrapped(Right,["Week ",n(Number),V],"micro",32),
        R = flow(Right,5,4),
        [btn(R,short(["Day ",n(maps:get(day,D)),optional(" · ",maps:get(title,D,<<>>))],20),
             {DayAction,N},pill(N =:= W)) ||
            {N,#{week := NW,variant := NV} = D} <- Ws, NW =:= Number,NV =:= V]
    end || {Number,V} <- Weeks].

same_week(#{week := W,variant := V},#{week := W,variant := V}) -> true;
same_week(_,_) -> false.

unique(L) -> lists:reverse(lists:foldl(fun(V,A) ->
    case lists:member(V,A) of true -> A; false -> [V|A] end end,[],L)).

%% Plan and session modes are independent. Build the working week on the
%% left and keep draft actions separate from the movement controls.
planner(Page,#{editor := #{screen := Screen,selection := Key} = E} = S) ->
    {Cycle,Day} = erm_gym_session:workout(E,Key),
    case Screen of
        overview -> overview(Page,E,Cycle,Day);
        browse -> picker(Page,E,planner);
        {form,Op} -> plan_form(Page,Op,Cycle,Day);
        {confirm,Op} -> confirm_edit(Page,Op,Cycle,Day);
        {library,Q,I,Rows} -> library(Page,Q,I,Rows);
        {review,I} -> plan_review(Page,E,Cycle,Day,maps:get(program,S),I)
    end.

overview(Page,#{mode := Mode,selection := {_,W}} = E,#{workouts := Days} = Cycle,Day) ->
    Title = row(Page,8,""),
    wrapped(Title,maps:get(label,Cycle),"title",32),
    space(Title),
    btn(Title,[short(week(Day),18),"    /    Browse"],browse_plan,"line"),
    btn(Title,"+ New cycle",{form,add_cycle},"line"),
    Split = row(Page,20,""),
    Left = box(Split,vertical,13,"",[{hexpand,true},{valign,start}]),
    Tabs = flow(Left,5,6),
    [btn(Tabs,["Day ",n(maps:get(day,D))],{plan_day,I},tab(I =:= W)) ||
        {I,D} <- lists:enumerate(Days), same_week(D,Day)],
    Bar = row(Left,6,""),
    DayHead = col(Bar,3,""),
    wrapped(DayHead,day_title(Day),"section",25),
    Rows = maps:get(exercises,Day),
    label(DayHead,volume(Rows),"muted"),
    btn(Bar,"Edit day",{form,edit_day},"line"),
    btn(Bar,"Copy day",{form,copy_day},"line"),
    case length(Days) > 1 of
        true -> btn(Bar,"Remove day",{confirm,delete_day},"danger");
        false -> ok
    end,
    extra(Left,"",maps:get(note,Day,<<>>),"instruction"),
    Table = col(Left,0,"card"),
    Head = row(Table,5,"tablehead"),
    flex(Head,["MOVEMENTS    /    ",pad(length(Rows))],"micro"),
    btn(Head,"From plan",movement_library,"line"),
    btn(Head,"+ Add movement",{form,add_movement},"primary"),
    case Rows of
        [] -> wrapped(col(Table,0,"pad"),"Start with a movement. You can copy it to add a second prescription.","body",54);
        _ -> [edit_row(Table,I,R,length(Rows)) || {I,R} <- lists:enumerate(Rows)]
    end,
    Side = box(Split,vertical,13,"",[{min_width,277},{valign,start}]),
    Tools = box(Side,vertical,10,"card pad",[{hexpand,false}]),
    label(Tools,"Plan this cycle","section"),
    Modes = box(Tools,horizontal,3,"seg",[{homogeneous,true}]),
    btn(Modes,"Solo",{plan_mode,solo},pill(Mode =:= solo)),
    btn(Modes,"With trainer",{plan_mode,coach},pill(Mode =:= coach)),
    case Mode of
        coach ->
            entry(Tools,gym_plan_coach,maps:get(coach,E),"Trainer name",12),
            wrapped(Tools,"Review together on this device. You can still train solo.","body",28);
        solo -> wrapped(Tools,"Build your own plan. Choose who joins each workout when you train.","body",28)
    end,
    btn(Tools,"Review plan    →",review_plan,"cta"),
    btn(Tools,"Save draft & exit",save_draft,"line"),
    btn(Tools,"Discard draft",{confirm,discard_plan},"danger"),
    Organize = col(Side,7,"card pad"),
    label(Organize,"SCHEDULE","micro"),
    btn(Organize,"+ Add day",{form,add_day},"primary"),
    btn(Organize,"Copy week",{form,copy_week},"line"),
    btn(Organize,"Rename cycle",{form,rename_cycle},"line"),
    case length(maps:get(cycles,E)) > 1 of
        true -> btn(Organize,"Remove cycle",{confirm,delete_cycle},"danger");
        false -> ok
    end.

edit_row(P,I,R,Count) ->
    Line = row(P,6,"tr"),
    label(Line,pad(I),"index"),
    movement_info(Line,R),
    case I > 1 of true -> move_button(Line,I,up,"↑","Move up"); false -> ok end,
    case I < Count of true -> move_button(Line,I,down,"↓","Move down"); false -> ok end,
    btn(Line,"Edit",{form,{edit_movement,I}},"line"),
    btn(Line,"Copy",{copy_movement,I},"quiet"),
    btn(Line,"Remove",{confirm,{delete_movement,I}},"danger").

move_button(P,I,Dir,Icon,Text) ->
    w(button,undefined,P,[{label,Icon},{valign,center},{data,{move,I,Dir}},
        {class,"preset step"},{tooltip,Text},{accessible_label,[Text,"   ",n(I)]}]).

movement_info(P,#{sets := Sets,reps := Reps,load := Load,rpe := Rpe} = R) ->
    Info = col(P,4,""),
    wrapped(Info,maps:get(name,R),"movement",32),
    Count = case Sets of <<>> -> "Open"; _ -> Sets end,
    wrapped(Info,[Count," × ",display(Reps),optional("   ·   Load ",Load),
                  optional("   ·   RPE ",Rpe)],"muted",36),
    extra(Info,"",maps:get(cue,R,<<>>),"small"),
    warning(Info,R).

library(Page,Q,I,Rows) ->
    H = row(Page,10,""),
    flex(H,"Reuse a movement","title"),
    btn(H,"Back",cancel_form,"line"),
    Filter = row(Page,10,""),
    entry(Filter,gym_plan_search,Q,"Search movement names",22),
    btn(Filter,"Search",find_movement,"primary"),
    wrapped(Page,"One example per movement, starting with this day and cycle. Check the targets before adding it.","body",80),
    Table = col(Page,0,"card"),
    case Rows of
        [] -> wrapped(col(Table,0,"pad"),"No matches. Try a shorter name, or add a new movement.","body",64);
        _ ->
            [begin
                Line = row(Table,10,"tr"),
                movement_info(Line,R),
                btn(Line,"Use targets",{reuse,N},"line")
            end || {N,R} <- lists:sublist(lists:enumerate(Rows),1+(I-1)*8,8)]
    end,
    Nav = row(Page,8,""),
    btn(Nav,"+ Add movement",{form,add_movement},"primary"),
    space(Nav),
    case I > 1 of true -> btn(Nav,"Previous",{library_page,I-1},"line"); false -> ok end,
    label(Nav,[n(length(Rows))," matches"],"muted"),
    case length(Rows) > I*8 of true -> btn(Nav,"Next",{library_page,I+1},"line"); false -> ok end.

plan_form(Page,Op,Cycle,Day) ->
    Card = col(Page,17,"card pad"),
    wrapped(Card,[maps:get(label,Cycle),"    /    ",day_label(Day)],"micro",70),
    form_fields(Card,Op,Cycle,Day),
    R = row(Card,8,""),
    btn(R,"Cancel",cancel_form,"line"),
    space(R),
    label(R,"Save before closing to keep these edits.","muted"),
    btn(R,"Save to draft",save_form,"cta").

form_fields(P,Op,#{label := Name},_) when Op =:= add_cycle; Op =:= rename_cycle ->
    {Heading,Value} = case Op of
        add_cycle -> {"New training cycle",<<>>};
        rename_cycle -> {"Rename cycle",Name}
    end,
    label(P,Heading,"title"),
    field(P,"Cycle name",gym_plan_cycle,Value,"e.g. Spring strength"),
    case Op of
        add_cycle -> label(P,"A new cycle starts with an empty Day 1 in Week 1.","body");
        _ -> ok
    end;
form_fields(P,copy_week,#{workouts := Days},Day) ->
    label(P,"Copy week","title"),
    W = 1 + lists:max([maps:get(week,D) || D <- Days]),
    wrapped(P,["Copy all days and targets from ",week(Day),
               " into an unused week. Workbook results and session logs stay with the originals."],"body",74),
    field(P,"New week number",gym_plan_week,integer_to_binary(W),"1–999");
form_fields(P,Op,#{workouts := Days},Day) when Op =:= add_day; Op =:= edit_day; Op =:= copy_day ->
    Heading = case Op of add_day -> "Add day"; edit_day -> "Edit day"; copy_day -> "Copy day" end,
    label(P,Heading,"title"),
    N = case Op of
        edit_day -> maps:get(day,Day);
        _ -> 1 + lists:max([maps:get(day,D) || D <- Days,same_week(D,Day)])
    end,
    Values = case Op of add_day -> #{}; _ -> Day end,
    field(P,"Day title",gym_plan_title,maps:get(title,Values,<<>>),"e.g. Upper body"),
    F = box(P,horizontal,14,"",[{homogeneous,true}]),
    field(F,"Week",gym_plan_week,integer_to_binary(maps:get(week,Day)),"1–999"),
    field(F,"Variant (optional)",gym_plan_variant,maps:get(variant,Day),"e.g. A or B"),
    field(F,"Day",gym_plan_day,integer_to_binary(N),"1–99"),
    field(P,"Instructions for the day",gym_plan_note,maps:get(note,Values,<<>>),"Shown before and during the workout"),
    wrapped(P,"Week, variant and day identify a slot. Change them to move a day or choose where to place a copy.","muted",74);
form_fields(P,Op,_,Day) ->
    {Heading,R} = case Op of
        add_movement -> {"Add movement",#{}};
        {reuse,Template} -> {"Add from plan",Template};
        {edit_movement,I} -> {"Edit movement",lists:nth(I,maps:get(exercises,Day))}
    end,
    label(P,Heading,"title"),
    field(P,"Movement",gym_plan_name,maps:get(name,R,<<>>),"Movement name"),
    Fields = box(P,horizontal,14,"",[{homogeneous,true}]),
    [field(Fields,T,Name,maps:get(K,R,<<>>),Hint) || {K,T,Name,Hint} <- [
        {sets,"Sets",gym_plan_sets,"Blank for open"},
        {reps,"Reps or time",gym_plan_reps,"8–10, 8ea or 30s"},
        {load,"Load",gym_plan_load,"BW or weight"},
        {rpe,"Target RPE",gym_plan_rpe,"1–10"}]],
    field(P,"Movement cue",gym_plan_cue,maps:get(cue,R,<<>>),"A reminder for every set"),
    warning(P,R),
    wrapped(P,"Leave sets blank to log an open number of sets. Renaming a movement starts a new cue history.","muted",78).

field(P,Caption,Name,V,Hint) ->
    F = col(P,6,""),
    label(F,Caption,"small"),
    entry(F,Name,V,Hint,9).

confirm_edit(Page,Op,Cycle,Day) ->
    C = col(Page,17,"card pad"),
    {Text,Action} = case Op of
        discard_plan -> {"Discard all unpublished edits?","Discard draft"};
        delete_cycle -> {["Remove ",maps:get(label,Cycle)," and all its days?"],"Remove cycle"};
        delete_day -> {["Remove ",day_label(Day)," and its movements?"],"Remove day"};
        {delete_movement,I} ->
            R = lists:nth(I,maps:get(exercises,Day)),
            {["Remove movement ",pad(I),"   /   ",maps:get(name,R),"?"],"Remove movement"}
    end,
    wrapped(C,Text,"title",43),
    label(C,"Only the draft will change. Saved workouts stay in History.","body"),
    R1 = row(C,9,""),
    btn(R1,"Keep editing",cancel_form,"primary"),
    btn(R1,Action,confirm_edit,"danger").

plan_review(Page,#{mode := Mode,coach := Name,cycles := Cs},Cycle,Day,#{cycles := Before},I) ->
    H = row(Page,10,""),
    flex(H,"Review plan","title"),
    btn(H,"Keep editing",cancel_form,"line"),
    {By,Save} = case Mode of
        solo -> {"Planning solo","Publish plan"};
        coach -> {["Review with ",Name],"Trainer approval & publish"}
    end,
    btn(H,Save,publish_plan,"cta"),
    Bar = row(Page,14,"strip"),
    wrapped(Bar,By,"ivory",28),
    space(Bar),
    Days = lists:sum([length(maps:get(workouts,C)) || C <- Cs]),
    label(Bar,[quantity(length(Cs),"cycle"),"   /   ",quantity(Days,"day")," in this plan"],"ivory"),
    wrapped(Page,"Publishing updates the plan on this device. Past sessions keep their original targets and notes.","body",85),
    {Label,Preview} = changes(Page,Before,Cs,{maps:get(label,Cycle),Day},I),
    Table = col(Page,0,"card"),
    Head = col(Table,6,"tablehead"),
    wrapped(Head,[Label,"    /    ",day_label(Preview)],"section",64),
    extra(Head,"",maps:get(note,Preview,<<>>),"body"),
    [begin
        Row = row(Table,12,"tr"),
        label(Row,pad(N),"index"),
        movement_info(Row,R)
    end || {N,R} <- lists:enumerate(maps:get(exercises,Preview))].

%% Compare days by cycle and slot, so changes in another week are visible
%% before approval too. A moved day leaves its old slot and fills a new one.
changes(Page,Before,Cs,Current,I) ->
    Old = slots(Before),
    New = slots(Cs),
    Changed = [{State,Key} || {State,Keys} <- [
        {"Added",maps:keys(maps:without(maps:keys(Old),New))},
        {"Updated",[K || {K,V} <- maps:to_list(New),is_map_key(K,Old),map_get(K,Old) =/= V]},
        {"Removed",maps:keys(maps:without(maps:keys(New),Old))}],
        Key <- lists:sort(Keys)],
    case Changed of
        [] ->
            label(Page,"No day or movement changes. Publishing will record this review.","body"),
            Current;
        _ ->
            {State,{Label,_,_,_} = Key} = lists:nth(I,Changed),
            Nav = row(Page,8,""),
            flex(Nav,[State," day    ·    Change ",n(I)," of ",n(length(Changed))],"section"),
            case I > 1 of true -> btn(Nav,"Previous",{review_change,I-1},"line"); false -> ok end,
            case I < length(Changed) of
                true -> btn(Nav,"Next change",{review_change,I+1},"line");
                false -> ok
            end,
            {Label,maps:get(Key,New,maps:get(Key,Old,undefined))}
    end.

slots(Cs) ->
    maps:from_list([{{L,W,V,N},D} || #{label := L,workouts := Ds} <- Cs,
                     #{week := W,variant := V,day := N} = D <- Ds]).

live(Page,#{paused := true} = A,_,_) ->
    Card = col(Page,20,"card pad"),
    label(Card,"Session paused","title"),
    label(Card,[day_label(A),"    /    ",sets_text(maps:get(sets,erm_gym_session:counts(A)))," logged"],"body"),
    label(Card,"The session and rest clocks are paused. You can close Gym and resume later.","body"),
    btn(Card,"Resume training",pause,"cta"),
    btn(Card,"Discard session",discard,"danger");
live(Page,#{index := Index, exercises := Rows, mode := Mode} = A,Program,History) ->
    Split = row(Page,22,""),
    Queue = box(Split,vertical,5,"card queue",[{min_width,242},{valign,start}]),
    Counts = erm_gym_session:counts(A),
    extra(Queue,"",maps:get(day_note,A,<<>>),"instruction"),
    label(Queue,[n(maps:get(done,Counts))," of ",n(length(Rows))," complete"],"section"),
    Progress = box(Queue,horizontal,4,"progress",[{homogeneous,true}]),
    [w(frame,undefined,Progress,[{min_height,5},{class,segment(N,Index,maps:get(status,E))}])
        || {N,E} <- lists:enumerate(Rows)],
    Names = [maps:get(name,R) || R <- Rows],
    [queue_row(Queue,N,Index,E,length([X || X <- Names,X =:= maps:get(name,E)]) > 1)
        || {N,E} <- lists:enumerate(Rows)],
    Right = box(Split,vertical,14,"",[{hexpand,true},{valign,start}]),
    E = erm_gym_session:current(A),
    Target = col(Right,10,"target"),
    Meta = row(Target,10,""),
    label(Meta,["MOVEMENT ",pad(Index),"  /  ",pad(length(Rows))],"over"),
    space(Meta),
    case Mode of
        coach -> wrapped(Meta,["Trainer   ",maps:get(coach,A)],"ivory",22);
        solo -> label(Meta,"SOLO","over")
    end,
    wrapped(Target,maps:get(name,E),"lift",34),
    Metrics = box(Target,horizontal,10,"metrics",[{homogeneous,true}]),
    [begin
        B = col(Metrics,3,""),
        label(B,K,"metric_label"),
        wrapped(B,V,"value",10)
    end || {K,V} <- [{"SET",set_no(E)}, {rep_label(E),display(maps:get(reps,E))},
                       {"LOAD",display(maps:get(load,E))},{"TARGET RPE",display(maps:get(rpe,E))}]],
    extra(Target,"Plan cue    ",maps:get(cue,E,<<>>),"ivory"),
    warning(Target,E),
    context(Target,E,Program),
    case erm_gym_session:trainer_cue(A,History) of
        none -> ok;
        {H,Cue} ->
            wrapped(Target,["Last cue from ",maps:get(coach,H),"   ·   ",date(H),"    /    ",Cue],"hint",60)
    end,
    case maps:get(rest,A) of
        0 -> ok;
        _ -> rest(Right,A)
    end,
    Card = col(Right,11,"card pad"),
    case erm_gym_session:editable(E) of
        true -> editor(Card,E,Mode);
        false ->
            label(Card,status_label(maps:get(status,E)),"section"),
            case maps:get(status,E) of
                done -> ok;
                _ -> btn(Card,"Reopen movement",reopen,"line")
            end
    end,
    logged(Card,E).

segment(_,_,done) -> "filled";
segment(_,_,S) when S =:= skipped; S =:= partial -> "missed";
segment(I,I,_) -> "current";
segment(_,_,_) -> "empty".

queue_row(Queue,N,Index,#{name := Name,status := S,sets := Qty,reps := Reps,logs := Logs},Repeated) ->
    Prefix = case S of done -> "✓"; skipped -> "–"; partial -> "◐"; _ -> pad(N) end,
    Caption = case Repeated of
        true -> [Prefix,"   ",short(Name,16),"   ",display(Qty),"×",short(display(Reps),6)];
        false -> [Prefix,"    ",short(Name,22)]
    end,
    Hint = [Name,"    ",display(Qty)," × ",display(Reps),"    •    ",sets_text(length(Logs))," logged"],
    C = case N =:= Index of true -> "item selected"; false -> "item" end,
    w(button,undefined,Queue,[{label,Caption},{class,C},{data,{select,N}},
                              {tooltip,Hint},{accessible_label,Hint}]).

short(B,N) ->
    case string:length(B) > N of true -> [string:slice(B,0,N-1),"…"]; false -> B end.

rep_label(E) ->
    case {erm_gym_session:timed(E),erm_gym_session:target(E)} of
        {true,_} -> "TIME";
        {_,open} -> "TOTAL REPS";
        _ -> "REPS"
    end.
set_no(#{logs := L,status := S} = E) ->
    N = length(L) + case S of pending -> 1; _ -> 0 end,
    case erm_gym_session:target(E) of
        open -> [n(N)," / ∞"];
        Max -> [n(N)," / ",n(Max)]
    end.

context(P,#{result := Result,rpe := Rpe} = E,#{strength := Guide}) ->
    Hint = case lists:keyfind(Rpe,1,Guide) of
        false -> [];
        {_,Text} -> ["RPE ",Rpe,"   ",Text]
    end,
    Hist = case Result of <<>> -> []; _ -> ["Sheet result   ",Result] end,
    Open = case erm_gym_session:target(E) of
        open ->
            Unit = case erm_gym_session:timed(E) of true -> " seconds logged"; false -> " reps logged" end,
            ["Open sets   ·   ",n(total_logged(maps:get(logs,E))),Unit];
        _ -> []
    end,
    case [X || X <- [Open,Hint,Hist], X =/= []] of
        [] -> ok;
        Parts -> wrapped(P,lists:join("      /      ",Parts),"hint",55)
    end.

total_logged(Logs) ->
    lists:sum([element(1,string:to_integer(V)) ||
               #{reps := V} <- Logs]).

rest(P,A) ->
    R = row(P,8,"rest"),
    w(label,gym_rest,R,[{label,rest_text(A)},{class,"rest_time"},{align,fill},{hexpand,true}]),
    btn(R,"Restart",restart_rest,"quiet"),
    btn(R,"+30s",extend,"quiet"),
    btn(R,"Skip rest",skip_rest,"quiet").

rest_text(#{remaining := 0,rest := N}) -> ["Rest    ",clock_text(N),"   ·   Ready"];
rest_text(#{remaining := N}) -> ["Rest    ",clock_text(N)].

clock(#{elapsed := T,paused := P,rest := R} = A) ->
    gtkgs:config(gym_elapsed,{label,clock_text(T)}),
    case R > 0 andalso not P of
        true -> gtkgs:config(gym_rest,{label,rest_text(A)});
        false -> ok
    end.

clock_text(S) when S < 3600 -> [pad(S div 60),":",pad(S rem 60)];
clock_text(S) -> [n(S div 3600),":",pad(S div 60 rem 60),":",pad(S rem 60)].

editor(Card,#{draft := D,logs := L} = E,Mode) ->
    Head = row(Card,8,""),
    flex(Head,case Mode of solo -> "Log this set"; coach -> "Trainer check" end,"section"),
    btn(Head,"Use targets",use_plan,"quiet"),
    Fields = box(Card,horizontal,12,"",[{homogeneous,true}]),
    {RepTitle,RepHint} = case erm_gym_session:timed(E) of
        true -> {"Duration","e.g. 15s"};
        false -> {"Actual reps","Count"}
    end,
    [begin
        Field = col(Fields,6,""),
        label(Field,Caption,"small"),
        entry(Field,Name,maps:get(Key,D),Placeholder,6)
    end || {Name,Caption,Key,Placeholder} <- [
        {gym_reps,RepTitle,reps,RepHint},
        {gym_load,"Actual load",load,"Load or BW"},
        {gym_rpe,"Actual RPE",rpe,"1–10"}]],
    Effort = row(Card,6,""),
    flex(Effort,"Quick RPE","small"),
    [btn(Effort,n(R),{effort,R},"preset effort") || R <- lists:seq(5,10)],
    Notes = case Mode of solo -> "Set note (optional)"; coach -> "Trainer cue or adjustment (optional)" end,
    entry(Card,gym_note,maps:get(note,D),Notes,18),
    Buttons = row(Card,8,""),
    Skip = case {L,erm_gym_session:target(E)} of
        {[],_} -> "Skip movement";
        {_,open} -> "Complete movement";
        _ -> "End movement early"
    end,
    btn(Buttons,Skip,skip,"quiet"),
    space(Buttons),
    btn(Buttons,case Mode of solo -> "Log set    ✓"; coach -> "Confirm set    ✓" end,log,"cta").

logged(_,#{logs := []}) -> ok;
logged(Card,#{logs := L}) ->
    H = row(Card,8,""),
    flex(H,"Logged sets","small"),
    btn(H,"Undo last set",undo,"quiet"),
    [wrapped(Card,log_text(N,D),"body",62) || {N,D} <- lists:enumerate(L)].

log_text(N,#{reps := Reps,load := Load,rpe := Rpe,note := Note}) ->
    ["Set ",n(N),"      ",rep_text(Reps),optional("    •    Load ",Load),
        optional("    •    RPE ",Rpe),optional("     /     ",Note)].

rep_text(<<"1">>) -> "1 rep";
rep_text(V) ->
    case binary:last(string:lowercase(V)) of
        $s -> V;
        _ -> [V," reps"]
    end.
sets_text(N) -> quantity(N,"set").
quantity(1,Word) -> ["1 ",Word];
quantity(N,Word) -> [n(N)," ",Word,"s"].

optional(_,<<>>) -> [];
optional(Prefix,V) -> [Prefix,V].

summary(Page,#{exercises := Rows,mode := Mode,note := Note} = A,Review) ->
    #{done := Done,total := Total,sets := Sets} = erm_gym_session:counts(A),
    Meta = row(Page,12,""),
    H = col(Meta,5,""),
    label(H,case {Review,Done =:= Total} of
        {true,_} -> "Review session";
        {false,true} -> "Session complete";
        {false,false} -> "Partial session"
    end,"title"),
    wrapped(H,[date(A),"    /    ",maps:get(cycle,A),"    /    ",day_label(A),
        "    /    ",mode(Mode),optional("   ·   ",maps:get(coach,A))],"body",56),
    attribution(H,maps:get(plan_info,A,#{})),
    extra(H,"",maps:get(day_note,A,<<>>),"muted"),
    case Review of
        true ->
            btn(Meta,"Back to session",live,"line"),
            Caption = case Mode of solo -> "Save session"; coach -> "Trainer sign-off" end,
            btn(Meta,Caption,{finish,Mode},"cta");
        false ->
            btn(Meta,"History",history,"line"),
            btn(Meta,"Export CSV + Org",export,"primary")
    end,
    Stats = row(Page,28,"strip"),
    label(Stats,[sets_text(Sets)," logged"],"ivory"),
    label(Stats,[n(Done)," of ",n(Total)," movements complete"],"ivory"),
    label(Stats,clock_text(maps:get(elapsed,A)),"ivory"),
    case Review of
        true ->
            Notes = col(Page,7,""),
            label(Notes,case Mode of solo -> "Session notes"; coach -> "Trainer feedback" end,"small"),
            entry(Notes,gym_summary,Note,"What should change next time?",20),
            case Done < Total of
                true -> wrapped(Notes,["Saving now records a partial session. Only logged sets count. ",
                          "Drafts will be cleared and unfinished movements marked partial or skipped."],"warn",92);
                false -> ok
            end;
        false when Note =/= <<>> -> wrapped(Page,Note,"body",80);
        _ -> ok
    end,
    Table = col(Page,0,"card"),
    [detail(Table,I,E,Review) || {I,E} <- lists:enumerate(Rows)],
    case Review of true -> btn(Page,"Discard session",discard,"danger"); false -> ok end.

detail(P,N,#{name := Name,logs := L,status := S} = E,Review) ->
    Row = row(P,15,"tr"),
    label(Row,pad(N),"index"),
    Info = col(Row,4,""),
    wrapped(Info,Name,"movement",42),
    wrapped(Info,["Plan     ",display(maps:get(sets,E))," × ",display(maps:get(reps,E)),
        optional("    •    Load ",maps:get(load,E)),optional("    •    RPE ",maps:get(rpe,E))],"muted",48),
    extra(Info,"Plan cue    ",maps:get(cue,E,<<>>),"small"),
    [wrapped(Info,log_text(I,Log),"body",65) || {I,Log} <- lists:enumerate(L)],
    case maps:get(draft,E) =/= erm_gym_session:empty() of
        true -> label(Info,"Unlogged draft","warn");
        false -> ok
    end,
    label(Row,case {S,L} of {pending,[]} -> "Not started"; _ -> status_label(S) end,case S of done -> "good"; _ -> "muted" end),
    case Review of true -> btn(Row,"View",{select,N},"line"); false -> ok end.

status_label(done) -> "Complete";
status_label(pending) -> "In progress";
status_label(partial) -> "Partial";
status_label(skipped) -> "Skipped".

discard(Page) ->
    Card = col(Page,18,"card pad"),
    label(Card,"Discard this session?","title"),
    wrapped(Card,"All sets and notes in the current session will be removed. Saved history will stay intact.","body",68),
    R = row(Card,10,""),
    btn(R,"Keep training",live,"primary"),
    btn(R,"Discard permanently",confirm_discard,"danger").

history(Page,H,PageNo) ->
    label(Page,"Training history","title"),
    case H of
        [] ->
            Card = col(Page,18,"card pad"),
            label(Card,"No saved sessions for this plan yet.","section"),
            btn(Card,"Choose a workout",plan,"primary");
        _ ->
            Table = col(Page,0,"card"),
            [begin
                R = row(Table,14,"tr"),
                Info = col(R,4,""),
                wrapped(Info,[maps:get(cycle,A),"    /    ",day_label(A)],"movement",46),
                wrapped(Info,[date(A),"    ·    ",mode(maps:get(mode,A)),
                        optional("   /   ",maps:get(coach,A))],"muted",48),
                #{done := Done,total := Total,sets := Sets} = erm_gym_session:counts(A),
                label(R,case Done =:= Total of true -> "Complete"; false -> "Partial" end,"muted"),
                label(R,sets_text(Sets),"small"),
                label(R,clock_text(maps:get(elapsed,A)),"time"),
                btn(R,"View session",{record,N},"line")
            end || {N,A} <- lists:sublist(lists:enumerate(H),(PageNo-1)*8+1,8)],
            Pager = row(Page,8,""),
            case PageNo > 1 of true -> btn(Pager,"Newer",{page,PageNo-1},"line"); false -> ok end,
            space(Pager),
            case length(H) > PageNo*8 of
                true -> btn(Pager,"Older",{page,PageNo+1},"line");
                false -> ok
            end
    end.

guide(Page,Program) ->
    label(Page,"Rate of perceived exertion","title"),
    Both = box(Page,horizontal,20,"",[{homogeneous,true}]),
    [begin
        C = box(Both,vertical,0,"card",[{valign,start}]),
        label(C,Title,"guide_title"),
        [begin
            R = row(C,14,"tr"),
            cell(R,Level,32,"score"),
            wrapped(R,T,"body",37)
        end || {Level,T} <- maps:get(Key,Program)]
    end || {Key,Title} <- [{strength,"Strength training"},{aerobic,"Aerobic talk test"}]].

date(#{started := T}) ->
    {{Y,M,D},{H,Min,_}} = calendar:system_time_to_local_time(T,second),
    [n(D)," ",element(M,{"Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"}),
     " ",n(Y),"   ",pad(H),":",pad(Min)].
attribution(P,#{revision := Rev,mode := Mode,coach := Name}) ->
    By = case Mode of solo -> "Solo plan"; coach -> ["Planned with ",Name] end,
    wrapped(P,[By,"    ·    Revision ",n(Rev)],"muted",46);
attribution(_,_) -> ok.

extra(_,_,<<>>,_) -> ok;
extra(P,Prefix,Text,Class) -> wrapped(P,[Prefix,Text],Class,30).

day_label(A) -> [week(A),"    /    ",day_title(A)].
day_title(D) -> ["Day ",n(maps:get(day,D)),optional("   ·   ",maps:get(title,D,<<>>))].
week(#{week := W,variant := V}) -> ["Week ",n(W),V].
mode(coach) -> "With trainer";
mode(solo) -> "Solo".
n(I) -> integer_to_list(I).
pad(N) when N < 10 -> [$0|n(N)];
pad(N) -> n(N).
display(<<>>) -> "—";
display(T) -> T.

pill(true) -> "choice chosen";
pill(false) -> "choice".
tab(true) -> "tab picked";
tab(false) -> "tab".
preset(true) -> "preset chosen";
preset(false) -> "preset".
row(P,Gap,C) -> box(P,horizontal,Gap,C,[]).
col(P,Gap,C) -> box(P,vertical,Gap,C,[{hexpand,true}]).
box(P,O,Gap,C,Opts) -> w(frame,undefined,P,[{orient,O},{spacing,Gap},{class,C}|Opts]).
flow(P,Gap,N) -> w(flow,undefined,P,[{spacing,Gap},{min_children,1},{max_children,N},
                                     {homogeneous,true},{hexpand,true},{valign,start}]).
space(P) -> w(frame,undefined,P,[{hexpand,true}]).
label(P,T,C) -> w(label,undefined,P,[{label,T},{class,C},{align,fill},{valign,center}]).
flex(P,T,C) -> w(label,undefined,P,[{label,T},{class,C},{align,fill},{hexpand,true}]).
wrapped(P,T,C,Chars) ->
    w(label,undefined,P,[{label,T},{class,C},{align,fill},{wrap,true},{max_width_chars,Chars}]).
btn(P,T,A,C) -> w(button,undefined,P,[{label,T},{class,C},{data,A},{valign,center}]).
entry(P,Name,T,Hint,Width) ->
    w(entry,Name,P,[{text,T},{placeholder,Hint},{accessible_label,Hint},{width_chars,Width},
        {hexpand,true},{change_events,true},{data,field}]).

%% Wrap event data in the generation that created the widget. Avoid creating
%% dynamic atoms for workbook rows, exercise names and history entries.
w(Type,Name,{Parent,Rev},Options) ->
    Opts = [case O of {data,D} -> {data,{Rev,D}}; _ -> O end || O <- Options],
    Ref = case Name of
        undefined -> gtkgs:create(Type,Parent,Opts);
        _ -> gtkgs:create(Type,Name,Parent,Opts)
    end,
    {gtkgs_ref,_,_} = Ref,
    {Ref,Rev}.
