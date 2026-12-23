%% Pure, bounded line comparison for the local Workbench editor. LF belongs
%% to its line, so an edit never invents a newline or normalises CRLF.
-module(erm_work_line_diff).
-export([changes/2, render/2, preview/2, chunk_preview/4]).

-define(MAX_LINES, 65535).
-define(MAX_BYTES, (4 bsl 20)).
-define(MAX_DISTANCE, 512).
-define(MAX_COMPARE, (32 bsl 20)).
-define(MAX_DISPLAY, (256 bsl 10)).
-define(TRUNCATED, <<"... Diff truncated. Open the editor to inspect the full file.\n">>).

%% Zero-based, half-open ranges in Old. Only the exact comparison is
%% available to the resolver. A coarse display must never drive an edit.
-spec changes(binary(),binary()) ->
    {ok,[{non_neg_integer(),non_neg_integer(),binary()}]} | too_large.
changes(Same, Same) -> {ok,[]};
changes(Old, New) ->
    try compare(Old, New) of
        {exact, _, B, Spans} ->
            {ok, [{X,End,iolist_to_binary([element(I,B) || I <- lists:seq(Y+1,Stop)])}
                  || {X,End,Y,Stop} <- Spans]};
        {coarse, _, _, _} -> too_large
    catch throw:too_large -> too_large end.

-spec render(binary(),binary()) -> binary().
render(Old, New) -> element(2,preview(Old,New)).

%% Use the two pinned sources, never the evolving draft, for file numbers.
%% Both columns fall back together if either origin cannot be proven.
-spec chunk_preview(binary(),binary(),binary(),binary()) ->
    {file | chunk, complete | limited, binary()}.
chunk_preview(Main,Candidate,Left,Right) ->
    case {origin(Main,Left),origin(Candidate,Right)} of
        {X,Y} when is_integer(X), is_integer(Y) ->
            {Status,Text} = preview(Left,Right,X,Y),
            {file,Status,Text};
        _ ->
            {Status,Text} = preview(Left,Right),
            {chunk,Status,Text}
    end.

origin(File,File) when is_binary(File), File =/= <<>>, byte_size(File) =< ?MAX_BYTES -> 0;
origin(File,Block) when is_binary(File), byte_size(File) =< ?MAX_BYTES,
                        byte_size(Block) > 0, byte_size(Block) =< byte_size(File) ->
    case binary:last(Block) of
        $\n ->
            %% Include a line boundary in the search. Look for a second
            %% match one byte later so overlapping repetitions count too.
            Source = <<"\n",File/binary>>,
            Key = binary:compile_pattern(<<"\n",Block/binary>>),
            case binary:match(Source,Key) of
                nomatch -> unknown;
                {At,_} ->
                    case binary:match(Source,Key,[{scope,{At+1,byte_size(File)-At}}]) of
                        nomatch -> count_lf(binary:part(File,0,At),0);
                        _ -> unknown
                    end
            end;
        _ ->
            %% Only the final line may lack its terminator.
            At = byte_size(File)-byte_size(Block),
            case (At =:= 0 orelse binary:at(File,At-1) =:= $\n) andalso
                 binary:part(File,At,byte_size(Block)) =:= Block of
                true -> count_lf(binary:part(File,0,At),0);
                false -> unknown
            end
    end;
origin(_,_) -> unknown.

%% Count in constant space even for a newline-heavy source.
count_lf(<<$\n,Rest/binary>>,N) -> count_lf(Rest,N+1);
count_lf(<<_,Rest/binary>>,N) -> count_lf(Rest,N);
count_lf(<<>>,N) -> N.

%% A choice between alternatives must be based on a complete display.
%% Source text may itself contain the truncation notice.
-spec preview(binary(),binary()) -> {complete | limited, binary()}.
preview(Old, New) -> preview(Old, New, 0, 0).

preview(Same, Same, _, _) -> {complete,<<"No changes.">>};
preview(Old, New, X, Y) ->
    try
        {Kind,A,B,Spans} = compare(Old, New),
        Last = max(X+tuple_size(A),Y+tuple_size(B)),
        W = max(5,byte_size(integer_to_binary(Last))),
        Header = [column(<<"Old">>,W),$\s,column(<<"New">>,W),<<"   Change\n">>],
        Head = case Kind of
            exact -> Header;
            coarse -> [<<"Large change. Showing the entire changed region as one replacement.\n">>, Header]
        end,
        Initial = {?MAX_DISPLAY-byte_size(?TRUNCATED),[],{X,Y,W}},
        Output = hunks(Spans,A,B,0,0,emit(Head,Initial)),
        finish(complete,Output)
    catch
        throw:too_large -> {limited,<<"File too large for a numbered diff. Open the editor to compare the files.">>};
        throw:{truncated,Acc} -> finish(limited,{0,[?TRUNCATED|Acc],none})
    end.

