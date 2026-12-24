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
                {ok, [C#{auto => suggest(Path,C,Candidate,Draft)} || C <- Chunks]}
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

suggest(_, #{main := T,candidate := T},_,_) -> {same,T};
suggest(_, #{main := B,base := B,candidate := T},_,_) -> {candidate,T};
suggest(_, #{candidate := B,base := B,main := T},_,_) -> {main,T};
suggest(Path, #{base := B,main := M,candidate := C}=Block,Source,Draft)
  when byte_size(B)+byte_size(M)+byte_size(C) =< 65536 ->
    case {filename:basename(Path),M,C} of
        {<<"erm_panel.erl">>,<<"click(",_/binary>>,<<"click(",_/binary>>} ->
            try panel_clicks(Block,Draft) catch throw:manual -> none end;
        _ -> line_suggestion(Path,B,M,C,Source)
    end;
suggest(_, _, _, _) -> none.

line_suggestion(Path,B,M,C,Source) ->
    case separate(B,M,C) of
        none -> structural(filename:extension(Path),B,M,C,Source);
        Result -> Result
    end.

%% Panel actions dispatch on a literal atom or tuple tag. Keep complete
%% clauses as bytes, without scanning downloaded atoms into the VM.
panel_clicks(#{base := B,main := M,candidate := C,start := At,block := Block},Draft) ->
    ensure(byte_size(Draft) =< 524288),
    Eol = case ends_with(M,<<"\r\n">>) of true -> <<"\r\n">>; false -> <<"\n">> end,
    [Base,Main,Candidate] = [panel_parts(X,Eol) || X <- [B,M,C]],
    Merged = merge_panel(Base,Main,Candidate),
    Keys = [K || {K,_} <- Merged],
    ensure(length(Keys) =:= length(lists:usort(Keys))),
    ensure(not lists:member(<<"_">>,Keys) orelse lists:keymember(<<"_">>,1,Base)),
    %% Include earlier manual choices and neighbouring unresolved blocks.
    Outside = [part(Draft,0,At),part(Draft,At+byte_size(Block),byte_size(Draft))],
    Pattern = <<"^[ \\t]*click\\s*\\(\\s*\\{?\\s*([a-z][a-zA-Z0-9_@]*|_)\\s*,">>,
    lists:foreach(fun(Text) ->
        case re:run(Text,Pattern,[multiline,global,{capture,[1],binary}]) of
            nomatch -> ok;
            {match,Names} -> ensure(not lists:any(fun([N]) -> lists:member(N,Keys) end,Names))
        end
    end,Outside),
    {panel_clicks,iolist_to_binary([Text || {_,Text} <- Merged])}.

panel_parts(<<>>,_) -> [];
panel_parts(<<"click(",_/binary>>=Text,Eol) ->
    ensure(ends_with(Text,Eol) andalso binary:match(Text,<<"\"\"\"">>) =:= nomatch),
    Lines = binary:split(Text,Eol,[global,trim]),
    ensure(length(Lines) =< 128 andalso lists:all(fun(L) ->
        binary:match(L,[<<"\r">>,<<"\n">>]) =:= nomatch
    end,Lines) andalso
           iolist_to_binary([[L,Eol] || L <- Lines]) =:= Text),
    panel_clauses(Lines,Eol);
panel_parts(_,_) -> throw(manual).

panel_clauses([],_) -> [];
panel_clauses([Head|Rest],Eol) ->
    {Body,Next} = lists:splitwith(fun(<<" ",_/binary>>) -> true; (_) -> false end,Rest),
    Lines = [Head|Body],
    Text = iolist_to_binary([[L,Eol] || L <- Lines]),
    Pattern = <<"\\Aclick\\( *(?:\\{([a-z][a-zA-Z0-9_@]*) *,[^\\n;()]+\\}|([a-z][a-zA-Z0-9_@]*)) *,"
                "\\s*(?:#\\{[^();]*\\}\\s*=\\s*)?S\\)\\s*(?:when [^;\\n]+)?->\\s*[^;\\s]">>,
    case re:run(Text,Pattern,[{capture,[1,2],binary}]) of
        {match,[Tuple,Atom]} ->
            Key = <<Tuple/binary,Atom/binary>>,
            Last = lists:last(Lines),
            ensure(ends_with(Last,<<";">>) andalso
                   re:run(Text,<<"\\n +(?:click\\s*\\(|-)|\\.\\r?\\n">>,[{capture,none}]) =:= nomatch),
            %% A diff may end on an inner case branch's semicolon.
            Opens = keyword_count(Text,<<"\\b(?:case|if|receive|try|begin|fun)\\b">>),
            ensure(Opens =:= keyword_count(Text,<<"\\bend\\b">>)),
            [{Key,Text}|panel_clauses(Next,Eol)];
        nomatch ->
            ensure(Next =:= [] andalso Body =:= [] andalso
                   re:run(Head,<<"\\Aclick\\( *_, *S\\) *-> *S\\.\\z">>,[{capture,none}]) =:= match),
            [{<<"_">>,Text}]
    end.

keyword_count(Text,Pattern) ->
    case re:run(Text,Pattern,[global,{capture,first,index}]) of
        nomatch -> 0;
        {match,Matches} -> length(Matches)
    end.

%% Original actions must remain in order. At each insertion point keep
%% main's additions first. A shared tag or a moved clause is ambiguous.
merge_panel([],M,C) -> M ++ C;
merge_panel([{Key,B}|Rest],M,C) ->
    Before = fun({K,_}) -> K =/= Key end,
    case {lists:splitwith(Before,M),lists:splitwith(Before,C)} of
        {{Left,[{Key,L}|Ms]},{Right,[{Key,R}|Cs]}} ->
            Choice = case {L,R} of
                {B,_} -> R;
                {_,B} -> L;
                {Same,Same} -> Same;
                _ -> throw(manual)
            end,
            Left ++ Right ++ [{Key,Choice}|merge_panel(Rest,Ms,Cs)];
        _ -> throw(manual)
    end.

structural(<<".erl">>, <<"handle_info({gtkgs, ",_/binary>>=B, M, <<"click(",_/binary>>=C, Source) ->
    try clicks(B,M,C,Source) catch throw:manual -> none end;
structural(<<".erl">>, <<" ",_/binary>>=B, M, C, _) ->
    try fields(B,M,C) catch throw:manual -> none end;
structural(Ext,B,M,C,_) -> exports(Ext,B,M,C).

%% A single unchanged GTK handler was moved to click/2. Move the complete
%% clauses main inserted immediately above it using the same direct rename.
%% Only anonymous data/args may disappear. All guards and bodies stay intact.
clicks(B,M,C,Source) ->
    ensure(byte_size(M) =< 8192 andalso byte_size(Source) =< 524288 andalso ends_with(M,B)),
    Eol = case ends_with(B,<<"\r\n">>) of true -> <<"\r\n">>; false -> <<"\n">> end,
    Head = binary:part(B,0,byte_size(B)-byte_size(Eol)),
    {Name,New} = click_head(Head),
    ensure(ends_with(New,<<" ->">>) andalso C =:= <<New/binary,Eol/binary>>),
    Added = binary:part(M,0,byte_size(M)-byte_size(B)),
    Lines = binary:split(Added,Eol,[global]),
    ensure(length(Lines) =< 65 andalso binary:match(Added,[<<"\"\"\"">>,<<"%">>]) =:= nomatch),
    Converted = click_clauses(Lines,[Name],Source),
    {clicks,iolist_to_binary(lists:join(Eol,Converted ++ [C]))}.

click_head(Line) ->
    Pattern = <<"\\Ahandle_info\\(\\{gtkgs, (wb_[a-z0-9_]+), click, _, _\\}, "
                "(#\\{job := idle, confirm := none(?:, [a-z][a-z0-9_]* := [A-Z][A-Za-z0-9_]*)*\\} = S\\)(?: ->)?)\\z">>,
    case re:run(Line,Pattern,[{capture,[1,2],binary}]) of
        {match,[Name,Args]} -> {Name,<<"click(",Name/binary,", ",Args/binary>>};
        _ -> throw(manual)
    end.

click_clauses([<<>>],_,_) -> [];
click_clauses([Head|Rest],Seen,Source) ->
    {Name,New} = click_head(Head),
    ensure(not lists:member(Name,Seen)),
    ensure(re:run(Source,<<"\\bclick\\s*\\(\\s*",Name/binary,"\\s*,">>,[{capture,none}]) =:= nomatch),
    {Body,Next} = lists:splitwith(fun(<<"    ",_/binary>>) -> true; (_) -> false end,Rest),
    ensure(Body =/= []),
    [Reply|Prior] = lists:reverse(Body),
    ensure(re:run(Reply,<<"^    \\{noreply,[^;\\r\\n]+\\};$">>,[{capture,none}]) =:= match),
    ensure(lists:all(fun(L) -> not ends_with(L,<<";">>) andalso not ends_with(L,<<".">>) end,Prior)),
    ensure(ends_with(New,<<" ->">>) orelse
           re:run(hd(Body),<<"^ +when .+ ->$">>,[{capture,none}]) =:= match),
    [New|Body] ++ click_clauses(Next,[Name|Seen],Source);
click_clauses(_,_,_) -> throw(manual).

%% A continued map update with independent new literal resets. Keep exact
%% punctuation and order. Never guess about expressions, removals, changed
%% values, duplicate keys or two insertions occupying the same gap.
fields(B,M,C) ->
    {Indent,Base,Tail} = reset_fields(B),
    Additions = fun(T) ->
        case reset_fields(T) of
            {Indent,Items,Tail} ->
                ensure([X || X <- Items, lists:member(X,Base)] =:= Base),
                Items;
            _ -> throw(manual)
        end
    end,
    Main = Additions(M),
    Candidate = Additions(C),
    ToLines = fun(Items) -> iolist_to_binary([[X,$\n] || X <- Items]) end,
    case separate_lines(ToLines(Base),ToLines(Main),ToLines(Candidate)) of
        {lines,Result} ->
            Entries = binary:split(Result,<<"\n">>,[global,trim]),
            Keys = [hd(binary:split(E,<<" ">>)) || E <- Entries],
            ensure(length(Keys) =:= length(lists:usort(Keys))),
            {fields,iolist_to_binary([Indent,lists:join(", ",Entries),Tail])};
        none -> none
    end.

reset_fields(Text) ->
    ensure(byte_size(Text) =< 2048),
    case re:run(Text,<<"\\A( +)([a-z0-9_ :=,]+)(\\}\\)*[;.,]?\\r?\\n)\\z">>,[{capture,all_but_first,binary}]) of
        {match,[Indent,Body,Tail]} ->
            Entries = binary:split(Body,<<", ">>,[global]),
            Valid = fun(X) -> re:run(X,<<"\\A[a-z][a-z0-9_]* := (?:undefined|none|false|null)\\z">>,
                                    [{capture,none}]) =:= match end,
            ensure(length(Entries) =< 64 andalso lists:all(Valid,Entries)),
            {Indent,Entries,Tail};
        _ -> throw(manual)
    end.

%% Merge complete line ranges only. Identical edits coalesce. Insertions
%% sharing an anchor with another edit are deliberately left for review.
separate(B,M,C) ->
    %% Reject repeated anchors. A shortest diff can align duplicate lines
    %% in different ways. Bound the total comparison cost per block too.
    case unique(B) andalso unique(M) andalso unique(C) of
        true -> separate_lines(B,M,C);
        false -> aligned(B,M,C)
    end.

%% Repeated blank lines or terminators are harmless when they stay in exactly
%% the same positions and every changed line has only one possible position.
aligned(B,M,C) ->
    [Base,Main,Candidate] = [binary:split(X,<<"\n">>,[global]) || X <- [B,M,C]],
    try
        ensure(length(Base) =< 513 andalso length(Base) =:= length(Main)
               andalso length(Base) =:= length(Candidate)),
        Rows = lists:zip3(Base,Main,Candidate),
        Stable = lists:usort([S || {S,S,S} <- Rows]),
        Vary = lists:append([lists:usort([X,Y,Z]) || {X,Y,Z} <- Rows, X =/= Y orelse X =/= Z]),
        ensure(length(Stable)+length(Vary) =:= length(lists:usort(Stable++Vary))),
        Text = [case Row of
            {L,L,R} -> R;
            {L,R,L} -> R;
            {_,R,R} -> R;
            _ -> throw(manual)
        end || Row <- Rows],
        {lines,iolist_to_binary(lists:join(<<"\n">>,Text))}
    catch throw:manual -> none end.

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
            Selected = case Which of
                file -> Chunks;
                {file,Skip} -> [C || C = #{start := S} <- Chunks,not is_map_key(S,Skip)];
                _ -> [lists:nth(Index,Chunks)]
            end,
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
choice({file,_}, C) -> maps:get(auto,C);
choice(chunk, C) -> maps:get(auto,C).

replace(Text,[],At) -> part(Text,At,byte_size(Text));
replace(Text,[{A,B,R}|Rest],At) -> [part(Text,At,A),R|replace(Text,Rest,B)].
