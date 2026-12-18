%% The imported program determines the store key. Only its cycles are
%% editable. A draft and a published revision can coexist in that store.
-module(erm_gym_editor).
-export([restore/2, open/1, step/2]).

restore(Source,M) ->
    try
        Program = case maps:find(custom_cycles,M) of
            error -> erm_gym_planner:identify(Source);
            {ok,Cycles} ->
                P = Source#{cycles := Cycles},
                true = erm_gym_planner:valid(P),
                P = erm_gym_planner:identify(P),
                P
        end,
        true = erm_gym_session:valid_info(maps:get(plan_info,M,#{})),
        true = erm_gym_session:valid(M,Program),
        case maps:find(plan_draft,M) of
            error -> ok;
            {ok,#{cycles := Cs,selection := Key,mode := Mode,coach := Name}} ->
                D = Source#{cycles := Cs},
                true = erm_gym_planner:draft_valid(D),
                D = erm_gym_planner:identify(D),
                _ = erm_gym_session:workout(D,Key),
                true = (Mode =:= coach orelse Mode =:= solo),
                true = is_binary(Name) andalso byte_size(Name) =< 128,
                Name = unicode:characters_to_binary(Name),
                nomatch = binary:match(Name,<<0>>)
        end,
        {ok,Program}
    catch error:_ -> {error,invalid_gym_state} end.

open(#{program := P,model := #{active := undefined} = M,coach := Name} = S) ->
    Mode = maps:get(mode,M),
    Coach = case Mode of solo -> <<>>; coach -> Name end,
    E = maps:get(plan_draft,M,#{cycles => maps:get(cycles,P),selection => maps:get(selection,M),
                                mode => Mode,coach => Coach}),
    show(overview,E,S#{view := planner}).

show(Screen,E,S) -> S#{editor => E#{screen => Screen}}.

%% Read the displayed form only at submission. A failed write or validation
%% leaves the original GTK entries in place, including the user's corrections.
step(Action,#{editor := E,model := #{active := undefined}} = S) ->
    try
        Next = case {E,Action} of
            {_,{plan_mode,solo}} -> E#{coach := <<>>};
            {#{screen := overview,mode := coach},_} ->
                Name = string:trim(erm_gym_ui:text(gym_plan_coach)),
                case byte_size(Name) > 128 of
                    true -> throw(long_name);
                    false -> E#{coach := Name}
                end;
            _ -> E
        end,
        handle(Action,Next,S)
    catch
        error:{entry_unavailable,_} -> {error,entry_unavailable};
        throw:Reason -> {error,Reason}
    end.

handle({plan_mode,Mode},E,S) when Mode =:= solo; Mode =:= coach ->
    persist(E#{mode := Mode},S);
handle({plan_cycle,C},E,S) -> show(browse,E#{selection := {C,1}},S);
handle({plan_day,I},#{selection := {C,_}} = E,S) ->
    show(overview,E#{selection := {C,I}},S);
handle(browse_plan,E,S) -> show(browse,E,S);
handle(movement_library,E,S) -> library(<<>>,E,S);
handle(find_movement,E,S) -> library(string:trim(erm_gym_ui:text(gym_plan_search)),E,S);
handle({library_page,N},#{screen := {library,Q,_,Rows}} = E,S) ->
    show({library,Q,N,Rows},E,S);
handle({reuse,I},#{screen := {library,_,_,Rows}} = E,S) when I > 0, I =< length(Rows) ->
    show({form,{reuse,lists:nth(I,Rows)}},E,S);
handle({form,Op},E,S) -> show({form,Op},E,S);
handle({confirm,Op},E,S) -> show({confirm,Op},E,S);
handle(cancel_form,E,S) -> show(overview,E,S);
handle(save_form,#{screen := {form,Op}} = E,S) -> edit(form(Op),E,S);
handle(confirm_edit,#{screen := {confirm,discard_plan}},#{model := M} = S) ->
    leave(S#{model := maps:remove(plan_draft,M)});
handle(confirm_edit,#{screen := {confirm,Op}} = E,S) -> edit(Op,E,S);
handle({copy_movement,_} = Op,E,S) -> edit(Op,E,S);
handle({move,_,_} = Op,E,S) -> edit(Op,E,S);
handle(save_draft,E,S) -> leave(persist(E,S));
handle(review_plan,#{mode := coach,coach := <<>>},_) -> {error,plan_trainer_required};
handle(review_plan,#{cycles := Cycles} = E,#{program := P} = S) ->
    case [{C,W} || {C,#{workouts := Days}} <- lists:enumerate(Cycles),
                   {W,#{exercises := []}} <- lists:enumerate(Days)] of
        [Key|_] -> {notice,empty_day,show(overview,E#{selection := Key},S)};
        [] ->
            case erm_gym_planner:valid(P#{cycles := Cycles}) of
                true -> show({review,1},E,persist(E,S));
                false -> {error,invalid_plan}
            end
    end;
handle({review_change,I},#{screen := {review,_}} = E,S) -> show({review,I},E,S);
handle(publish_plan,#{screen := {review,_},cycles := Cs,selection := Key,mode := Mode,coach := Name},
       #{program := P,model := M} = S) ->
    Rev = maps:get(revision,maps:get(plan_info,M,#{}),0),
    Info = #{mode => Mode,coach => case Mode of solo -> <<>>; coach -> Name end,revision => Rev+1},
    case erm_gym_session:valid_info(Info) of
        true ->
            Next = maps:remove(plan_draft,M),
            leave(S#{program := P#{cycles := Cs},
                     model := Next#{custom_cycles => Cs,selection := Key,plan_info => Info}});
        false -> {error,plan_trainer_required}
    end;
handle(_,_,_) -> {error,invalid_action}.

leave(S) -> maps:remove(editor,S#{view := plan}).

persist(E,#{model := M,program := P} = S) ->
    Draft = maps:with([cycles,selection,mode,coach],E),
    case erm_gym_planner:draft_valid(P#{cycles := maps:get(cycles,E)}) of
        true -> show(overview,E,S#{model := M#{plan_draft => Draft}});
        false -> throw(invalid_plan)
    end.

%% Prefer the current day, then its cycle, then the remaining plan. Do not
%% transfer a source cell, logged result or row identity into a new movement.
library(Query,#{cycles := Cs,selection := {C,W} = Key} = E,S) ->
    {Cycle,Day} = erm_gym_session:workout(E,Key),
    Days = [Day | [D || {I,D} <- lists:enumerate(maps:get(workouts,Cycle)),I =/= W]] ++
        [D || {N,#{workouts := Ds}} <- lists:enumerate(Cs),N =/= C,D <- Ds],
    Needle = string:casefold(Query),
    Names = lists:foldl(fun(#{name := Name} = R,Acc) ->
        K = string:casefold(Name),
        case not maps:is_key(K,Acc) andalso (Needle =:= <<>> orelse binary:match(K,Needle) =/= nomatch) of
            true -> Acc#{K => maps:with([name,sets,reps,load,rpe,cue],R)};
            false -> Acc
        end
    end,#{},[R || #{exercises := Rows} <- Days,R <- Rows]),
    show({library,Query,1,[R || {_,R} <- lists:sort(maps:to_list(Names))]},E,S).

edit(Op,#{selection := Key,cycles := Cs} = E,#{program := P} = S) ->
    case erm_gym_planner:apply_edit(P#{cycles := Cs},Key,Op) of
        {ok,#{cycles := Next},Selected} -> persist(E#{cycles := Next,selection := Selected},S);
        Error -> Error
    end.

form(Op) when Op =:= add_cycle; Op =:= rename_cycle -> {Op,erm_gym_ui:text(gym_plan_cycle)};
form(copy_week) -> {copy_week,number(gym_plan_week)};
form(Op) when Op =:= add_day; Op =:= copy_day; Op =:= edit_day ->
    {Op,#{week => number(gym_plan_week),day => number(gym_plan_day),
          title => erm_gym_ui:text(gym_plan_title),variant => erm_gym_ui:text(gym_plan_variant),
          note => erm_gym_ui:text(gym_plan_note)}};
form({reuse,_}) -> form(add_movement);
form(add_movement) -> {add_movement,movement()};
form({edit_movement,I}) -> {edit_movement,I,movement()}.

movement() ->
    #{name => erm_gym_ui:text(gym_plan_name),sets => erm_gym_ui:text(gym_plan_sets),
      reps => erm_gym_ui:text(gym_plan_reps),load => erm_gym_ui:text(gym_plan_load),
      rpe => erm_gym_ui:text(gym_plan_rpe),cue => erm_gym_ui:text(gym_plan_cue)}.

number(Field) ->
    T = string:trim(erm_gym_ui:text(Field)),
    case re:run(T,<<"^[0-9]{1,3}$">>,[{capture,none}]) of
        match -> binary_to_integer(T);
        nomatch -> 0
    end.
