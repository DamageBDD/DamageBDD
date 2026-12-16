%% D-Bus protocol version 1, no Unix descriptor negotiation. Wire signatures
%% stay binary. A variant is {Signature, Value}, a struct is a tuple, ay is
%% binary and a{kv} is a map. No peer-provided text becomes an Erlang atom.
-module(erm_panel_dbus_wire).
-export([encode/1, next/1]).

-define(MAX_HEADER, 65536).
-define(MAX_BODY, 8388608).
-define(MAX_ITEMS, 16384).
-define(MAX_DEPTH, 48).

%% All emitted frames are little endian. The 16-byte fixed header and both
%% variable sections start at eight-byte boundaries, so offsets start at 0.
encode(#{type := Kind, serial := Serial, args := Args} = Msg) ->
    Type = case Kind of call -> 1; return -> 2; error -> 3; signal -> 4 end,
    Flags = maps:get(flags, Msg, 0),
    Sig = iolist_to_binary(maps:get(signature, Msg, <<>>)),
    Fields = [{N, {T, maps:get(Key, Msg)}} || {N, Key, T} <- headers(), maps:is_key(Key, Msg), N =/= 8],
    Header = case Sig of <<>> -> Fields; _ -> [{8, {<<"g">>, Sig}} | Fields] end,
    H = encode_list({struct, "yv"}, Header, 0),
    B = encode_fields(signature(Sig), Args, 0),
    HS = iolist_size(H),
    BS = iolist_size(B),
    true = HS =< ?MAX_HEADER andalso BS =< ?MAX_BODY andalso Serial > 0,
    iolist_to_binary([<<$l, Type, Flags, 1, BS:32/little, Serial:32/little, HS:32/little>>,
                      H, zeros(padding(HS, 8)), B]).

headers() ->
    [{1, path, <<"o">>}, {2, interface, <<"s">>}, {3, member, <<"s">>},
     {4, error_name, <<"s">>}, {5, reply_serial, <<"u">>}, {6, destination, <<"s">>},
     {7, sender, <<"s">>}, {8, signature, <<"g">>}].

%% Incremental stream framing. A malformed payload only invalidates that
%% message. A bad frame prefix or oversized frame invalidates the stream.
next(Bin) when byte_size(Bin) < 16 -> more;
next(<<Order, Type, Flags, 1, B:4/binary, S:4/binary, H:4/binary, Rest/binary>>)
  when Order =:= $l; Order =:= $B ->
    Endian = case Order of $l -> little; $B -> big end,
    BS = binary:decode_unsigned(B, Endian),
    Serial = binary:decode_unsigned(S, Endian),
    HS = binary:decode_unsigned(H, Endian),
    Pad = padding(HS, 8),
    if
        BS > ?MAX_BODY; HS > ?MAX_HEADER; Serial =:= 0 -> invalid;
        byte_size(Rest) < HS + Pad + BS -> more;
        true ->
            <<Head:HS/binary, _:Pad/binary, Body:BS/binary, Left/binary>> = Rest,
            try
                Kind = case Type of 1 -> call; 2 -> return; 3 -> error; 4 -> signal end,
                Fields = maps:from_list(decode_list({struct, "yv"}, Head, 0, Endian, 1, 0, [])),
                Info = maps:from_list([{Key, Val} || {N, Key, T} <- headers(),
                                  {SigType, Val} <- [maps:get(N, Fields, none)], SigType =:= T]),
                Sig = maps:get(signature, Info, <<>>),
                {Args, <<>>} = decode_fields(signature(Sig), Body, 0, Endian, 1),
                {ok, Info#{type => Kind, serial => Serial, flags => Flags,
                           signature => Sig, args => Args}, Left}
            catch
                error:_ -> {skip, Left}
            end
    end;
next(_) -> invalid.

%% Parse each type once, independent of array length. Empty structs and
%% incomplete or over-nested signatures must never enter the array reader.
signature(Sig) when byte_size(Sig) =< 255 ->
    {Types, []} = types(binary_to_list(Sig), 0),
    Types.

types([], _) -> {[], []};
types([$) | More], _) -> {[], [$) | More]};
types(Chars, D) ->
    {Type, Tail} = type(Chars, D),
    {Others, Rest} = types(Tail, D),
    {[Type | Others], Rest}.

type(_, D) when D > ?MAX_DEPTH -> error(nesting);
type([$a, ${, Key | Tail], D) ->
    true = lists:member(Key, "ybnqiuxtdsog"),
    {Value, [$} | More]} = type(Tail, D + 1),
    {{array, {dict, Key, Value}}, More};
type([$a | Tail], D) ->
    {Child, Rest} = type(Tail, D + 1),
    {{array, Child}, Rest};
type([$( | Tail], D) ->
    {[_|_] = Types, [$) | Rest]} = types(Tail, D + 1),
    {{struct, Types}, Rest};
type([T | Rest], _) ->
    true = lists:member(T, "ybnqiuxtdsogv"),
    {T, Rest}.

align(T) when T =:= $y; T =:= $v; T =:= $g -> 1;
align(T) when T =:= $n; T =:= $q -> 2;
align(T) when T =:= $x; T =:= $t; T =:= $d -> 8;
align({struct, _}) -> 8;
align({dict, _, _}) -> 8;
align(_) -> 4.

padding(Pos, Alignment) -> (-Pos) band (Alignment - 1).
zeros(N) -> <<0:(8*N)>>.

