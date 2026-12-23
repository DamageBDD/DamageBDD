%% Local, descriptive hints only. Never scan Erlang tokens in the desktop VM
%% (identifiers in a candidate could exhaust its atom table). No summary is
%% used to decide whether a conflict can be resolved or verified.
-module(erm_work_change_summary).
-export([describe/3]).

-define(MAX_SCAN, 262144).
-define(MAX_LABEL, 200).

-spec describe(binary(), binary(), binary()) -> binary().
describe(_, Same, Same) -> <<"No changes to this file.">>;
describe(Path, Before, After) when byte_size(Before) =< ?MAX_SCAN, byte_size(After) =< ?MAX_SCAN ->
    try
        Parts = case filename:extension(Path) of
            Ext when Ext =:= <<".erl">>; Ext =:= <<".hrl">>; Ext =:= <<".escript">> ->
                source(Before, After);
            Ext when Ext =:= <<".md">>; Ext =:= <<".markdown">> ->
                Sections = <<"^#{1,6}[ \\t]+([^\\r\\n]{1,80})\\r?$">>,
                changes(index(Before, Sections), index(After, Sections), heading);
            _ -> []
        end,
        case compact(Parts, <<>>) of
            <<>> -> location(Before, After);
            Brief -> Brief
        end
    catch
        %% Malformed text must never prevent a manual review.
        throw:too_many_sections -> location(Before, After);
        error:_ -> location(Before, After)
    end;
describe(_, Before, After) -> location(Before, After).

source(Before, After) ->
    %% Count all clauses under the same name. Do not guess arities from
    %% patterns containing nested commas, guards, macros or records.
    Forms = <<"^(-[a-z][a-z_]{0,39}(?=[. (\\t])|[a-z][a-zA-Z0-9_@]{0,47}(?=[ \\t]*\\())">>,
    Old = index(Before, Forms),
    New = index(After, Forms),
    Attr = fun(<<"-",_/binary>>, _) -> true; (_, _) -> false end,
    OldAttrs = maps:filter(Attr, Old),
    NewAttrs = maps:filter(Attr, New),
    %% A button can move from a fixed row into a per-item menu, where its
    %% caption is chosen at runtime. Do not report that control as removed.
    Buttons = buttons(Before),
    AfterButtons = buttons(After),
    Retained = maps:with(dynamic_buttons(After), Buttons),
    changes(Buttons, maps:merge(Retained,AfterButtons), button) ++
        changes(OldAttrs, NewAttrs, declaration) ++
        changes(maps:without(maps:keys(OldAttrs), Old), maps:without(maps:keys(NewAttrs), New), function).

%% Recognise only Workbench's literal button calls and static action rows.
buttons(Bin) ->
    Pattern = <<"^[ \\t]*(?:button\\([A-Za-z_0-9]+,[ \\t]*|\\{)(wb_[a-z0-9_]+),"
                "[ \\t]*(?:<<\"[a-z0-9_]+\">>,[ \\t]*)?\"([^\"\\r\\n]{1,80})\",">>,
    case re:run(Bin, Pattern, [multiline, global, {capture, [1,2], binary}]) of
        nomatch -> #{};
        {match, Hits} -> maps:from_list([{Id, Name} || [Id, Label] <- Hits,
                                       Name <- [caption(Label)], printable(Name)])
    end.

%% Ignore a leading decorative symbol when comparing readable captions.
caption(<<Symbol/utf8, " ", Text/binary>>) when Symbol =:= 16#21BB; Symbol =:= 16#2315 ->
    string:trim(Text,leading," ");
caption(Text) -> Text.

dynamic_buttons(Bin) ->
    Pattern = <<"^[ \\t]*\\[?\\{(wb_[a-z0-9_]+),[ \\t]*[A-Z][A-Za-z0-9_]*,[ \\t]*\"">>,
    case re:run(Bin,Pattern,[multiline,global,{capture,[1],binary}]) of
        nomatch -> [];
        {match,Hits} -> [Id || [Id] <- Hits]
    end.

