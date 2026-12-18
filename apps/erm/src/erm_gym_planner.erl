%% Plan editing is independent of the log and of the mode used to train.
%% Working drafts can have empty days. Publish only after valid/1 succeeds.
-module(erm_gym_planner).
-export([identify/1, original_uid/2, apply_edit/3, valid/1, draft_valid/1]).

-define(MAX_CYCLES, 256).
-define(MAX_DAYS, 512).
-define(MAX_ROWS, 128).

%% Existing workouts used their position as identity. Assign IDs once, before
%% changing any positions. New and copied rows never claim an old row's cues.
original_uid({C,W}, I) ->
    iolist_to_binary(["base-",integer_to_binary(C),"-",integer_to_binary(W),"-",integer_to_binary(I)]).

identify(#{cycles := Cycles} = P) ->
    P#{cycles := [identify_cycle(C,I) || {I,C} <- lists:enumerate(Cycles)]}.

identify_cycle(#{workouts := Days} = C, I) ->
    C#{workouts := [identify_day(D,{I,W}) || {W,D} <- lists:enumerate(Days)]}.

identify_day(#{exercises := Rows} = D, Key) ->
    D#{exercises := [case is_map_key(uid,R) of
        true -> R;
        false -> R#{uid => original_uid(Key,N)}
    end || {N,R} <- lists:enumerate(Rows)]}.

fresh(Row) ->
    Row#{uid => binary:encode_hex(crypto:strong_rand_bytes(16),lowercase),
         source => <<>>, result => <<>>, warning => <<>>}.

