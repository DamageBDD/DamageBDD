%% Native inventory primitives. No floats and no atoms created from user input.
-module(damage_inventory_util).
-license("Apache-2.0").
-export([need/2,g/2,g/3,keys/2,text/2,owner/1,uint/1,int/3,dec/1,fmt/1,
         scale/0,ceil_div/2,mul_up/2,floor_step/2,ceil_step/2,ms/0,day/0,
         hex/1,unhex/1,hash/1,id/0,error_code/1,public_action/1,
         decode_exchange/1,canonical/1]).

need(true, _) -> ok;
need(_, Code) -> throw({inventory, Code}).
g(K, M) -> g(K, M, undefined).
g(K, M, Default) when is_atom(K), is_map(M) ->
    maps:get(K, M, maps:get(atom_to_binary(K, utf8), M, Default));
g(K, M, Default) when is_binary(K), is_map(M) -> maps:get(K, M, Default).
keys(M, Allowed) when is_map(M) ->
    need(lists:all(fun(K) -> lists:member(K, Allowed) end, maps:keys(M)), unknown_field);
keys(_, _) -> need(false, invalid_object).
text(B, Max) when is_binary(B), byte_size(B) > 0, byte_size(B) =< Max ->
    need(re:run(B, <<"[\\x00-\\x1f\\x7f]">>, [{capture, none}]) =:= nomatch, invalid_text), B;
text(_, _) -> need(false, invalid_text).
owner(B) ->
    _ = text(B, 104),
    need(re:run(B, <<"^ak_[1-9A-HJ-NP-Za-km-z]{20,100}$">>, [{capture, none}]) =:= match, invalid_owner), B.
uint(I) when is_integer(I), I >= 0, I < 1000000000000000000 -> I;
uint(B) when is_binary(B) ->
    need(re:run(B, <<"^(0|[1-9][0-9]{0,17})$">>, [{capture, none}]) =:= match, invalid_integer),
    binary_to_integer(B);
uint(_) -> need(false, invalid_integer).
int(I, Lo, Hi) -> need(is_integer(I) andalso I >= Lo andalso I =< Hi, invalid_integer), I.
scale() -> 1000000000000000000.
dec(B) when is_binary(B) ->
    need(re:run(B, <<"^(0|[1-9][0-9]{0,17})(\\.[0-9]{1,18})?$">>, [{capture, none}]) =:= match, invalid_decimal),
    case binary:split(B, <<".">>) of
        [Whole] -> binary_to_integer(Whole) * scale();
        [Whole, Frac] -> binary_to_integer(Whole) * scale() +
            binary_to_integer(<<Frac/binary, (binary:copy(<<"0">>, 18-byte_size(Frac)))/binary>>)
    end;
dec(_) -> need(false, invalid_decimal).
fmt(N) when is_integer(N), N >= 0 ->
    Whole = integer_to_binary(N div scale()),
    case N rem scale() of
        0 -> Whole;
        R ->
            Digits = integer_to_binary(R),
            Padded = <<(binary:copy(<<"0">>, 18-byte_size(Digits)))/binary, Digits/binary>>,
            Frac = trim_zero(Padded), <<Whole/binary, ".", Frac/binary>>
    end.
trim_zero(B) ->
    case binary:last(B) of
        $0 -> trim_zero(binary:part(B, 0, byte_size(B)-1));
        _ -> B
    end.
ceil_div(A,B) when is_integer(A), A >= 0, is_integer(B), B > 0 -> (A+B-1) div B.
mul_up(A,B) -> ceil_div(A*B, scale()).
floor_step(A,S) when S > 0 -> (A div S)*S.
ceil_step(A,S) -> ceil_div(A,S)*S.
ms() -> erlang:system_time(millisecond).
day() -> erlang:system_time(second) div 86400.
hex(B) -> string:lowercase(binary:encode_hex(B)).
unhex(B) when is_binary(B) ->
    need(byte_size(B) rem 2 =:= 0 andalso
         re:run(B, <<"^[0-9a-fA-F]+$">>, [{capture, none}]) =:= match, invalid_hex),
    binary:decode_hex(string:uppercase(B)).
id() -> hex(crypto:strong_rand_bytes(16)).
hash(T) -> hex(crypto:hash(sha256, canonical(T))).
canonical(T) when is_map(T) ->
    term_to_binary(canonical_term(T));
canonical(T) -> term_to_binary(canonical_term(T)).
canonical_term(T) when is_map(T) -> {map, lists:sort([{K, canonical_term(V)} || {K,V} <- maps:to_list(T)])};
canonical_term(T) when is_list(T) -> [canonical_term(V) || V <- T];
canonical_term(T) -> T.
error_code({inventory, Code}) when is_atom(Code) -> atom_to_binary(Code, utf8);
error_code(_) -> <<"inventory_operation_failed">>.
public_action(A) ->
    (maps:with([id,kind,state,digest,created_at,expires_at], A))#{
        details => maps:get(public, A), result => maps:get(result, A, null)}.

%% Quote JSON numeric tokens before JSX decoding. Exchange decimals and 64-bit
%% order IDs remain exact text. Strings/escapes are copied, not reinterpreted.
decode_exchange(B) when is_binary(B), byte_size(B) =< 2000000 ->
    try jsx:decode(iolist_to_binary(numbers(binary_to_list(B), false, [])), [return_maps])
    catch _:_ -> need(false, invalid_exchange_json) end.
numbers([], _, Acc) -> lists:reverse(Acc);
numbers([$\\,C|T], true, Acc) -> numbers(T, true, [[ $\\, C ]|Acc]);
numbers([$"|T], In, Acc) -> numbers(T, not In, [$"|Acc]);
numbers([C|T], false, Acc) when C =:= $-; C >= $0, C =< $9 ->
    {N, Rest} = lists:splitwith(fun(X) ->
        (X >= $0 andalso X =< $9) orelse lists:member(X, "-.eE+") end, [C|T]),
    need(re:run(N, "^-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?$", [{capture,none}]) =:= match,
         invalid_exchange_json),
    numbers(Rest, false, [[$",N,$"]|Acc]);
numbers([C|T], In, Acc) -> numbers(T, In, [C|Acc]).
