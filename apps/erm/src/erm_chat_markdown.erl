%%%-------------------------------------------------------------------
%%% A bounded Markdown subset for native GTK labels and code widgets.
%%% Only this module creates Pango tags. Model text is always escaped;
%%% links are displayed as text and never become active URIs.
%%%-------------------------------------------------------------------
-module(erm_chat_markdown).

-export([blocks/1, inline/1, plain/1]).

-define(MAX_BYTES, 1048576).
-define(MAX_BLOCKS, 300).
-define(MAX_INLINE_DEPTH, 8).
-define(REPLACEMENT, <<239, 191, 189>>).
-define(TRUNCATED, <<"Display truncated. Copy the message to read its complete text.">>).

-spec blocks(unicode:chardata() | term()) -> [map()].
blocks(Input) ->
    {Text, InputTruncated} = bounded_text(Input),
    {Blocks, BlockTruncated} = parse_lines(lines(Text), [], 0),
    case InputTruncated orelse BlockTruncated of
        true ->
            %% A cut-off prompt line can still look like a valid shell command.
            [B#{closed => false} || B <- lists:sublist(Blocks, ?MAX_BLOCKS - 1)]
                ++ [prose(paragraph, ?TRUNCATED)];
        false -> Blocks
    end.

%% Copy the same bounded text the user sees. Strip only our own formatting
%% before decoding entities, so literal tags in model output remain literal.
-spec plain([map()]) -> binary().
plain(Blocks) ->
    iolist_to_binary(lists:join(<<"\n">>, [plain_block(B) || B <- Blocks])).

plain_block(#{kind := code, text := Text}) -> Text;
plain_block(#{kind := rule}) -> <<"---">>;
plain_block(#{kind := list_item, marker := Marker, markup := Markup}) ->
    [Marker, <<"  ">>, plain_markup(Markup)];
plain_block(#{markup := Markup}) -> plain_markup(Markup).

plain_markup(Markup) ->
    Raw = binary:replace(Markup, [<<"<b>">>, <<"</b>">>, <<"<i>">>, <<"</i>">>,
                                 <<"<tt>">>, <<"</tt>">>], <<>>, [global]),
    lists:foldl(fun({Entity, Char}, Text) -> binary:replace(Text, Entity, Char, [global]) end,
                Raw, [{<<"&lt;">>, <<"<">>}, {<<"&gt;">>, <<">">>}, {<<"&quot;">>, <<"\"">>},
                      {<<"&apos;">>, <<"'">>}, {<<"&amp;">>, <<"&">>}]).

-spec inline(unicode:chardata() | term()) -> binary().
inline(Input) ->
    {Text, Truncated} = bounded_text(Input),
    Markup = inline_binary(Text, 0),
    case Truncated of
        true -> <<Markup/binary, "\n", ?TRUNCATED/binary>>;
        false -> Markup
    end.

%% Bound bytes before repairing malformed UTF-8 and again afterwards: one
%% malformed byte can expand to the three-byte replacement character.
bounded_text(Input) ->
    Raw = input_binary(Input),
    RawTruncated = byte_size(Raw) > ?MAX_BYTES,
    Prefix = binary:part(Raw, 0, min(byte_size(Raw), ?MAX_BYTES)),
    Clean = repair_utf8(Prefix, []),
    {Bounded, RepairedTruncated} = utf8_prefix(Clean, ?MAX_BYTES),
    {Bounded, RawTruncated orelse RepairedTruncated}.

input_binary(Bin) when is_binary(Bin) -> Bin;
input_binary(List) when is_list(List) ->
    %% Do not first flatten an arbitrarily large chardata list. Read just
    %% enough bytes to distinguish an exact limit from truncated input.
    iolist_to_binary(chardata_prefix([List], ?MAX_BYTES + 1, []));
input_binary(_) -> <<>>.

chardata_prefix(_, Budget, Acc) when Budget =< 0 -> lists:reverse(Acc);
chardata_prefix([], _, Acc) -> lists:reverse(Acc);
chardata_prefix([[] | Rest], Budget, Acc) -> chardata_prefix(Rest, Budget, Acc);
chardata_prefix([[Head | Tail] | Rest], Budget, Acc) ->
    chardata_prefix([Head, Tail | Rest], Budget, Acc);
chardata_prefix([Bin | Rest], Budget, Acc) when is_binary(Bin) ->
    Size = min(byte_size(Bin), Budget),
    chardata_prefix(Rest, Budget - Size, [binary:part(Bin, 0, Size) | Acc]);
chardata_prefix([Char | Rest], Budget, Acc)
        when is_integer(Char), Char >= 0, Char =< 16#10FFFF,
             (Char < 16#D800 orelse Char > 16#DFFF) ->
    chardata_prefix([<<Char/utf8>> | Rest], Budget, Acc);
chardata_prefix([_ | Rest], Budget, Acc) ->
    chardata_prefix([?REPLACEMENT | Rest], Budget, Acc).

repair_utf8(Bin, Acc) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Clean when is_binary(Clean) -> iolist_to_binary(lists:reverse([Clean | Acc]));
        {error, Good, <<_, Rest/binary>>} ->
            repair_utf8(Rest, [?REPLACEMENT, Good | Acc]);
        {incomplete, Good, _} ->
            iolist_to_binary(lists:reverse([?REPLACEMENT, Good | Acc]))
    end.

utf8_prefix(Bin, Max) when byte_size(Bin) =< Max -> {Bin, false};
utf8_prefix(Bin, Max) ->
    Part = binary:part(Bin, 0, Max),
    case unicode:characters_to_binary(Part, utf8, utf8) of
        Clean when is_binary(Clean) -> {Clean, true};
        {incomplete, Good, _} -> {Good, true}
    end.

%% Preserve code bytes, including CRLF and whether the final line ends in
%% a newline. Classification alone treats CRLF as a normal line break.
lines(Text) -> line_endings(binary:split(Text, <<"\n">>, [global])).
line_endings([Last]) -> [{Last, <<>>}];
line_endings([Line | Rest]) -> [{Line, <<"\n">>} | line_endings(Rest)].

line_text({Raw, <<"\n">>}) ->
    case byte_size(Raw) of
        0 -> Raw;
        N -> case binary:at(Raw, N - 1) of
            13 -> binary:part(Raw, 0, N - 1);
            _ -> Raw
        end
    end;
line_text({Raw, _}) -> Raw.

parse_lines(Lines, Acc, Count) when Count >= ?MAX_BLOCKS ->
    {lists:reverse(Acc), lists:any(fun(L) -> trim(line_text(L)) =/= <<>> end, Lines)};
parse_lines([], Acc, _) -> {lists:reverse(Acc), false};
parse_lines([Line | Rest], Acc, Count) ->
    Text = line_text(Line),
    case classify(Text) of
        blank -> parse_lines(Rest, Acc, Count);
        {fence, Char, Size, Info} ->
            {Code, Tail, Fence} = code_lines(Rest, Char, Size, []),
            Block = Fence#{kind => code, text => Code, lang => language(Info)},
            parse_lines(Tail, [Block | Acc], Count + 1);
        {heading, Level, Content} ->
            parse_lines(Rest, [(prose(heading, Content))#{level => Level} | Acc], Count + 1);
        rule -> parse_lines(Rest, [#{kind => rule, text => <<>>} | Acc], Count + 1);
        {list_item, Marker, Content} ->
            parse_lines(Rest, [(prose(list_item, Content))#{marker => Marker} | Acc], Count + 1);
        {quote, Content} ->
            {QuoteLines, Tail} = quote_lines(Rest, [Content]),
            parse_lines(Tail, [prose(quote, join_lines(QuoteLines)) | Acc], Count + 1);
        paragraph ->
            {ParagraphLines, Tail} = paragraph_lines(Rest, [Text]),
            parse_lines(Tail, [prose(paragraph, join_lines(ParagraphLines)) | Acc], Count + 1)
    end.

prose(Kind, Text) -> #{kind => Kind, text => Text, markup => inline_binary(Text, 0)}.
join_lines(Lines) -> iolist_to_binary(lists:join(<<"\n">>, Lines)).

paragraph_lines([Line | Rest] = All, Acc) ->
    Text = line_text(Line),
    case classify(Text) of
        paragraph -> paragraph_lines(Rest, [Text | Acc]);
        _ -> {lists:reverse(Acc), All}
    end;
paragraph_lines([], Acc) -> {lists:reverse(Acc), []}.

quote_lines([Line | Rest] = All, Acc) ->
    case classify(line_text(Line)) of
        {quote, Text} -> quote_lines(Rest, [Text | Acc]);
        _ -> {lists:reverse(Acc), All}
    end;
quote_lines([], Acc) -> {lists:reverse(Acc), []}.

code_lines([Line | Rest], Char, Size, Acc) ->
    case fence(line_text(Line)) of
        {fence, Char, CloseSize, Info} when CloseSize >= Size ->
            case trim(Info) of
                <<>> -> {iolist_to_binary(lists:reverse(Acc)), Rest, #{}};
                _ -> code_lines(Rest, Char, Size, [tuple_to_list(Line) | Acc])
            end;
        _ -> code_lines(Rest, Char, Size, [tuple_to_list(Line) | Acc])
    end;
code_lines([], _, _, Acc) -> {iolist_to_binary(lists:reverse(Acc)), [], #{closed => false}}.

classify(Text) ->
    case trim(Text) of
        <<>> -> blank;
        _ -> case fence(Text) of
            no -> classify_prose(Text);
            Found -> Found
        end
    end.

fence(Text) ->
    case re:run(Text, <<"^ {0,3}(`{3,}|~{3,})(.*)$">>, [{capture, [1, 2], binary}]) of
        {match, [Run, Info]} -> {fence, binary:first(Run), byte_size(Run), Info};
        nomatch -> no
    end.

classify_prose(Text) ->
    case re:run(Text, <<"^ {0,3}(#{1,6})(?:[ \\t]+|$)(.*)$">>, [{capture, [1, 2], binary}]) of
        {match, [Marks, Content]} -> {heading, byte_size(Marks), Content};
        nomatch -> classify_rule(Text)
    end.

classify_rule(Text) ->
    Compact = re:replace(trim(Text), <<"[ \\t]">>, <<>>, [global, {return, binary}]),
    IsRule = case Compact of
        <<C, _/binary>> when byte_size(Compact) >= 3, (C =:= $- orelse C =:= $* orelse C =:= $_) ->
            binary:replace(Compact, <<C>>, <<>>, [global]) =:= <<>>;
        _ -> false
    end,
    case IsRule of
        true -> rule;
        false -> classify_list(Text)
    end.

classify_list(Text) ->
    case re:run(Text, <<"^ {0,3}([-+*]|[0-9]{1,9}[.)])[ \\t]+(.*)$">>, [{capture, [1, 2], binary}]) of
        {match, [Marker, Content]} ->
            DisplayMarker = case Marker of
                <<C>> when C =:= $-; C =:= $+; C =:= $* -> <<226, 128, 162>>;
                _ -> Marker
            end,
            {list_item, DisplayMarker, Content};
        nomatch -> case re:run(Text, <<"^ {0,3}>[ \\t]?(.*)$">>, [{capture, [1], binary}]) of
            {match, [Content]} -> {quote, Content};
            nomatch -> paragraph
        end
    end.

language(Info) ->
    case re:split(trim(Info), <<"[ \\t]+">>, [{return, binary}]) of
        [First | _] -> element(1, utf8_prefix(First, 80));
        _ -> <<>>
    end.

trim(Text) -> string:trim(Text, both, " \t\r\n").

%% Literal spans are escaped in batches. Once an unmatched link opener has
%% no possible closing delimiter, disable link matching for the suffix; this
%% avoids quadratic scanning for adversarial strings such as a million '['.
inline_binary(Text, Depth) when Depth >= ?MAX_INLINE_DEPTH -> escape(Text);
inline_binary(Text, Depth) -> iolist_to_binary(scan(Text, Depth, true, [])).

scan(<<>>, _Depth, _Links, Acc) -> lists:reverse(Acc);
scan(Text, Depth, Links, Acc) ->
    Tokens = case Links of
        true -> [<<"*">>, <<"_">>, <<"`">>, <<"[">>, <<"\\">>];
        false -> [<<"*">>, <<"_">>, <<"`">>, <<"\\">>]
    end,
    case binary:match(Text, Tokens) of
        nomatch -> lists:reverse([escape(Text) | Acc]);
        {Pos, _} when Pos > 0 ->
            <<Literal:Pos/binary, Rest/binary>> = Text,
            scan(Rest, Depth, Links, [escape(Literal) | Acc]);
        {0, _} -> token(Text, Depth, Links, Acc)
    end.

token(<<"\\", C, Rest/binary>>, Depth, Links, Acc)
        when (C >= 33 andalso C =< 47) orelse (C >= 58 andalso C =< 64)
             orelse (C >= 91 andalso C =< 96) orelse (C >= 123 andalso C =< 126) ->
    scan(Rest, Depth, Links, [escape(<<C>>) | Acc]);
token(<<"**", Rest/binary>>, Depth, Links, Acc) ->
    delimited(Rest, <<"**">>, <<"b">>, Depth, Links, Acc);
token(<<"__", Rest/binary>>, Depth, Links, Acc) ->
    delimited(Rest, <<"__">>, <<"b">>, Depth, Links, Acc);
token(<<"*", Rest/binary>>, Depth, Links, Acc) ->
    delimited(Rest, <<"*">>, <<"i">>, Depth, Links, Acc);
token(<<"_", Rest/binary>>, Depth, Links, Acc) ->
    delimited(Rest, <<"_">>, <<"i">>, Depth, Links, Acc);
token(<<"`", Rest/binary>>, Depth, Links, Acc) ->
    delimited(Rest, <<"`">>, <<"tt">>, Depth, Links, Acc);
token(<<"[", Rest/binary>>, Depth, _Links, Acc) ->
    case link_parts(Rest) of
        {ok, Label, Url, Tail} ->
            Rendered = [inline_binary(Label, Depth + 1), <<" (">>, escape(Url), <<")">>],
            scan(Tail, Depth, true, [Rendered | Acc]);
        no -> scan(Rest, Depth, false, [<<"[">> | Acc])
    end;
token(<<C, Rest/binary>>, Depth, Links, Acc) ->
    scan(Rest, Depth, Links, [escape(<<C>>) | Acc]).

delimited(Text, Delimiter, Tag, Depth, Links, Acc) ->
    case binary:match(Text, Delimiter) of
        {Pos, Size} when Pos > 0 ->
            <<Content:Pos/binary, _:Size/binary, Rest/binary>> = Text,
            Inner = case Tag of
                <<"tt">> -> escape(Content);
                _ -> inline_binary(Content, Depth + 1)
            end,
            Rendered = [<<"<">>, Tag, <<">">>, Inner, <<"</">>, Tag, <<">">>],
            scan(Rest, Depth, Links, [Rendered | Acc]);
        _ -> scan(Text, Depth, Links, [escape(Delimiter) | Acc])
    end.

link_parts(Text) ->
    case binary:match(Text, <<"](">>) of
        {Pos, 2} ->
            <<Label:Pos/binary, _Closing:2/binary, Rest/binary>> = Text,
            case binary:match(Rest, <<")">>) of
                {UrlSize, 1} ->
                    <<Url:UrlSize/binary, _Close, Tail/binary>> = Rest,
                    {ok, Label, Url, Tail};
                nomatch -> no
            end;
        nomatch -> no
    end.

escape(Text) ->
    %% XML/Pango cannot represent NUL and several C0 controls. Preserve the
    %% raw code/message text separately, but use replacement characters in
    %% display markup instead of letting one control reject a whole label.
    XmlText = re:replace(Text, <<"[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F]">>,
                        ?REPLACEMENT, [global, {return, binary}]),
    lists:foldl(fun({From, To}, Value) -> binary:replace(Value, From, To, [global]) end,
        XmlText, [{<<"&">>, <<"&amp;">>}, {<<"<">>, <<"&lt;">>},
               {<<">">>, <<"&gt;">>}, {<<"\"">>, <<"&quot;">>},
               {<<"'">>, <<"&apos;">>}]).
