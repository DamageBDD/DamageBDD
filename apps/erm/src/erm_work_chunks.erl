%% Local draft suggestions only. Never open the working tree, evaluate source
%% or modify the Git review plan. An explicit review still precedes EUnit.
-module(erm_work_chunks).
-export([inspect/2, resolve/4]).

-define(MAX_BYTES, (4 bsl 20)).
-define(MAX_CHUNKS, 256).

%% Accept only intact, ordered blocks from the original diff3 proposal. A
%% hand edit outside a block is fine. Marker-like source, edited alternatives
%% or malformed delimiters require the normal text editor.
inspect(#{<<"base">> := Base, <<"main">> := Main, <<"candidate">> := Candidate,
          <<"path">> := Path, <<"proposed">> := Original}, Draft)
  when is_binary(Draft), byte_size(Draft) =< ?MAX_BYTES ->
    try
        case blocks(Draft) of
            [] -> {ok, []};
            Chunks ->
                Inputs = [Base, Main, Candidate],
                ensure(lists:all(fun(T) -> erm_work_git:first_marker(T) =:= nomatch end, Inputs)),
                case Original =:= Draft of
                    true -> ok;
                    false -> subsequence(Chunks, blocks(Original))
                end,
                %% Git sometimes synthesises a newline just before an EOF
                %% delimiter. Do not guess whether that newline belongs.
                ensure(lists:all(fun(T) -> T =:= <<>> orelse binary:last(T) =:= $\n end, Inputs)
                       orelse not lists:any(fun(#{block := B}) -> ends_with(Original, B) end, Chunks)),
                {ok, [C#{auto => suggest(Path,C)} || C <- Chunks]}
        end
    catch throw:manual -> manual end;
inspect(_, _) -> manual.

ends_with(T, B) ->
    N = byte_size(T) - byte_size(B),
    N >= 0 andalso binary:part(T, N, byte_size(B)) =:= B.

ensure(true) -> ok;
ensure(false) -> throw(manual).

subsequence([], _) -> ok;
subsequence([#{block := B}|Cs], [#{block := B}|Rest]) -> subsequence(Cs, Rest);
subsequence(Cs, [_|Rest]) -> subsequence(Cs, Rest);
subsequence(_, []) -> throw(manual).

blocks(Text) -> blocks(Text, 0, [], 0).

blocks(Text, Offset, Acc, Count) ->
    case marker(Text,Offset) of
        none -> lists:reverse(Acc);
        {Start, A, <<"<<<<<<< main">>} when Count < ?MAX_CHUNKS ->
            {P, B} = expect(Text, A, <<"||||||| base">>),
            {Q, C} = expect(Text, B, <<"=======">>),
            {R, End} = expect(Text, C, <<">>>>>>> candidate">>),
            Block = #{start => Start, block => part(Text, Start, End),
                      main => part(Text,A,P), base => part(Text,B,Q), candidate => part(Text,C,R)},
            blocks(Text, End, [Block|Acc], Count+1);
        _ -> throw(manual)
    end.

part(T, From, To) -> binary:part(T, From, To-From).

expect(T, Offset, Expected) ->
    case marker(T, Offset) of
        {P, End, Expected} -> {P, End};
        _ -> throw(manual)
    end.

marker(T, Offset) ->
    Rest = binary:part(T, Offset, byte_size(T)-Offset),
    case erm_work_git:first_marker(Rest) of
        nomatch -> none;
        {match,[{At,_}]} ->
            P = Offset + At,
            N = min(32,byte_size(T)-P),
            case binary:match(T, <<"\n">>, [{scope,{P,N}}]) of
                {E,1} ->
                    End = case E > P andalso binary:at(T,E-1) =:= $\r of true -> E-1; false -> E end,
                    {P,E+1,part(T,P,End)};
                nomatch -> throw(manual)
            end
    end.

suggest(_, #{main := T,candidate := T}) -> {same,T};
suggest(_, #{main := B,base := B,candidate := T}) -> {candidate,T};
suggest(_, #{candidate := B,base := B,main := T}) -> {main,T};
suggest(Path, #{base := B,main := M,candidate := C}) when byte_size(B)+byte_size(M)+byte_size(C) =< 65536 ->
    case separate(B,M,C) of
        none -> exports(filename:extension(Path),B,M,C);
        Result -> Result
    end;
suggest(_, _) -> none.

%% Merge complete line ranges only. Identical edits coalesce. Insertions
%% sharing an anchor with another edit are deliberately left for review.
separate(B,M,C) ->
    %% Reject repeated anchors. A shortest diff can align duplicate lines
    %% in different ways. Bound the total comparison cost per block too.
    case unique(B) andalso unique(M) andalso unique(C) of
        true -> separate_lines(B,M,C);
        false -> none
    end.

unique(Text) ->
    Lines = binary:split(Text,<<"\n">>,[global]),
    length(Lines) =< 65 andalso length(lists:usort(Lines)) =:= length(Lines).

separate_lines(B,M,C) ->
    case {erm_work_line_diff:changes(B,M),erm_work_line_diff:changes(B,C)} of
        {{ok,Left},{ok,Right}} ->
            Edits = lists:usort(Left++Right),
            case independent(Edits) of
                true -> {lines,iolist_to_binary(splice(Edits, binary:split(B, <<"\n">>, [global]), 0))};
                false -> none
            end;
        _ -> none
    end.

independent([{A,B,_},{C,D,_}=Next|Rest]) ->
    (B < C orelse (B =:= C andalso A < B andalso C < D)) andalso independent([Next|Rest]);
independent(_) -> true.

splice([], Lines, _) -> lists:join(<<"\n">>, Lines);
splice([{A,B,T}|Rest], Lines, N) ->
    {Before, Tail} = lists:split(A-N, Lines),
    [[ [L,$\n] || L <- Before ], T | splice(Rest,lists:nthtail(B-A,Tail),B)].

%% An Erlang export list is a set. Limit this to one unquoted, literal
%% declaration with both sides retaining the original entries in order.
exports(<<".erl">>, B, M, C) ->
    case {export_list(B),export_list(M),export_list(C)} of
        {{Base,Eol},{Main,Eol},{Candidate,Eol}} ->
            case lists:prefix(Base,Main) andalso lists:prefix(Base,Candidate) of
                true ->
                    Added = Candidate -- Main,
                    case Added of
                        [] -> {exports,M};
                        _ ->
                            Prefix = binary:part(M,0,byte_size(M)-3-byte_size(Eol)),
                            {exports,iolist_to_binary([Prefix,", ",lists:join(", ",Added),"]).",Eol])}
                    end;
                false -> none
            end;
        _ -> none
    end;
exports(_,_,_,_) -> none.

export_list(T) when byte_size(T) =< 2048 ->
    case re:run(T, <<"\\A-export\\(\\[([^\\]\\r\\n]+)\\]\\)\\.(\\r?\\n)\\z">>,
                [{capture,[1,2],binary}]) of
        {match,[Body,Eol]} ->
            Names = [string:trim(N) || N <- binary:split(Body,<<",">>,[global])],
            Valid = fun(N) -> re:run(N,<<"\\A[a-z][a-zA-Z0-9_@]*/[0-9]{1,3}\\z">>,[{capture,none}]) =:= match end,
            case length(Names) =:= length(lists:usort(Names)) andalso lists:all(Valid,Names) of
                true -> {Names,Eol};
                false -> none
            end;
        _ -> none
    end;
export_list(_) -> none.

%% Positions refer to one exact draft. Copy untouched ranges byte for byte,
%% including unrelated manual edits, CRLFs and unresolved chunks.
resolve(Row, Text, Which, Index) ->
    case inspect(Row,Text) of
        {ok,Chunks} when Index >= 1, Index =< length(Chunks) ->
            Selected = case Which of file -> Chunks; _ -> [lists:nth(Index,Chunks)] end,
            Edits = [{S,S+byte_size(B),Result} || #{start := S,block := B}=C <- Selected,
                       {_,Result} <- [choice(Which,C)]],
            Result = iolist_to_binary(replace(Text,Edits,0)),
            erm_work_os:require(byte_size(Result) =< ?MAX_BYTES andalso Result =/= <<>>,
                                "That choice would leave an empty or oversized draft. Use the editor."),
            {Result,length(Edits)};
        _ -> {Text,0}
    end.

choice(main, C) -> {main,maps:get(main,C)};
choice(candidate, C) -> {candidate,maps:get(candidate,C)};
choice(file, C) -> maps:get(auto,C);
choice(chunk, C) -> maps:get(auto,C).

replace(Text,[],At) -> part(Text,At,byte_size(Text));
replace(Text,[{A,B,R}|Rest],At) -> [part(Text,At,A),R|replace(Text,Rest,B)].
