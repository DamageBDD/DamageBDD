%% A small byte scanner for static HTML navigation links. Attribute values
%% remain URL references; resolution and origin checks belong to the crawler.
-module(damage_link_html).
-license("Apache-2.0").
-export([links/2]).

-define(IS_SPACE(C), (C =:= 32 orelse C =:= 9 orelse C =:= 13 orelse C =:= 10 orelse C =:= 12)).

-spec links(binary(), non_neg_integer()) ->
    {ok, undefined | binary(), [binary()]} | {error, too_many_links | malformed_html}.
links(Html, Limit) when is_binary(Html), is_integer(Limit), Limit >= 0 ->
    try scan(Html, Limit, undefined, [])
    catch throw:malformed_html -> {error, malformed_html} end.

scan(Bin, Left, Base, Acc) ->
    case binary:split(Bin, <<"<">>) of
        [_] -> {ok, Base, lists:reverse(Acc)};
        [_, <<"!--", B/binary>>] -> scan(skip(B, [<<"-->">>, <<"--!>">>]), Left, Base, Acc);
        [_, <<C, B/binary>>] when C =:= $!; C =:= $?; C =:= $/ ->
            scan(skip(B, <<">">>), Left, Base, Acc);
        [_, <<C, _/binary>> = B] when C >= $A, C =< $Z; C >= $a, C =< $z ->
            {Name, Attrs} = take(B, tag),
            {Href, Rest} = attrs(Attrs, undefined),
            case lower(Name) of
                <<"base">> when Base =:= undefined, is_binary(Href) ->
                    scan(Rest, Left, decode(Href), Acc);
                Tag when (Tag =:= <<"a">> orelse Tag =:= <<"area">>), is_binary(Href) ->
                    case Left of
                        0 -> {error, too_many_links};
                        _ -> scan(Rest, Left - 1, Base, [decode(Href) | Acc])
                    end;
                Tag when Tag =:= <<"script">>; Tag =:= <<"style">>; Tag =:= <<"textarea">>;
                         Tag =:= <<"title">>; Tag =:= <<"iframe">>; Tag =:= <<"xmp">>;
                         Tag =:= <<"noembed">>; Tag =:= <<"noframes">> ->
                    scan(raw_end(Rest, Tag), Left, Base, Acc);
                _ -> scan(Rest, Left, Base, Acc)
            end;
        [_, B] -> scan(B, Left, Base, Acc)
    end.

%% Match a complete raw-text end tag, ignoring e.g. </scripture>.
raw_end(Bin, Tag) ->
    N = byte_size(Tag),
    case binary:split(Bin, <<"</">>) of
        [_, <<Name:N/binary, C, _/binary>> = Rest] when C =:= $>; C =:= $/; ?IS_SPACE(C) ->
            case lower(Name) =:= Tag of
                true -> skip(Rest, <<">">>);
                false -> raw_end(Rest, Tag)
            end;
        [_, Rest] -> raw_end(Rest, Tag);
        [_] -> throw(malformed_html)
    end.

%% Parse even unrelated tags so a quoted value cannot inject a fake link.
%% The first occurrence wins when a tag repeats its href attribute.
attrs(<<$>, Rest/binary>>, Href) -> {Href, Rest};
attrs(<<C, Rest/binary>>, Href) when ?IS_SPACE(C); C =:= $/; C =:= $= -> attrs(Rest, Href);
attrs(<<>>, _) -> throw(malformed_html);
attrs(Bin, Href) ->
    {Name, Tail} = take(Bin, attribute),
    {Value, Rest} = case trim_left(Tail) of
        <<$=, B/binary>> -> value(trim_left(B));
        B -> {<<>>, B}
    end,
    case Href =:= undefined andalso lower(Name) =:= <<"href">> of
        true -> attrs(Rest, Value);
        false -> attrs(Rest, Href)
    end.

value(<<Q, B/binary>>) when Q =:= $"; Q =:= $' ->
    case binary:split(B, <<Q>>) of
        [V, Rest] -> {V, Rest};
        [_] -> throw(malformed_html)
    end;
value(B) -> take(B, unquoted).

trim_left(<<C, B/binary>>) when ?IS_SPACE(C) -> trim_left(B);
trim_left(B) -> B.

take(B, Kind) ->
    N = token_size(B, Kind, 0),
    <<Head:N/binary, Rest/binary>> = B,
    {Head, Rest}.

%% A slash inside an unquoted URL and equals signs in its query are data.
token_size(<<C, _/binary>>, Kind, N) when ?IS_SPACE(C); C =:= $>;
        C =:= $/, Kind =/= unquoted; C =:= $=, Kind =:= attribute -> N;
token_size(<<_, Rest/binary>>, Kind, N) -> token_size(Rest, Kind, N + 1);
token_size(<<>>, _, _) -> throw(malformed_html).

skip(B, Delimiter) ->
    case binary:split(B, Delimiter) of
        [_, Rest] -> Rest;
        [_] -> throw(malformed_html)
    end.

%% Only fold short ASCII tag and attribute names of interest.
lower(B) when byte_size(B) =< 8 ->
    << <<(if C >= $A, C =< $Z -> C + 32; true -> C end)>> || <<C>> <= B >>;
lower(_) -> other.

%% Bounded lookahead keeps a string of unmatched ampersands linear.
decode(Bin) -> decode(Bin, <<>>).
decode(Bin, Acc) ->
    case binary:split(Bin, <<"&">>) of
        [Text] -> <<Acc/binary, Text/binary>>;
        [Text, Tail] ->
            {Value, Rest} = reference(Tail),
            decode(Rest, <<Acc/binary, Text/binary, Value/binary>>)
    end.

reference(Bin) ->
    case binary:match(Bin, <<";">>, [{scope, {0, min(16, byte_size(Bin))}}]) of
        {N, 1} ->
            <<Name:N/binary, $;, Rest/binary>> = Bin,
            case entity(Name) of
                undefined -> {<<"&">>, Bin};
                Value -> {Value, Rest}
            end;
        nomatch -> {<<"&">>, Bin}
    end.

entity(A) when A =:= <<"amp">>; A =:= <<"AMP">> -> <<"&">>;
entity(A) when A =:= <<"quot">>; A =:= <<"QUOT">> -> <<"\"">>;
entity(A) when A =:= <<"lt">>; A =:= <<"LT">> -> <<"<">>;
entity(A) when A =:= <<"gt">>; A =:= <<"GT">> -> <<">">>;
entity(<<"apos">>) -> <<"'">>;
entity(<<"nbsp">>) -> <<160/utf8>>;
entity(<<"colon">>) -> <<":">>;
entity(<<"sol">>) -> <<"/">>;
entity(<<"num">>) -> <<"#">>;
entity(<<"quest">>) -> <<"?">>;
entity(<<"equals">>) -> <<"=">>;
entity(<<"#", X, Digits/binary>>) when X =:= $x; X =:= $X -> numeric(Digits, 16);
entity(<<"#", Digits/binary>>) -> numeric(Digits, 10);
entity(_) -> undefined.

numeric(<<Sign, _/binary>>, _) when Sign =:= $+; Sign =:= $- -> undefined;
numeric(Digits, Radix) ->
    try
        Code = binary_to_integer(Digits, Radix),
        case Code of 0 -> <<16#fffd/utf8>>; _ -> <<Code/utf8>> end
    catch error:badarg -> undefined end.