copy_rows(#{exercises := Rows} = Day) ->
    Day#{exercises := [fresh(R) || R <- Rows]}.

%% Avoid rebuilding an entire workbook for each keystroke or row reorder.
ensure_ids(#{cycles := Cycles} = P) ->
    HasMissing = lists:any(fun(#{workouts := Days}) ->
        lists:any(fun(#{exercises := Rows}) ->
            lists:any(fun(R) -> not is_map_key(uid,R) end,Rows)
        end,Days)
    end,Cycles),
    case HasMissing of true -> identify(P); false -> P end.

apply_edit(Program, {C,W} = Key, Action) ->
    try
        #{cycles := Cycles} = P = ensure_ids(Program),
        #{workouts := Days} = Cycle = at(C,Cycles),
        Day = at(W,Days),
        {Next,Selection} = edit(Action,Key,Cycles,Cycle,Days,Day),
        {ok,P#{cycles := Next},Selection}
    catch
        throw:{planner,Why} -> {error,Why};
        error:_ -> {error,invalid_action}
    end;
apply_edit(_,_,_) -> {error,invalid_selection}.

edit({add_cycle,Label},_,Cycles,_,_,_) ->
    limit(length(Cycles)+1,?MAX_CYCLES),
    First = day(#{week => 1, day => 1},#{exercises => []}),
    New = #{label => cycle_label(Label,Cycles),workouts => [First]},
    {Cycles ++ [New],{length(Cycles)+1,1}};
edit({rename_cycle,Label},{C,_}=Key,Cycles,Cycle,_,_) ->
    Name = cycle_label(Label,remove(C,Cycles)),
    {replace(C,Cycle#{label := Name},Cycles),Key};
edit(delete_cycle,{C,_},Cycles,_,_,_) ->
    require(length(Cycles)>1,last_cycle),
    Rest = remove(C,Cycles),
    {Rest,{min(C,length(Rest)),1}};
edit(Action,{C,W},Cycles,Cycle,Days,Day) ->
    {NewDays,Selected} = edit_day(Action,W,Days,Day),
    limit(length(NewDays),?MAX_DAYS),
    {replace(C,Cycle#{workouts := NewDays},Cycles),{C,Selected}}.

cycle_label(Value,Others) ->
    Name = required(Value,missing_cycle),
    Folded = string:casefold(Name),
    require(not lists:any(fun(#{label := L}) -> string:casefold(L) =:= Folded end,Others),
            duplicate_cycle),
    Name.

edit_day({add_day,Map},_,Days,_) ->
    insert_day(day(Map,#{exercises => []}),Days);
edit_day({edit_day,Map},W,Days,Day) ->
    insert_day(day(Map,Day),remove(W,Days));
edit_day({copy_day,Map},_,Days,Day) ->
    insert_day(copy_rows(day(Map,Day)),Days);
edit_day(delete_day,W,Days,_) ->
    require(length(Days)>1,last_day),
    Rest = remove(W,Days),
    {Rest,min(W,length(Rest))};
edit_day({copy_week,To},_,Days,#{week := From,variant := V,day := D}) ->
    number(To,999,invalid_week),
    require(not lists:any(fun(X) -> maps:get(week,X) =:= To end,Days),duplicate_day),
    Copies = [copy_rows(X#{week := To,variant := <<>>}) ||
        #{week := N,variant := A} = X <- Days, N =:= From, A =:= V],
    sorted(Days ++ Copies,{To,<<>>,D});
edit_day(Action,W,Days,#{exercises := Rows} = Day) ->
    Updated = edit_row(Action,Rows),
    limit(length(Updated),?MAX_ROWS),
    {replace(W,Day#{exercises := Updated},Days),W}.

day(Map,Base) when is_map(Map) ->
    M = maps:merge(Base,Map),
    Base#{week => number(maps:get(week,M,0),999,invalid_week),
          day => number(maps:get(day,M,0),99,invalid_day),
          variant => field(variant,M),title => field(title,M),note => field(note,M)}.

key(#{week := W,variant := V,day := D}) -> {W,V,D}.

insert_day(Day,Others) ->
    Key = key(Day),
    require(not lists:any(fun(Other) -> key(Other) =:= Key end,Others),duplicate_day),
    sorted([Day|Others],Key).

sorted(Days,Key) ->
    Pairs = lists:keysort(1,[{key(D),D} || D <- Days]),
    [I] = [N || {N,{K,_}} <- lists:enumerate(Pairs), K =:= Key],
    {[D || {_,D} <- Pairs],I}.

edit_row({add_movement,Map},Rows) -> Rows ++ [movement(Map,#{})];
edit_row({edit_movement,I,Map},Rows) ->
    replace(I,movement(Map,at(I,Rows)),Rows);
edit_row({copy_movement,I},Rows) ->
    Copy = fresh(at(I,Rows)),
    {Left,Right} = lists:split(I,Rows),
    Left ++ [Copy|Right];
edit_row({delete_movement,I},Rows) ->
    at(I,Rows),
    remove(I,Rows);
edit_row({move,I,Direction},Rows) when Direction =:= up; Direction =:= down ->
    Row = at(I,Rows),
    J = case Direction of up -> I-1; down -> I+1 end,
    require(J >= 1 andalso J =< length(Rows),move_limit),
    replace(I,at(J,Rows),replace(J,Row,Rows));
edit_row(_,_) -> fail(invalid_action).

movement(Map,Base) when is_map(Map) ->
    M = maps:merge(Base,Map),
    Name = required(maps:get(name,M,<<>>),missing_movement),
    Sets = target(sets,M,Base,fun check_sets/1),
    Effort = target(rpe,M,Base,fun check_rpe/1),
    Values = #{name => Name,sets => Sets,reps => field(reps,M),load => field(load,M),
               rpe => Effort,cue => field(cue,M)},
    case Base of
        #{name := Name} ->
            Updated = maps:merge(Base,Values),
            Updated#{warning := warning(Updated)};
        _ -> fresh(Values)
    end.

%% Historic imports permit free-text prescriptions. Only enforce the form's
%% numeric constraints on new or changed targets, including on copied rows.
target(Key,Map,Base,Check) ->
    Value = field(Key,Map),
    case maps:find(Key,Base) of
        {ok,Previous} when Previous =:= map_get(Key,Map) -> Previous;
        _ -> Check(Value),Value
    end.

%% A warning belongs to the original missing value. Changing an unrelated
%% field must not silently clear the workbook's request for a manual check.
warning(#{warning := <<"Check ",Body/binary>>} = Row) ->
    Checks = re:split(Body,<<" and (?=(?:load|reps) in )">>,[{return,binary}]),
    case [C || C <- Checks, unresolved(C,Row)] of
        [] -> <<>>;
        Remaining -> iolist_to_binary(["Check ",lists:join(" and ",Remaining)])
    end;
warning(#{warning := W}) -> W.

unresolved(<<"load in ",_/binary>>,#{load := Load}) -> Load =:= <<>>;
unresolved(<<"reps in ",_/binary>>,#{reps := Reps}) -> Reps =:= <<>>;
unresolved(_,_) -> true.

check_sets(<<>>) -> ok;
check_sets(V) ->
    require(re:run(V,<<"^[1-9][0-9]?$">>,[{capture,none}]) =:= match,invalid_sets).

%% Preserve workbook ranges, per-set lists and their optional trailing comma.
check_rpe(<<>>) -> ok;
check_rpe(V) ->
    Parts = binary:split(V,<<",">>,[global]),
    Items = case lists:last(Parts) of
        <<>> -> lists:droplast(Parts);
        _ -> Parts
    end,
    lists:foreach(fun(Item) ->
        case binary:split(Item,<<"-">>,[global]) of
            [X] -> effort(X);
            [Lo,Hi] -> require(effort(Lo) =< effort(Hi),invalid_rpe);
            _ -> fail(invalid_rpe)
        end
    end,Items).

effort(V) ->
    T = string:trim(V),
    require(re:run(T,<<"^([1-9](\\.[0-9])?|10(\\.0)?)$">>,[{capture,none}]) =:= match,
            invalid_rpe),
    case binary:match(T,<<".">>) of
        nomatch -> binary_to_integer(T);
        _ -> binary_to_float(T)
    end.

%% Validate the whole saved structure independently of form events. A missing
%% ID is valid for the original imported program. Duplicated IDs are never valid.
valid(P) -> validate(P,published).
draft_valid(P) -> validate(P,draft).

validate(#{id := Id,label := Label,cycles := Cycles,strength := Strength,aerobic := Aerobic}=P,Mode) ->
    try
        required(Id,invalid_text),
        required(Label,missing_cycle),
        check_guide(Strength),
        check_guide(Aerobic),
        [_|_] = Cycles,
        limit(length(Cycles),?MAX_CYCLES),
        #{cycles := Identified} = ensure_ids(P),
        Ids = lists:append([check_cycle(C,Mode) || C <- Identified]),
        length(Ids) =:= length(lists:usort(Ids))
    catch _:_ -> false end;
validate(_,_) -> false.

check_guide(Guide) ->
    limit(length(Guide),50),
    lists:foreach(fun({Level,Text}) ->
        required(Level,invalid_text),required(Text,invalid_text)
    end,Guide).

check_cycle(#{label := L,workouts := [_|_] = Days},Mode) ->
    required(L,missing_cycle),
    limit(length(Days),?MAX_DAYS),
    Keys = [key(D) || D <- Days],
    true = length(Keys) =:= length(lists:usort(Keys)),
    lists:append([check_day(D,Mode) || D <- Days]).

check_day(#{exercises := Rows} = D,Mode) ->
    day(D,#{}),
    true = Mode =:= draft orelse Rows =/= [],
    limit(length(Rows),?MAX_ROWS),
    [check_row(E) || E <- Rows].

check_row(#{uid := Uid,name := Name,sets := Sets,reps := Reps,load := Load,
            rpe := Rpe,result := Result,warning := Warning} = Row) ->
    required(Name,missing_movement),
    [text(T,256) || T <- [Sets,Reps,Load,Rpe,Result,Warning,maps:get(source,Row,<<>>)]],
    field(cue,Row),
    required(Uid,invalid_text).

field(Key,Map) ->
    Max = case Key of note -> 1024; cue -> 1024; _ -> 256 end,
    text(maps:get(Key,Map,<<>>),Max).

required(V,Error) ->
    T = text(V,256),
    require(T =/= <<>>,Error),
    T.

text(V,Max) when is_binary(V) ->
    require(byte_size(V) =< Max,too_long),
    require(is_binary(unicode:characters_to_binary(V)) andalso
            binary:match(V,<<0>>) =:= nomatch,invalid_text),
    string:trim(V);
text(_,_) -> fail(invalid_text).

number(N,Max,Error) ->
    require(is_integer(N) andalso N >= 1 andalso N =< Max,Error),
    N.

at(I,Items) ->
    require(is_integer(I) andalso I >= 1 andalso I =< length(Items),invalid_selection),
    lists:nth(I,Items).

replace(I,Value,Items) ->
    {Left,[_|Right]} = lists:split(I-1,Items),
    Left ++ [Value|Right].

remove(I,Items) ->
    {Left,[_|Right]} = lists:split(I-1,Items),
    Left ++ Right.

limit(N,Max) -> require(N =< Max,plan_limit).
require(true,_) -> ok;
require(false,Reason) -> fail(Reason).
fail(Reason) -> throw({planner,Reason}).
