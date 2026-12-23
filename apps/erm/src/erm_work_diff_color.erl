%% Display-only Pango attributes. The numbered diff stays authoritative.
%% Only literal tags below can become markup. No source text is an attribute.
-module(erm_work_diff_color).
-export([markup/1]).

-define(MAX_TEXT, 262144).
-define(MAX_ROWS, 8192).
-define(MAX_MARKUP, (2 bsl 20)).

-spec markup(binary()) -> binary() | plain.
markup(Text) when is_binary(Text), byte_size(Text) =< ?MAX_TEXT ->
    case is_binary(unicode:characters_to_binary(Text)) andalso
         re:run(Text, <<"[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F]|\\xEF\\xBF[\\xBE\\xBF]">>,
                [{capture,none}]) =:= nomatch of
        true -> lines(Text, ?MAX_ROWS, ?MAX_MARKUP, []);
        false -> plain
    end;
markup(_) -> plain.

%% Fall back to the complete plain comparison on either limit. Never cut
%% text or tags to fit, and preserve the absence of a final newline.
lines(<<>>, _, _, Acc) -> iolist_to_binary(lists:reverse(Acc));
lines(_, 0, _, _) -> plain;
lines(Text, Rows, Bytes, Acc) ->
    {Line,End,Rest} = case binary:match(Text, <<"\n">>) of
        {N,1} ->
            <<Part:N/binary,$\n,Tail/binary>> = Text,
            {Part,<<"\n">>,Tail};
        nomatch -> {Text,<<>>,<<>>}
    end,
    Out = [paint(Line),End],
    case Bytes - iolist_size(Out) of
        Left when Left >= 0 -> lines(Rest, Rows-1, Left, [Out|Acc]);
        _ -> plain
    end.

paint(<<"  Old   New   Change">> = Line) -> span(info, Line);
paint(<<"   Old    New   Change">> = Line) -> span(info, Line);
paint(<<"    Old     New   Change">> = Line) -> span(info, Line);
paint(<<"@@ ",_/binary>> = Line) -> span(info, Line);
paint(<<"diff --git ",_/binary>> = Line) -> span(info, Line);
paint(<<"--- ",_/binary>> = Line) -> span(info, Line);
paint(<<"+++ ",_/binary>> = Line) -> span(info, Line);
paint(<<"              ... ",_/binary>> = Line) -> span(gutter, Line);
paint(<<"                ... ",_/binary>> = Line) -> span(gutter, Line);
paint(<<"                  ... ",_/binary>> = Line) -> span(gutter, Line);
paint(Line) -> numbered(Line, 5).

%% Both Workbench renderers emit two right-aligned number columns. A sign
%% inside a context line is ordinary source, even when it looks like a hunk.
numbered(Line, W) when W =< 11, byte_size(Line) >= W*2+3 ->
    case Line of
        <<L:W/binary,$\s,R:W/binary,$\s,Sign,Body/binary>> ->
            case {column(L),column(R),Sign} of
                {blank,number,$+} -> span(add, Line);
                {number,blank,$-} -> span(remove, Line);
                {number,number,$\s} ->
                    [span(gutter, binary:part(Line,0,W*2+2)), $\s, escape(Body)];
                _ -> numbered(Line, W+1)
            end;
        _ -> numbered(Line, W+1)
    end;
numbered(Line, _) -> escape(Line).

column(<<>>) -> blank;
column(<<$\s,Rest/binary>>) -> column(Rest);
column(<<D,Rest/binary>>) when D >= $0, D =< $9 -> digits(Rest);
column(_) -> invalid.

digits(<<>>) -> number;
digits(<<D,Rest/binary>>) when D >= $0, D =< $9 -> digits(Rest);
digits(_) -> invalid.

%% Pair foreground and background for contrast across dark and light themes.
%% Keep the +/- indicators visible independently of color.
span(Role, Text) ->
    Colors = case Role of
        add ->    <<"foreground=\"#ABF5CD\" background=\"#123B2C\"">>;
        remove -> <<"foreground=\"#FFC0BD\" background=\"#4C232B\"">>;
        info ->   <<"foreground=\"#C4E2FF\" background=\"#193754\"">>;
        gutter -> <<"foreground=\"#C7D3DF\" background=\"#293745\"">>
    end,
    [<<"<span ">>,Colors,<<">">>,escape(Text),<<"</span>">>].

%% A literal CR is normalized by GMarkup. A character reference preserves
%% the original byte, including CRLF and standalone carriage returns.
escape(Text) -> escape(Text,<<>>).

escape(<<>>,Acc) -> Acc;
escape(<<$&,Tail/binary>>,Acc) -> escape(Tail,<<Acc/binary,"&amp;">>);
escape(<<$<,Tail/binary>>,Acc) -> escape(Tail,<<Acc/binary,"&lt;">>);
escape(<<$>,Tail/binary>>,Acc) -> escape(Tail,<<Acc/binary,"&gt;">>);
escape(<<$",Tail/binary>>,Acc) -> escape(Tail,<<Acc/binary,"&quot;">>);
escape(<<$',Tail/binary>>,Acc) -> escape(Tail,<<Acc/binary,"&apos;">>);
escape(<<$\r,Tail/binary>>,Acc) -> escape(Tail,<<Acc/binary,"&#13;">>);
escape(<<C,Tail/binary>>,Acc) -> escape(Tail,<<Acc/binary,C>>).