compare(Old,New) when byte_size(Old) =< ?MAX_BYTES, byte_size(New) =< ?MAX_BYTES ->
    A = lines(Old, ?MAX_LINES, []),
    B = lines(New, ?MAX_LINES, []),
    {Start,Start,Budget} = snake({A,B,tuple_size(A),tuple_size(B)},0,0,?MAX_COMPARE),
    {N,M} = suffix(A,B,Start,tuple_size(A),tuple_size(B)),
    if
        N =:= Start orelse M =:= Start -> {exact,A,B,[{Start,N,Start,M}]};
        true ->
            try wave({A,B,N,M},1,-1,#{0=>{Start,Start,[]}},#{},Budget) of
                Edits -> {exact,A,B,Edits}
            catch throw:complex -> {coarse,A,B,[{Start,N,Start,M}]} end
    end;
compare(_,_) -> throw(too_large).

lines(<<>>,_,Acc) -> list_to_tuple(lists:reverse(Acc));
lines(_,0,_) -> throw(too_large);
lines(Text,Left,Acc) ->
    case binary:match(Text, <<"\n">>) of
        nomatch -> lines(<<>>,Left-1,[Text|Acc]);
        {N,1} ->
            <<Line:(N+1)/binary,Rest/binary>> = Text,
            lines(Rest,Left-1,[Line|Acc])
    end.

suffix(A,B,Start,N,M) when N > Start, M > Start, element(N,A) =:= element(M,B) ->
    suffix(A,B,Start,N-1,M-1);
suffix(_,_,_,N,M) -> {N,M}.

%% Myers frontier. Each diagonal retains only the farthest reached pair of
%% offsets and its reversed, coalesced edit path. Bound both the frontier
%% and the work spent comparing equal runs in repetitive input.
wave(_,D,_,_,_,_) when D > ?MAX_DISTANCE -> throw(complex);
wave(S,D,K,_,Next,Budget) when K > D -> wave(S,D+1,-D-1,Next,#{},Budget);
wave({_,_,N,M}=S,D,K,Prev,Next,Budget) ->
    case advance(maps:get(K-1,Prev,none),maps:get(K+1,Prev,none),N,M) of
        none -> wave(S,D,K+2,Prev,Next,Budget);
        {X,Y,Path} ->
            case snake(S,X,Y,Budget) of
                {N,M,_} -> lists:reverse(Path);
                {I,J,Left} -> wave(S,D,K+2,Prev,Next#{K=>{I,J,Path}},Left)
            end
    end.

advance({X,Y,P},{I,_,_},N,_) when X < N, X >= I -> edit(X,Y,X+1,Y,P);
advance(_,{X,Y,P},_,M) when Y < M -> edit(X,Y,X,Y+1,P);
advance({X,Y,P},_,N,_) when X < N -> edit(X,Y,X+1,Y,P);
advance(_,_,_,_) -> none.

edit(X,Y,I,J,[{A,X,B,Y}|T]) -> {I,J,[{A,I,B,J}|T]};
edit(X,Y,I,J,P) -> {I,J,[{X,I,Y,J}|P]}.

snake({A,B,N,M}=S,X,Y,Budget) when X < N, Y < M ->
    L = element(X+1,A),
    R = element(Y+1,B),
    Left = Budget-32-min(byte_size(L),byte_size(R)),
    if
        Left < 0 -> throw(complex);
        L =:= R -> snake(S,X+1,Y+1,Left);
        true -> {X,Y,Left}
    end;
snake(_,X,Y,Budget) -> {X,Y,Budget}.

%% Old and new line numbers are independent. The unchanged gap between
%% consecutive edits is shown only once even when context overlaps.
hunks([],A,_,X,Y,Acc) ->
    context(A,X,Y,tuple_size(A)-X,3,0,Acc);
hunks([{I,End,J,Stop}|More],A,B,X,Y,Acc) ->
    Before = case {X,Y} of {0,0} -> 0; _ -> 3 end,
    C = context(A,X,Y,I-X,Before,3,Acc),
    Removed = rows(A,I,End,I+1,0,$-,C),
    Added = rows(B,J,Stop,0,J+1,$+,Removed),
    hunks(More,A,B,End,Stop,Added).

context(A,X,Y,N,Before,After,{_,_,{_,_,W}}=Acc) when N > Before+After ->
    Head = rows(A,X,X+Before,X+1,Y+1,$\s,Acc),
    Gap = emit([indent(W),<<"... ">>,integer_to_binary(N-Before-After),
                <<" unchanged ...\n">>],Head),
    Skip = N-After,
    rows(A,X+Skip,X+N,X+Skip+1,Y+Skip+1,$\s,Gap);
context(A,X,Y,N,_,_,Acc) -> rows(A,X,X+N,X+1,Y+1,$\s,Acc).

rows(_,End,End,_,_,_,Acc) -> Acc;
rows(T,I,End,X,Y,Op,{_,_,{Old,New,W}}=Acc) ->
    Row = [number(X,Old,W),$\s,number(Y,New,W),$\s,Op,$\s,body(element(I+1,T),W)],
    rows(T,I+1,End,next(X),next(Y),Op,emit(Row,Acc)).

next(0) -> 0;
next(N) -> N+1.

number(0,_,W) -> binary:copy(<<" ">>,W);
number(N,Offset,W) -> column(integer_to_binary(N+Offset),W).
column(Text,W) -> [binary:copy(<<" ">>,W-byte_size(Text)),Text].
indent(W) -> binary:copy(<<" ">>,W*2+4).

body(Line,W) ->
    Size = byte_size(Line),
    case Line of
        <<Text:(Size-2)/binary,"\r\n">> -> [Text,<<" [CRLF]\n">>];
        <<_:(Size-1)/binary,"\n">> -> Line;
        _ -> [Line,$\n,indent(W),<<"\\ No newline at end of file\n">>]
    end.

%% Stop at a complete row. Never split a UTF-8 sequence or present a
%% partial line as if it were the actual replacement.
emit(Row,{Remaining,Acc,Format}) ->
    case Remaining-iolist_size(Row) of
        N when N >= 0 -> {N,[Row|Acc],Format};
        _ -> throw({truncated,Acc})
    end.

finish(Status,{_,Acc,_}) ->
    case unicode:characters_to_binary(lists:reverse(Acc)) of
        Text when is_binary(Text) -> {Status,Text};
        _ -> {limited,<<"Cannot display non-UTF-8 text.">>}
    end.
