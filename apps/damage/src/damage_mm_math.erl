%% Apache-2.0. Money is fixed point; no floating-point order construction.
-module(damage_mm_math).
-export([scale/0, dec/1, fmt/1, ceil_div/2, down/2, up/2, mul/2,
         cost/3, step/1, symbol/1, field/3, hex/1]).
-define(S, 1000000000000000000).
scale() -> ?S.
dec(I) when is_integer(I), I >= 0 -> I * ?S;
dec(L) when is_list(L) -> dec(unicode:characters_to_binary(L));
dec(B) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 80 ->
    case re:run(B, <<"^[0-9]+(\\.[0-9]+)?$">>, [{capture, none}]) of
        match ->
            [Whole | Rest] = binary:split(B, <<".">>),
            Fraction = case Rest of [] -> <<>>; [F] -> F end,
            %% Extra zeroes do not lose precision; nonzero sub-atto values fail.
            Significant = string:trim(Fraction, trailing, "0"),
            true = byte_size(Significant) =< 18,
            Digits = <<Significant/binary, (binary:copy(<<"0">>, 18-byte_size(Significant)))/binary>>,
            binary_to_integer(Whole) * ?S + binary_to_integer(Digits);
        _ -> error(invalid_decimal)
    end;
dec(_) -> error(invalid_decimal).
fmt(I) when is_integer(I), I >= 0 ->
    W = integer_to_binary(I div ?S), R = I rem ?S,
    case R of
        0 -> W;
        _ ->
            F0 = integer_to_binary(R),
            F = <<(binary:copy(<<"0">>, 18-byte_size(F0)))/binary, F0/binary>>,
            <<W/binary, ".", (string:trim(F, trailing, "0"))/binary>>
    end.
ceil_div(N, D) when is_integer(N), N >= 0, is_integer(D), D > 0 -> (N+D-1) div D.
down(N, Step) when N >= 0, Step > 0 -> (N div Step) * Step.
up(N, Step) when N >= 0, Step > 0 -> ceil_div(N, Step) * Step.
mul(A, B) when A >= 0, B >= 0 -> ceil_div(A*B, ?S).
cost(P, Q, Fee) -> N = mul(P, Q), N + mul(N, Fee).
%% Coinstore tickSz/lotSz are DECIMAL PRECISION COUNTS, not literal steps.
step(B) when is_binary(B) -> step(binary_to_integer(B));
step(N) when is_integer(N), N >= 0, N =< 18 -> ipow(10, 18-N).
ipow(_, 0) -> 1;
ipow(B, N) -> B * ipow(B, N-1).
symbol(L) when is_list(L) -> symbol(unicode:characters_to_binary(L));
symbol(B) when is_binary(B) ->
    U = string:uppercase(B),
    case lists:member(U, [<<"DAMAGEUSDT">>, <<"BTCUSDT">>]) of
        true -> U;
        false -> error(unsupported_market_maker_symbol)
    end.
field(Key, M, Default) when is_atom(Key), is_map(M) ->
    maps:get(Key, M, maps:get(atom_to_binary(Key, utf8), M, Default)).
hex(B) -> iolist_to_binary([io_lib:format("~2.16.0b", [C]) || <<C>> <= B]).
