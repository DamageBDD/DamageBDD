%% Decode a fixed-amount Bitcoin mainnet BOLT11 and VERIFY it against the
%% operator-pinned funding-provider pubkey. No JS decoder, CLN call or key recovery.
-module(damage_inventory_bolt11).
-license("Apache-2.0").
-export([decode/2]).
-import(damage_inventory_util,[need/2,uint/1,unhex/1,hex/1]).
-define(ALPHABET,"qpzry9x8gf2tvdw0s3jn54khce6mua7l").

decode(Invoice,ExpectedHex) when is_binary(Invoice), byte_size(Invoice) =< 12000 ->
    Lower = string:lowercase(Invoice),
    need(Invoice =:= Lower orelse Invoice =:= string:uppercase(Invoice),mixed_case_invoice),
    Parts = binary:matches(Lower,<<"1">>), need(Parts =/= [],invalid_invoice),
    {Sep,_} = lists:last(Parts),
    <<HRP:Sep/binary,$1,Encoded/binary>> = Lower,
    Words = [word(C) || C <- binary_to_list(Encoded)],
    need(length(Words) > 117,invalid_invoice),
    H = binary_to_list(HRP), Expanded = [C bsr 5 || C <- H] ++ [0] ++ [C band 31 || C <- H],
    need(polymod(Expanded++Words) =:= 1,invalid_invoice_checksum),
    Data = lists:sublist(Words,length(Words)-6),
    {Unsigned,SigWords} = lists:split(length(Data)-104,Data),
    <<R:32/binary,S:32/binary,Recovery>> = to_bytes(SigWords),
    need(Recovery < 4,invalid_invoice_signature),
    Pub = unhex(ExpectedHex),
    need(byte_size(Pub) =:= 33 andalso (binary:first(Pub) =:= 2 orelse binary:first(Pub) =:= 3),invalid_route_payee),
    Hash = crypto:hash(sha256,<<HRP/binary,(padded_bytes(Unsigned))/binary>>),
    DR = der_int(R), DS = der_int(S), Len = byte_size(DR)+byte_size(DS),
    DER = <<16#30,Len,DR/binary,DS/binary>>,
    need(crypto:verify(ecdsa,sha256,{digest,Hash},DER,[Pub,secp256k1]),invalid_invoice_signature),
    {TimeWords,Fields} = lists:split(7,Unsigned), TS = word_integer(TimeWords),
    Tags = tags(Fields,#{}),
    Payment = one(1,Tags), need(length(Payment) =:= 52,invalid_payment_hash),
    PaymentHash = to_bytes(Payment), need(byte_size(PaymentHash) =:= 32,invalid_payment_hash),
    Descriptions = length(maps:get(13,Tags,[]))+length(maps:get(23,Tags,[])),
    need(Descriptions =:= 1,invalid_invoice_description),
    case maps:get(19,Tags,[]) of
        [] -> ok;
        [NW] -> need(to_bytes(NW) =:= Pub,invoice_payee_not_allowed);
        _ -> need(false,duplicate_payee)
    end,
    Expiry = case maps:get(6,Tags,[]) of [] -> 3600; [X] -> word_integer(X); _ -> need(false,duplicate_expiry) end,
    Amount = amount(HRP), need(Amount > 0,invalid_invoice_amount),
    #{payment_hash => hex(PaymentHash),amount_msat => integer_to_binary(Amount),
      payee => string:lowercase(ExpectedHex),expires_at => (TS+Expiry)*1000}.

word(C) ->
    case string:chr(?ALPHABET,C) of 0 -> need(false,invalid_invoice_character); N -> N-1 end.
polymod(W) -> lists:foldl(fun(V,C) ->
    Top = C bsr 25, Base = ((C band 16#1ffffff) bsl 5) bxor V,
    lists:foldl(fun({Bit,G},A) ->
        case (Top bsr Bit) band 1 of 1 -> A bxor G; 0 -> A end
    end,Base,[{0,16#3b6a57b2},{1,16#26508e6d},{2,16#1ea119fa},{3,16#3d4233dd},{4,16#2a1462b3}])
end,1,W).
to_bytes(W) ->
    Bits = << <<X:5>> || X <- W >>, N = bit_size(Bits) div 8, P = bit_size(Bits) rem 8,
    <<Bytes:N/binary,Pad:P>> = Bits, need(P < 5 andalso Pad =:= 0,invalid_invoice_padding), Bytes.
padded_bytes(W) ->
    Bits = << <<X:5>> || X <- W >>, P = (8-bit_size(Bits) rem 8) rem 8,
    <<Bits/bitstring,0:P>>.
word_integer(W) -> lists:foldl(fun(X,A)-> (A bsl 5) bor X end,0,W).
tags([],Acc) -> Acc;
tags([T,H,L|Rest],Acc) ->
    N = H*32+L, need(N =< length(Rest),invalid_invoice_tag),
    {Data,Tail} = lists:split(N,Rest), tags(Tail,Acc#{T => maps:get(T,Acc,[])++[Data]});
tags(_,_) -> need(false,invalid_invoice_tag).
one(T,M) -> case maps:get(T,M,[]) of [W] -> W; _ -> need(false,invalid_invoice_tag_count) end.
amount(HRP) ->
    case re:run(HRP,<<"^lnbc([1-9][0-9]*)([munp]?)$">>,[{capture,[1,2],binary}]) of
        {match,[N,Unit]} ->
            A = uint(N),
            case Unit of
                <<>> -> A*100000000000;
                <<"m">> -> A*100000000;
                <<"u">> -> A*100000;
                <<"n">> -> A*100;
                <<"p">> -> need(A rem 10 =:= 0,sub_msat_invoice), A div 10
            end;
        _ -> need(false,mainnet_amount_invoice_required)
    end.
der_int(B) ->
    V0 = binary:encode_unsigned(binary:decode_unsigned(B)),
    V = case binary:first(V0) band 128 of 0 -> V0; _ -> <<0,V0/binary>> end,
    <<2,(byte_size(V)),V/binary>>.