encode_fields([], [], _) -> [];
encode_fields([T|Ts], [V|Vs], P) ->
    Part = encode_one(T, V, P),
    [Part | encode_fields(Ts, Vs, P + iolist_size(Part))].

encode_list(_, [], _) -> [];
encode_list(T, [V|Vs], P) ->
    Part = encode_one(T, V, P),
    [Part | encode_list(T, Vs, P + iolist_size(Part))].

encode_one(T, V, P) ->
    Pad = padding(P, align(T)),
    [zeros(Pad), put_value(T, V, P + Pad)].

put_value($y, V, _) -> <<V>>;
put_value($b, true, _) -> <<1:32/little>>;
put_value($b, false, _) -> <<0:32/little>>;
put_value(T, V, _) when T =:= $n; T =:= $q -> <<V:16/little>>;
put_value(T, V, _) when T =:= $i; T =:= $u -> <<V:32/little>>;
put_value(T, V, _) when T =:= $x; T =:= $t -> <<V:64/little>>;
put_value($d, V, _) -> <<V:64/float-little>>;
put_value(T, V, _) when T =:= $s; T =:= $o; T =:= $g ->
    B = unicode:characters_to_binary(V),
    nomatch = binary:match(B, <<0>>),
    N = byte_size(B),
    case T of
        $g when N =< 255 -> <<N, B/binary, 0>>;
        $g -> error(signature_length);
        _ -> <<N:32/little, B/binary, 0>>
    end;
put_value($v, {Sig, V}, P) ->
    [T] = signature(iolist_to_binary(Sig)),
    Prefix = put_value($g, Sig, P),
    [Prefix, encode_one(T, V, P + byte_size(Prefix))];
put_value({struct, Types}, V, P) -> encode_fields(Types, tuple_to_list(V), P);
put_value({dict, K, T}, {Key, Value}, P) -> encode_fields([K,T], [Key,Value], P);
put_value({array, T}, V, P) ->
    Pad = padding(P + 4, align(T)),
    Start = P + 4 + Pad,
    Raw = case T of
        $y -> iolist_to_binary(V);
        {dict, _, _} -> encode_list(T, maps:to_list(V), Start);
        _ -> encode_list(T, V, Start)
    end,
    [<<(iolist_size(Raw)):32/little>>, zeros(Pad), Raw].

decode_fields([], Bin, _, _, _) -> {[], Bin};
decode_fields([T|Ts], Bin, P, E, D) ->
    {V, Tail} = decode_one(T, Bin, P, E, D),
    {Vs, Rest} = decode_fields(Ts, Tail, P + byte_size(Bin) - byte_size(Tail), E, D),
    {[V|Vs], Rest}.

decode_list(_, <<>>, _, _, _, _, Acc) -> lists:reverse(Acc);
decode_list(T, Bin, P, E, D, N, Acc) when N < ?MAX_ITEMS ->
    {V, Tail} = decode_one(T, Bin, P, E, D),
    Used = byte_size(Bin) - byte_size(Tail),
    true = Used > 0,
    decode_list(T, Tail, P + Used, E, D, N + 1, [V|Acc]).

decode_one(T, Bin, P, E, D) when D =< ?MAX_DEPTH ->
    Pad = padding(P, align(T)),
    <<0:(8*Pad), Data/binary>> = Bin,
    value(T, Data, P + Pad, E, D).

value($b, Bin, _, E, _) ->
    {V, Tail} = uint(4, Bin, E),
    {case V of 1 -> true; 0 -> false end, Tail};
value($d, <<V:64/float-little,Tail/binary>>, _, little, _) -> {V, Tail};
value($d, <<V:64/float-big,Tail/binary>>, _, big, _) -> {V, Tail};
value(T, Bin, _, E, _) when T =:= $s; T =:= $o; T =:= $g ->
    {N, Tail} = uint(align(T), Bin, E),
    <<Text:N/binary, 0, Rest/binary>> = Tail,
    nomatch = binary:match(Text, <<0>>),
    {Text, Rest};
value($v, Bin, P, E, D) ->
    {Sig, Data} = value($g, Bin, P, E, D),
    [T] = signature(Sig),
    {V, Tail} = decode_one(T, Data, P + 2 + byte_size(Sig), E, D + 1),
    {{Sig, V}, Tail};
value({struct, Types}, Bin, P, E, D) ->
    {Fields, Tail} = decode_fields(Types, Bin, P, E, D + 1),
    {list_to_tuple(Fields), Tail};
value({dict, K, T}, Bin, P, E, D) -> value({struct, [K,T]}, Bin, P, E, D);
value({array, T}, Bin, P, E, D) ->
    {N, AfterSize} = uint(4, Bin, E),
    Pad = padding(P + 4, align(T)),
    <<0:(8*Pad), Data:N/binary, Tail/binary>> = AfterSize,
    Content = case T of
        $y -> Data;
        _ ->
            L = decode_list(T, Data, P + 4 + Pad, E, D + 1, 0, []),
            case T of {dict, _, _} -> maps:from_list(L); _ -> L end
    end,
    {Content, Tail};
value(T, Bin, _, E, _) when T =:= $n; T =:= $i; T =:= $x ->
    Size = align(T),
    {V, Tail} = uint(Size, Bin, E),
    High = 1 bsl (8*Size - 1),
    {(V bxor High) - High, Tail};
value(T, Bin, _, E, _) -> uint(align(T), Bin, E).

uint(N, Bin, E) ->
    <<Data:N/binary, Tail/binary>> = Bin,
    {binary:decode_unsigned(Data, E), Tail}.
