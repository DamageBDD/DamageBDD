%% Review state belongs only to the open editor. The resolver and verifier
%% still receive the original pinned file and the exact draft bytes.
-module(erm_work_chunk_review).
-export([open/2, edited/3, remember/3, flag/3, clear/2, acknowledge/1,
         pending/1, dirty/1, next_flag/2, apply_choice/5, restore/2]).

open(File, Bytes) ->
    rebuild(File, Bytes, #{rows => [], serial => 0, holds => [], decisions => []}).

%% A hand edit can remove or duplicate a marker block. Do not guess which
%% occurrence inherited a note. Keep detached notes for explicit review.
edited(File, Bytes, R) -> rebuild(File, Bytes, R#{decisions := []}).

rebuild(File, Bytes, #{rows := Old, serial := Last, holds := Holds} = R) ->
    Inspection = erm_work_chunks:inspect(File,Bytes),
    Blocks = case Inspection of {ok,L} -> L; manual -> [] end,
    State = R#{manual => Inspection =:= manual},
    case same(Old,Blocks) of
        true -> State#{rows := refresh(Old,Blocks)};
        false ->
            N = length(Blocks),
            Rows = [B#{id => I, note => <<>>, flag => none}
                    || {B,I} <- lists:zip(Blocks,lists:seq(Last+1,Last+N))],
            Detached = [maps:with([id,note,flag],B) || B <- Old, annotated(B)],
            State#{rows := Rows, serial := Last+N, holds := Holds ++ Detached}
    end.

same(A,B) -> [X || #{block := X} <- A] =:= [X || #{block := X} <- B].

refresh(Old,Blocks) ->
    [maps:merge(B,maps:with([id,note,flag],O)) || {O,B} <- lists:zip(Old,Blocks)].

annotated(#{flag := F,note := T}) -> F =/= none orelse T =/= <<>>.

dirty(#{rows := Rows, holds := Holds}) ->
    Holds =/= [] orelse lists:any(fun annotated/1,Rows).

pending(#{rows := Rows, holds := Holds}) ->
    length(Holds) + length([ok || #{flag := F} <- Rows, F =/= none]).

remember(R,Pos,Text) ->
    erm_work_os:require(is_binary(Text) andalso byte_size(Text) =< 1024 andalso
                        unicode:characters_to_binary(Text) =:= Text andalso
                        binary:match(Text,[<<0>>,<<"\r">>,<<"\n">>]) =:= nomatch,
                        "Use a single line of up to 1024 UTF-8 bytes for this local note."),
    update(R,Pos,fun(B) -> B#{note := Text} end).

flag(R,Pos,Path) ->
    update(R,Pos,fun(B) -> B#{flag := erm_work_chunk_brief:review(Path,B)} end).

clear(R,Pos) -> update(R,Pos,fun(B) -> B#{flag := none} end).

acknowledge(#{holds := [_|Rest]}=R) -> R#{holds := Rest};
acknowledge(R) -> R.

update(#{rows := Rows}=R,Pos,Fun) when Pos > 0, Pos =< length(Rows) ->
    {Before,[B|After]} = lists:split(Pos-1,Rows),
    R#{rows := Before ++ [Fun(B)|After]};
update(R,_,_) -> R.

next_flag(#{rows := Rows},Pos) ->
    Flags = [I || {I,#{flag := F}} <- lists:enumerate(Rows), F =/= none],
    case [I || I <- Flags,I > Pos] ++ Flags of
        [] -> Pos;
        [Next|_] -> Next
    end.

%% Occurrence IDs survive identical blocks, shifted offsets and undo.
%% Automatic staging is never recorded as a human approval.
apply_choice(File,Bytes,Choice,Pos,#{rows := Rows, decisions := Done}=R)
  when Pos > 0, Pos =< length(Rows) ->
    Current = lists:nth(Pos,Rows),
    {Which,Chosen} = case Choice of
        file ->
            Skip = maps:from_list([{S,true} || #{start := S, flag := F} <- Rows,F =/= none]),
            {{file,Skip}, [B || B = #{auto := A, flag := none} <- Rows, A =/= none]};
        chunk -> {chunk,[Current || maps:get(flag,Current) =:= none]};
        approve -> {chunk,[Current]};
        main -> {main,[Current]};
        candidate -> {candidate,[Current]}
    end,
    case Chosen of
        [] -> unchanged;
        _ ->
            case erm_work_chunks:resolve(File,Bytes,Which,Pos) of
                {_,0} -> unchanged;
                {New,N} when N =:= length(Chosen) ->
                    Taken = maps:from_list([{I,true} || #{id := I} <- Chosen]),
                    Left = [B || B = #{id := I} <- Rows,not is_map_key(I,Taken)],
                    Remaining = case erm_work_chunks:inspect(File,New) of
                        {ok,Blocks} -> Blocks;
                        manual -> throw({work_error,<<"Check the remaining markers in the editor.">>})
                    end,
                    erm_work_os:require(same(Left,Remaining),"The draft changed. Check the remaining markers."),
                    History = [{I,Choice} || #{id := I} <- Chosen],
                    Next = length([ok || #{id := I} <- Left, I < maps:get(id,Current)])+1,
                    Cursor = case Next > length(Left) of true -> 1; false -> Next end,
                    {New,N,Cursor,R#{rows := refresh(Left,Remaining),decisions := History ++ Done}}
            end
    end;
apply_choice(_,_,_,_,_) -> unchanged.

%% Carry forward any notes or flags added to other chunks after the edit.
restore(#{rows := Old}=Previous,#{rows := Current,holds := Holds}) ->
    ById = maps:from_list([{I,maps:with([note,flag],B)} || B = #{id := I} <- Current]),
    Previous#{rows := [maps:merge(B,maps:get(I,ById,#{})) || B = #{id := I} <- Old],
              holds := Holds}.
