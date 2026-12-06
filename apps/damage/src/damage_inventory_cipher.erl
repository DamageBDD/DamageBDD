%% NIP-44 v2 / NIP-04 primitives using OTP crypto. Payloads capped at 65535
%% plaintext bytes; signatures must be verified by the caller before decrypting.
-module(damage_inventory_cipher).
-license("Apache-2.0").
-export([shared/2,conversation_key/2,encrypt/4,decrypt/4,padded_length/1,ct_equal/2]).
-import(damage_inventory_util,[need/2]).
shared(Secret,Pub) when byte_size(Secret) =:= 32, byte_size(Pub) =:= 32 ->
    %% crypto validates the private scalar and compressed on-curve peer key.
    crypto:compute_key(ecdh,<<2,Pub/binary>>,Secret,secp256k1).
conversation_key(Secret,Pub) -> crypto:mac(hmac,sha256,<<"nip44-v2">>,shared(Secret,Pub)).
encrypt(nip44,Secret,Pub,Plain) ->
    N = byte_size(Plain), need(N >= 1 andalso N =< 65535,invalid_nwc_plaintext),
    Nonce = crypto:strong_rand_bytes(32),
    {K,IV,MacKey} = message_keys(conversation_key(Secret,Pub),Nonce),
    Padded = <<N:16/big,Plain/binary,0:((padded_length(N)-N)*8)>>,
    CT = crypto:crypto_one_time(chacha20,K,<<0:32/little,IV/binary>>,Padded,true),
    MAC = crypto:mac(hmac,sha256,MacKey,<<Nonce/binary,CT/binary>>),
    base64:encode(<<2,Nonce/binary,CT/binary,MAC/binary>>);
encrypt(nip04,Secret,Pub,Plain) ->
    IV = crypto:strong_rand_bytes(16), Pad = 16-(byte_size(Plain) rem 16),
    Data = <<Plain/binary,(binary:copy(<<Pad>>,Pad))/binary>>,
    CT = crypto:crypto_one_time(aes_256_cbc,shared(Secret,Pub),IV,Data,true),
    <<(base64:encode(CT))/binary,"?iv=",(base64:encode(IV))/binary>>.
decrypt(nip44,Secret,Pub,Encoded) ->
    need(is_binary(Encoded) andalso byte_size(Encoded) >= 132 andalso byte_size(Encoded) =< 90000,invalid_nwc_ciphertext),
    Decoded = base64:decode(Encoded), Len = byte_size(Decoded)-65,
    need(Len >= 34 andalso Len =< 65538,invalid_nwc_ciphertext),
    <<2,Nonce:32/binary,CT:Len/binary,MAC:32/binary>> = Decoded,
    {K,IV,MacKey} = message_keys(conversation_key(Secret,Pub),Nonce),
    Expected = crypto:mac(hmac,sha256,MacKey,<<Nonce/binary,CT/binary>>),
    need(ct_equal(MAC,Expected),invalid_nwc_mac),
    <<N:16/big,Rest/binary>> = crypto:crypto_one_time(chacha20,K,<<0:32/little,IV/binary>>,CT,false),
    need(N >= 1 andalso N =< 65535 andalso byte_size(Rest) =:= padded_length(N),invalid_nwc_padding),
    PadLen = byte_size(Rest)-N,
    <<Plain:N/binary,Padding:PadLen/binary>> = Rest,
    need(Padding =:= binary:copy(<<0>>,PadLen),invalid_nwc_padding),
    need(is_binary(unicode:characters_to_binary(Plain,utf8,utf8)),invalid_nwc_utf8), Plain;
decrypt(nip04,Secret,Pub,Encoded) ->
    need(byte_size(Encoded) =< 90000,invalid_nwc_ciphertext),
    [C,I] = binary:split(Encoded,<<"?iv=">>), CT = base64:decode(C), IV = base64:decode(I),
    need(byte_size(IV) =:= 16 andalso byte_size(CT) > 0 andalso byte_size(CT) rem 16 =:= 0,invalid_nwc_ciphertext),
    Padded = crypto:crypto_one_time(aes_256_cbc,shared(Secret,Pub),IV,CT,false),
    Pad = binary:last(Padded), need(Pad >= 1 andalso Pad =< 16,invalid_nwc_padding),
    Size = byte_size(Padded)-Pad, <<Plain:Size/binary,Padding:Pad/binary>> = Padded,
    need(Padding =:= binary:copy(<<Pad>>,Pad),invalid_nwc_padding), Plain.
message_keys(C,Nonce) ->
    T1 = crypto:mac(hmac,sha256,C,<<Nonce/binary,1>>),
    T2 = crypto:mac(hmac,sha256,C,<<T1/binary,Nonce/binary,2>>),
    T3 = crypto:mac(hmac,sha256,C,<<T2/binary,Nonce/binary,3>>),
    <<K:32/binary,IV:12/binary,MAC:32/binary,_/binary>> = <<T1/binary,T2/binary,T3/binary>>,
    {K,IV,MAC}.
padded_length(N) when N >= 1, N =< 32 -> 32;
padded_length(N) when N > 32, N =< 65535 ->
    P = next_power(N,1), Chunk = case P =< 256 of true -> 32; false -> P div 8 end,
    Chunk * (((N-1) div Chunk)+1).
next_power(N,P) when P >= N -> P;
next_power(N,P) -> next_power(N,P*2).
ct_equal(A,B) when is_binary(A),is_binary(B),byte_size(A) =:= byte_size(B) ->
    ct_xor(A,B,0) =:= 0;
ct_equal(_,_) -> false.
ct_xor(<<>>,<<>>,N) -> N;
ct_xor(<<A,R/binary>>,<<B,S/binary>>,N) -> ct_xor(R,S,N bor (A bxor B)).
