%% Each session snapshots its plan. Even identical movement names in a day
%% have their own identity, draft and actual sets across later plan edits.
-module(erm_gym_session).
-export([workout/2, start/5, current/1, target/1, step/2, tick/2,
         counts/1, finish/3, valid/2, valid_info/1, empty/0, editable/1, trainer_cue/2, timed/1]).

workout(#{cycles := Cycles}, {C, W}) ->
    Cycle = lists:nth(C, Cycles),
    {Cycle, lists:nth(W, maps:get(workouts, Cycle))}.

empty() -> #{reps => <<>>, load => <<>>, rpe => <<>>, note => <<>>}.

start(Program, #{active := undefined, mode := Mode, selection := Key} = M, Coach, Rest, Now) ->
    Name = case Mode of solo -> <<>>; coach -> string:trim(Coach) end,
    case {Mode, Name} of
        {coach, <<>>} -> {error, trainer_required};
        _ when byte_size(Name) > 100 -> {error, long_name};
        _ ->
            {#{label := Label}, W} = workout(Program, Key),
            Rows = [E#{status => pending, logs => [], draft => empty()} ||
                    E <- maps:get(exercises, W)],
            A = #{id => binary:encode_hex(crypto:strong_rand_bytes(12), lowercase),
                  selection => Key, cycle => Label, week => maps:get(week, W), day => maps:get(day, W),
                  title => maps:get(title,W,<<>>), day_note => maps:get(note,W,<<>>),
                  plan_info => maps:get(plan_info,M,#{}),
                  variant => maps:get(variant, W, <<>>), index => 1, mode => Mode,
                  coach => Name, note => <<>>, started => Now, finished => undefined,
                  elapsed => 0, rest => Rest, remaining => 0, paused => false,
                  exercises => Rows},
            {ok, M#{active := A}}
    end;
start(_, _, _, _, _) -> {error, already_started}.

current(#{exercises := Rows, index := I}) -> lists:nth(I, Rows).
editable(#{status := Status}) -> Status =:= pending.

%% Use the original position only for rows logged before the planner existed.
%% A move keeps the row ID, while a copy or replacement starts without cues.
trainer_cue(#{selection := Key,index := I,exercises := Rows}, History)
        when I > 0, I =< length(Rows) ->
    find_cue(row_id(lists:nth(I,Rows),Key,I),History);
trainer_cue(_,_) -> none.

row_id(#{uid := Id},_,_) -> Id;
row_id(_,Key,I) -> erm_gym_planner:original_uid(Key,I).

find_cue(Id,[#{selection := Key,mode := coach,exercises := Rows} = H|Tail]) ->
    case [Note || {I,E} <- lists:enumerate(Rows), row_id(E,Key,I) =:= Id,
                  #{note := Note} <- lists:reverse(maps:get(logs,E)), Note =/= <<>>] of
        [Note|_] -> {H,Note};
        [] -> find_cue(Id,Tail)
    end;
find_cue(Id,[_|Tail]) -> find_cue(Id,Tail);
find_cue(_,[]) -> none.

%% No set count in the sheet means an open-ended movement. The athlete or
%% trainer explicitly closes it. A result from the workbook is never a log.
target(#{sets := Sets}) ->
    try binary_to_integer(Sets) of
        N when N > 0 -> N;
        _ -> open
    catch error:badarg -> open end.

put_row(#{index := I, exercises := Rows} = A, E) ->
    {Before, [_|After]} = lists:split(I-1, Rows),
    A#{exercises := Before ++ [E|After]}.

counts(#{exercises := Rows}) ->
    #{sets => lists:sum([length(maps:get(logs,E)) || E <- Rows]),
      done => length([ok || #{status := done} <- Rows]),
      pending => length([ok || #{status := pending} <- Rows]),
      total => length(Rows)}.

tick(#{paused := false, elapsed := T, remaining := R} = A, Delta) when Delta >= 0 ->
    A#{elapsed := T+Delta, remaining := max(0,R-Delta)};
tick(A, _) -> A.

step(pause, #{paused := P} = A) -> {ok, A#{paused := not P}};
step({summary, Text}, A) when is_binary(Text), byte_size(Text) =< 2048 ->
    {ok, A#{note := Text}};
step({summary, _}, _) -> {error, too_long};
step({select, I}, #{exercises := Rows} = A) when is_integer(I), I >= 1, I =< length(Rows) ->
    {ok, A#{index := I}};
step({draft, Draft}, A) when is_map(Draft) ->
    E = current(A),
    case editable(E) andalso fields(Draft) of
        true -> {ok, put_row(A, E#{draft := Draft})};
        false -> {error, bad_draft}
    end;
step(_, #{paused := true}) -> {error, paused};
step(skip_rest, A) -> {ok, A#{remaining := 0}};
step(extend, #{remaining := R} = A) -> {ok, A#{remaining := min(3600,R+30)}};
step(restart_rest, #{rest := Seconds} = A) -> {ok, A#{remaining := Seconds}};
step(Action, A) -> movement(Action, current(A), A).

movement(undo, #{logs := [_|_], draft := D} = E, A) ->
    case D =:= empty() of
        true -> restore_last(E,A);
        false -> {error, draft_exists}
    end;
movement(reopen, #{status := Status} = E, A) when Status =:= skipped; Status =:= partial ->
    {ok, put_row(A, E#{status := pending})};
movement(_, #{status := S}, _) when S =/= pending -> {error, resolved};
movement(use_plan, #{draft := Draft} = E, A) ->
    %% Never guess a single value from a rep range, a comma sequence or
    %% an ambiguous spreadsheet number. Leave manually entered fields alone.
    Fill = fun(K, Pattern, Acc) ->
        V = maps:get(K, E),
        case (K =/= reps orelse target(E) =/= open) andalso
             maps:get(K, Acc) =:= <<>> andalso maps:get(warning, E) =:= <<>>
             andalso re:run(V, Pattern, [{capture, none},caseless]) =:= match of
            true -> Acc#{K := V};
            false -> Acc
        end
    end,
    D = Fill(load, <<"^(BW|[0-9]{1,3}(\\.[0-9]+)?)$">>,
             Fill(reps, <<"^[0-9]{1,4}(ea|s)?$">>, Draft)),
    case D =:= Draft of
        true -> {error, no_exact_value};
        false -> {ok, put_row(A, E#{draft := D})}
    end;
movement(log, #{logs := Logs, draft := D} = E, A) ->
    Set = maps:map(fun(_, V) -> string:trim(V) end, D),
    case validate_log(Set,E) of
        ok ->
            Next = E#{draft := empty(), logs := Logs ++ [Set]},
            case target(E) =:= length(Logs)+1 of
                true -> advance(put_row(A, Next#{status := done}), true);
                false -> {ok, put_row(A#{remaining := maps:get(rest, A)}, Next)}
            end;
        Error -> Error
    end;
movement(skip, #{logs := [_|_],draft := Draft} = E, A) ->
    case target(E) =:= open andalso Draft =/= empty() of
        true -> {error, open_draft};
        false -> close_row(E,A)
    end;
movement(skip, E, A) -> close_row(E,A);
movement(_, _, _) -> {error, unavailable}.

close_row(#{logs := Logs} = E, A) ->
    Status = case {Logs, target(E)} of
        {[], _} -> skipped;
        {_, open} -> done;
        _ -> partial
    end,
    advance(put_row(A, E#{status := Status}), false).

restore_last(#{logs := [_|_] = Logs} = E, A) ->
    {Prev, [Last]} = lists:split(length(Logs)-1, Logs),
    {ok, put_row(A#{remaining := 0}, E#{logs := Prev, draft := Last, status := pending})}.

advance(#{index := I, exercises := Rows, rest := Rest} = A, Logged) ->
    Pending = [N || {N,#{status := pending}} <- lists:enumerate(Rows)],
    case [N || N <- Pending, N > I] ++ Pending of
        [] -> {ok, A#{remaining := 0}};
        [N|_] -> {ok, A#{index := N, remaining := case Logged of
            true -> Rest; false -> maps:get(remaining, A) end}}
    end.

validate_log(#{reps := Reps, load := Load, rpe := Rpe, note := Note}, E) ->
    Pattern = case timed(E) of
        true -> <<"^[0-9]{1,4} ?s$">>;
        false -> <<"^[0-9]{1,4}( ?ea)?$">>
    end,
    Numeric = re:run(Reps, Pattern, [caseless,{capture,none}]),
    case {Numeric, valid_rpe(Rpe)} of
        {nomatch, _} -> case timed(E) of true -> {error, invalid_time}; false -> {error, invalid_reps} end;
        {_, false} -> {error, invalid_rpe};
        _ when byte_size(Load) > 64; byte_size(Note) > 1024 -> {error, too_long};
        _ -> ok
    end.

timed(#{reps := Goal}) ->
    re:run(Goal, <<"^[0-9]+ ?s$">>, [caseless,{capture,none}]) =:= match.

valid_rpe(<<>>) -> true;
valid_rpe(V) ->
    re:run(V, <<"^([1-9](\\.[0-9])?|10(\\.0)?)$">>, [{capture,none}]) =:= match.

%% Finishing a session with outstanding rows is allowed, but the saved
%% summary distinguishes an early finish from completing every movement.
finish(#{active := #{mode := coach}}, solo, _) -> {error, trainer_required};
finish(#{active := #{mode := Mode, exercises := Rows} = A, history := H} = M, Mode, Now) ->
    case counts(A) of
        #{sets := 0} -> {error, no_sets};
        _ ->
            Snapshot = A#{finished := Now, paused := true, remaining := 0,
                          exercises := [freeze(E) || E <- Rows]},
            {ok, M#{active := undefined, history := [Snapshot|H]}}
    end;
finish(_, _, _) -> {error, unavailable}.

freeze(#{status := pending, logs := Logs} = E) ->
    E#{status := case Logs of [] -> skipped; _ -> partial end, draft := empty()};
freeze(E) -> E#{draft := empty()}.

%% Check data loaded from disk before handing any of it to GTK.
valid(M, Program) ->
    try
        #{selection := {C,W}, mode := Mode, history := H, active := Active} = M,
        {_, _} = workout(Program, {C,W}),
        (Mode =:= solo orelse Mode =:= coach) andalso
            (Active =:= undefined orelse
             (valid_session(Active) andalso maps:get(finished,Active) =:= undefined
              andalso maps:get(mode,Active) =:= Mode)) andalso
            lists:all(fun(A) -> valid_session(A) andalso
                is_integer(maps:get(finished,A)) end, H)
    catch _:_ -> false end.

%% A plan authored with a trainer can still be run solo, and vice versa.
valid_info(Info) when is_map(Info), map_size(Info) =:= 0 -> true;
valid_info(#{revision := Rev, mode := Mode, coach := Name} = Info)
        when is_integer(Rev), Rev > 0, is_binary(Name), byte_size(Name) =< 128 ->
    strings([coach],Info) andalso binary:match(Name,<<0>>) =:= nomatch andalso
        ((Mode =:= solo andalso Name =:= <<>>) orelse
         (Mode =:= coach andalso Name =/= <<>> andalso Name =:= string:trim(Name)));
valid_info(_) -> false.

%% The old day may have moved or been deleted. Only the current selection
%% needs to resolve against the current program.
valid_session(#{selection := {C,Day}, exercises := Rows, index := I, mode := Mode, rest := R, elapsed := T,
                remaining := Left, started := Start, week := W, day := D, paused := P} = A) ->
    lists:all(fun(N) -> is_integer(N) andalso N > 0 end,[C,Day,I]) andalso I =< length(Rows) andalso
    (Mode =:= solo orelse Mode =:= coach) andalso is_boolean(P) andalso
    strings([id,cycle,variant,coach,note], A) andalso
    optional_strings([title,day_note],A) andalso
    valid_info(maps:get(plan_info,A,#{})) andalso
    (Mode =:= solo orelse string:trim(maps:get(coach,A)) =/= <<>>) andalso
    lists:all(fun(N) -> is_integer(N) andalso N >= 0 end, [R,T,Left,Start,W,D]) andalso
    lists:all(fun(#{status := S, draft := Draft, logs := L} = E) ->
        consistent(S, length(L), target(E)) andalso
        strings([name,sets,reps,load,rpe,result,warning], E) andalso
        optional_strings([cue,uid],E) andalso
        maps:get(uid,E,undefined) =/= <<>> andalso
        fields(Draft) andalso lists:all(fun(Log) -> fields(Log) andalso validate_log(Log,E) =:= ok end,L)
    end, Rows).

consistent(skipped, N, _) -> N =:= 0;
consistent(done, N, Target) -> N > 0 andalso (Target =:= open orelse N =:= Target);
consistent(partial, N, Target) -> N > 0 andalso (Target =:= open orelse N < Target);
consistent(pending, N, Target) -> Target =:= open orelse N < Target;
consistent(_, _, _) -> false.

fields(M) -> map_size(M) =:= 4 andalso strings([reps,load,rpe,note], M).
optional_strings(Keys, M) -> strings([K || K <- Keys, is_map_key(K,M)],M).
strings(Keys, M) ->
    lists:all(fun(K) ->
        V = maps:get(K,M),
        is_binary(V) andalso byte_size(V) =< 4096 andalso
            is_binary(unicode:characters_to_binary(V))
    end, Keys).