%% Index text from one column-zero declaration or heading to the next.
%% Ignore trailing blank lines when a new function or section is appended.
index(Bin, Pattern) ->
    {ok, Re} = re:compile(Pattern, [multiline]),
    index(Bin, heads(Bin, Re, 0, 4096, []), #{}).

%% Bound matches before allocating a list for every line of dense input.
heads(_, _, _, 0, _) -> throw(too_many_sections);
heads(Bin, Re, Pos, Left, Found) ->
    case re:run(Bin, Re, [{offset, Pos}, {capture, [0,1], index}]) of
        nomatch -> lists:reverse(Found);
        {match, [{Start, Len}, _] = Hit} -> heads(Bin, Re, Start+Len, Left-1, [Hit|Found])
    end.

index(_, [], Acc) -> Acc;
index(Bin, [[{Start,_}, Name] | More], Acc) ->
    End = case More of [] -> byte_size(Bin); [[{Next,_},_] | _] -> Next end,
    Body = section(string:trim(binary:part(Bin, Start, End - Start), trailing, " \t\r\n")),
    Key = binary:part(Bin, Name),
    index(Bin, More, Acc#{Key => [Body | maps:get(Key, Acc, [])]}).

%% A comment introducing the next function shouldn't count as a change to
%% a preceding -export or function that already ended with a period.
section(<<"#",_/binary>> = Markdown) -> Markdown;
section(Text) ->
    case binary:split(Text, <<"\n%">>) of
        [Part,_] ->
            Code = string:trim(Part, trailing, " \t\r\n"),
            case binary:last(Code) of $. -> Code; _ -> Text end;
        _ -> Text
    end.

changes(Old, New, Kind) ->
    Added = maps:without(maps:keys(Old), New),
    Changed = maps:filter(fun(K, V) -> is_map_key(K, Old) andalso map_get(K, Old) =/= V end, New),
    Removed = maps:without(maps:keys(New), Old),
    [sentence(Verb, Kind, Entries) || {Verb, Entries} <-
        [{"Adds ", Added}, {"Updates ", Changed}, {"Removes ", Removed}], map_size(Entries) > 0].

sentence(Verb, Kind, Entries) ->
    {Noun, Labels} = case Kind of
        button -> {"button", [quote(N) || N <- maps:values(Entries)]};
        heading -> {"section", [quote(N) || N <- maps:keys(Entries), printable(N)]};
        declaration -> {"declaration", maps:keys(Entries)};
        function -> {"function", maps:keys(Entries)}
    end,
    case Labels of
        [] -> [];
        [One] -> [Verb, "the ", One, " ", Noun, "."];
        _ -> [Verb, Noun, "s ", names(lists:sort(Labels)), "."]
    end.

printable(Bin) ->
    re:run(Bin, <<"^[\\p{L}\\p{M}0-9 ./_&+@()!?#'-]{1,48}$">>, [unicode,{capture,none}]) =:= match.

quote(Bin) -> <<16#201C/utf8, Bin/binary, 16#201D/utf8>>.
names([One, Two | Rest]) when byte_size(One) + byte_size(Two) > 120 ->
    [One, " and ", integer_to_binary(length(Rest)+1), " more"];
names([One, Two]) -> [One, " and ", Two];
names([One, Two | Rest]) -> [One, ", ", Two, " and ", integer_to_binary(length(Rest)), " more"].

compact([], Acc) -> Acc;
compact([[] | Rest], Acc) -> compact(Rest, Acc);
compact([Sentence | Rest], Acc) ->
    Next = iolist_to_binary([Acc, case Acc of <<>> -> ""; _ -> " " end, Sentence]),
    case byte_size(Next) =< ?MAX_LABEL - 4 of
        true -> compact(Rest, Next);
        false -> <<Acc/binary, " ", 16#2026/utf8>>
    end.

%% Compare spans without copying prose or literal values into the label.
%% The unchanged prefix and suffix cannot overlap or include partial lines.
location(A, B) when byte_size(A) > ?MAX_SCAN; byte_size(B) > ?MAX_SCAN ->
    Pos = binary:longest_common_prefix([A, B]),
    iolist_to_binary(["First change at byte ", integer_to_binary(Pos + 1), "."]);
location(A, B) ->
    P = binary:longest_common_prefix([A, B]),
    Head = newlines(binary:part(A, 0, P)),
    Tail = binary:longest_common_suffix([A, B]),
    Shared = lines(binary:part(A, byte_size(A) - Tail, Tail)),
    Full = case boundary(A, Tail) andalso boundary(B, Tail) of
        true -> Shared;
        false -> max(0, Shared - 1)
    end,
    M = lines(A) - Head,
    N = lines(B) - Head,
    Last = min(Full, min(M, N)),
    iolist_to_binary(span(Head + 1, M - Last, N - Last)).

boundary(Bin, N) -> byte_size(Bin) =:= N orelse binary:at(Bin, byte_size(Bin) - N - 1) =:= $\n.

span(L, 0, N) -> ["Inserts ", quantity(N), " at line ", integer_to_binary(L), "."];
span(L, N, 0) -> ["Removes ", quantity(N), " starting on line ", integer_to_binary(L), "."];
span(L, 1, 1) -> ["Edits line ", integer_to_binary(L), "."];
span(L, N, N) -> ["Edits span ", quantity(N), " starting on line ", integer_to_binary(L), "."];
span(L, M, N) -> ["Replaces ", quantity(M), " starting on line ", integer_to_binary(L),
                  " with ", quantity(N), "."].

quantity(1) -> "1 line";
quantity(N) -> [integer_to_binary(N), " lines"].

lines(<<>>) -> 0;
lines(Bin) -> newlines(Bin) + case binary:last(Bin) of $\n -> 0; _ -> 1 end.

newlines(<<Block:16384/binary, Rest/binary>>) ->
    length(binary:matches(Block, <<"\n">>)) + newlines(Rest);
newlines(Bin) -> length(binary:matches(Bin, <<"\n">>)).
