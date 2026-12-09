%% X.509 metadata and policy using OTP records. No online issuer/revocation fetch.
-module(damage_tls_certificate).
-license("Apache-2.0").
-include_lib("public_key/include/public_key.hrl").
-export([inventory/4, san_identity/2, dns_matches/2, timestamp/1,
         pq_oid/1, signature_strength/1]).

-spec inventory(binary(), map(), integer(), non_neg_integer()) ->
    {ok, map(), map()} | {error, atom()}.
inventory(Der, Target, Now, WarningDays) when is_binary(Der), byte_size(Der) =< 65536 ->
    try
        Cert = public_key:pkix_decode_cert(Der, otp),
        #'OTPCertificate'{tbsCertificate = TBS, signatureAlgorithm = Sig} = Cert,
        #'OTPTBSCertificate'{subjectPublicKeyInfo = SPKI, validity = Validity} = TBS,
        Exts = extensions(Cert),
        true = length(Exts) =< 128,
        OIDs = [OID || #'Extension'{extnID = OID} <- Exts],
        true = length(OIDs) =:= length(lists:usort(OIDs)),
        #'Validity'{notBefore = Before0, notAfter = After0} = Validity,
        Before = timestamp(Before0), After = timestamp(After0),
        {Key, KeyStatus} = key_info(SPKI),
        {SigStatus, Digest} = signature_strength(Sig),
        SigOID = algorithm_oid(Sig),
        {DNS, IPs} = sans(Cert),
        CA = is_ca(extension(Exts, {2,5,29,19}, absent)),
        Features = tls_features(extension(Exts, {1,3,6,1,5,5,7,1,24}, absent)),
        MustStaple = lists:member(5, Features) orelse lists:member(17, Features),
        FeaturesSupported = lists:all(fun(F) -> F =:= 5 end, Features),
        EKU = case extension(Exts, {2,5,29,37}, absent) of
            absent -> null;
            EKUValues when is_list(EKUValues) -> [oid(O) || O <- EKUValues]
        end,
        Remaining = (After - Now) / 86400,
        Inv = #{<<"sha256">> => string:lowercase(binary:encode_hex(crypto:hash(sha256, Der))),
            <<"public_key">> => Key, <<"signature_oid">> => oid(SigOID),
            <<"signature_digest">> => Digest, <<"not_before">> => iso(Before),
            <<"not_after">> => iso(After), <<"days_remaining">> => Remaining,
            <<"validity_days">> => (After - Before) / 86400,
            <<"san_dns_count">> => length(DNS), <<"san_ip_count">> => length(IPs),
            <<"eku_oids">> => EKU, <<"is_ca">> => CA, <<"must_staple">> => MustStaple,
            <<"tls_features">> => Features,
            <<"embedded_sct_count">> => sct_count(extension(Exts, {1,3,6,1,4,1,11129,2,4,2}, absent))},
        Checks = #{
            <<"certificate_tls_feature_policy">> => c(
                case FeaturesSupported of true -> pass; false -> unknown end, medium,
                <<"Only status_request feature 5 is handled; other mandatory TLS features remain unknown">>, Features),
            <<"certificate_san_identity">> => c(bool(san_identity(Cert, Target)), high,
                <<"SAN-only DNS/IP identity; no common-name fallback">>, null),
            <<"certificate_valid_now">> => c(bool(Before =< Now andalso Now =< After), high,
                <<"Leaf validity at the runner UTC clock">>, null),
            <<"certificate_expiry_margin">> =>
                (c(bool(After - Now >= WarningDays * 86400), low,
                   <<"Operator renewal margin, not a cryptographic break">>,
                   #{<<"required_days">> => WarningDays, <<"remaining_days">> => Remaining}))#{
                    <<"category">> => <<"operations">>},
            <<"certificate_public_key_strength">> => c(KeyStatus, high,
                <<"RSA >=2048; recognized EC >=256; EdDSA or standardized PQ signature key">>, Key),
            <<"certificate_signature_strength">> => c(SigStatus, high,
                <<"Known SHA-256-or-stronger, EdDSA or PQ signature; unsupported parameters remain unknown">>,
                #{<<"oid">> => oid(SigOID), <<"digest">> => Digest}),
            <<"certificate_not_ca">> => c(bool(not CA), medium,
                <<"Server leaf must not be a CA certificate">>, null),
            <<"certificate_key_pq_inventory">> => pq_check(key_pq_status(Key),
                <<"Leaf key inventory only; classical is not a present-day exploit finding">>, Key),
            <<"certificate_signature_pq_inventory">> => pq_check(
                case pq_oid(SigOID) of true -> pass; false when SigStatus =:= unknown -> unknown;
                    false -> fail end,
                <<"Certificate signature inventory only, not a validated PQ authentication path">>, oid(SigOID))},
        {ok, Inv, Checks}
    catch _:_ -> {error, unsupported_or_invalid_certificate} end;
inventory(_, _, _, _) -> {error, certificate_size_limit}.

-spec san_identity(term(), map()) -> boolean().
san_identity(Der, Target) when is_binary(Der) ->
    try san_identity(public_key:pkix_decode_cert(Der, otp), Target) catch _:_ -> false end;
san_identity(Cert, #{host := Host, ip := undefined}) ->
    try {DNS, _} = sans(Cert), lists:any(fun(P) -> dns_matches(Host, P) end, DNS)
    catch _:_ -> false end;
san_identity(Cert, #{ip := IP}) when is_tuple(IP) ->
    try
        {_, IPs} = sans(Cert),
        Encoded = case tuple_size(IP) of
            4 -> << <<N:8>> || N <- tuple_to_list(IP) >>;
            8 -> << <<N:16>> || N <- tuple_to_list(IP) >>
        end,
        lists:member(Encoded, IPs)
    catch _:_ -> false end.

-spec dns_matches(binary() | list(), binary() | list()) -> boolean().
dns_matches(Host0, Pattern0) ->
    Host = string:lowercase(unicode:characters_to_binary(Host0)),
    Pattern = string:lowercase(unicode:characters_to_binary(Pattern0)),
    case binary:split(Pattern, <<".">>, [global]) of
        [<<"*">>, A, B | Rest] when A =/= <<>>, B =/= <<>> ->
            Tail = [A, B | Rest],
            case binary:split(Host, <<".">>, [global]) of
                [<<"xn--", _/binary>> | _] -> false;
                [Label | HostTail] when Label =/= <<>> ->
                    HostTail =:= Tail andalso
                    not lists:any(fun(L) -> binary:match(L, <<"*">>) =/= nomatch end, Tail);
                _ -> false
            end;
        _ -> Host =:= Pattern andalso binary:match(Pattern, <<"*">>) =:= nomatch
    end.

extensions(#'OTPCertificate'{tbsCertificate = #'OTPTBSCertificate'{extensions = asn1_NOVALUE}}) -> [];
extensions(#'OTPCertificate'{tbsCertificate = #'OTPTBSCertificate'{extensions = E}}) -> E.
extension(Exts, OID, Default) ->
    case [V || #'Extension'{extnID = O, extnValue = V} <- Exts, O =:= OID] of
        [] -> Default;
        [Value] -> Value;
        _ -> error(duplicate_extension)
    end.
sans(Cert) ->
    SAN = extension(extensions(Cert), {2,5,29,17}, []),
    true = length(SAN) =< 256,
    {[unicode:characters_to_binary(N) || {dNSName, N} <- SAN],
     [iolist_to_binary(IP) || {iPAddress, IP} <- SAN]}.
is_ca(absent) -> false;
is_ca(#'BasicConstraints'{cA = CA}) when is_boolean(CA) -> CA.

key_info(#'OTPSubjectPublicKeyInfo'{algorithm = Alg, subjectPublicKey = Key}) ->
    OID = algorithm_oid(Alg),
    Base = #{<<"oid">> => oid(OID), <<"kind">> => <<"unknown">>, <<"bits">> => null},
    case {OID, Key} of
        {{1,2,840,113549,1,1,RSAKind}, #'RSAPublicKey'{modulus = N}}
          when RSAKind =:= 1; RSAKind =:= 10 ->
            Bits = integer_bits(N), {Base#{<<"kind">> => <<"RSA">>, <<"bits">> => Bits}, bool(Bits >= 2048)};
        {{1,2,840,10045,2,1}, _} ->
            case curve_info(element(3, Alg)) of
                {Name, Bits} ->
                    {Base#{<<"kind">> => <<"EC">>, <<"bits">> => Bits, <<"curve">> => Name}, bool(Bits >= 256)};
                unknown -> {Base#{<<"kind">> => <<"EC">>}, unknown}
            end;
        {{1,3,101,112}, _} -> {Base#{<<"kind">> => <<"Ed25519">>}, pass};
        {{1,3,101,113}, _} -> {Base#{<<"kind">> => <<"Ed448">>}, pass};
        {{1,2,840,10040,4,1}, _} -> {Base#{<<"kind">> => <<"DSA">>}, fail};
        _ -> case pq_oid(OID) of
            true -> {Base#{<<"kind">> => <<"standardized_PQ_signature">>}, pass};
            false -> {Base, unknown}
        end
    end.
curve_info({namedCurve, {1,2,840,10045,3,1,7}}) -> {<<"secp256r1">>, 256};
curve_info({namedCurve, {1,3,132,0,34}}) -> {<<"secp384r1">>, 384};
curve_info({namedCurve, {1,3,132,0,35}}) -> {<<"secp521r1">>, 521};
curve_info({namedCurve, {1,3,132,0,10}}) -> {<<"secp256k1">>, 256};
curve_info({namedCurve, {1,3,132,0,33}}) -> {<<"secp224r1">>, 224};
curve_info({namedCurve, {1,2,840,10045,3,1,1}}) -> {<<"secp192r1">>, 192};
curve_info(_) -> unknown.
integer_bits(N) when is_integer(N), N > 0 -> integer_bits(N, 0).
integer_bits(0, Acc) -> Acc;
integer_bits(N, Acc) -> integer_bits(N bsr 1, Acc + 1).

-spec signature_strength(tuple()) -> {pass | fail | unknown, binary() | null}.
signature_strength(Sig) ->
    OID = algorithm_oid(Sig),
    case OID of
        {1,2,840,113549,1,1,10} -> pss_strength(element(3, Sig));
        {1,3,101,112} -> {pass, null};
        {1,3,101,113} -> {pass, null};
        _ -> case pq_oid(OID) of
            true -> {pass, null};
            false -> digest_strength(signature_digest(OID))
        end
    end.
pss_strength(Params) when is_tuple(Params), tuple_size(Params) =:= 5,
                          element(1, Params) =:= 'RSASSA-PSS-params' ->
    Hash = pss_hash(element(2, Params)),
    MGF = element(3, Params), Salt = element(4, Params), Trailer = element(5, Params),
    MGFHash = case MGF of
        asn1_DEFAULT -> sha1;
        T when is_tuple(T), tuple_size(T) >= 3 ->
            case algorithm_oid(T) of
                {1,2,840,113549,1,1,8} -> pss_hash(element(3, T));
                _ -> unknown
            end;
        _ -> unknown
    end,
    case {digest_strength(Hash), digest_strength(MGFHash)} of
        {{fail, D}, _} -> {fail, D};
        {_, {fail, D}} -> {fail, D};
        {{pass, D}, {pass, _}} when Hash =:= MGFHash, is_integer(Salt), Salt >= 32,
                                  (Trailer =:= 1 orelse Trailer =:= asn1_DEFAULT) -> {pass, D};
        _ -> {unknown, null}
    end;
pss_strength(_) -> {unknown, null}.
pss_hash(asn1_DEFAULT) -> sha1;
pss_hash(Bin) when is_binary(Bin) ->
    try pss_hash(public_key:der_decode('HashAlgorithm', Bin)) catch _:_ -> unknown end;
pss_hash(T) when is_tuple(T), tuple_size(T) >= 2 ->
    case algorithm_oid(T) of
        {1,3,14,3,2,26} -> sha1;
        {2,16,840,1,101,3,4,2,1} -> sha256;
        {2,16,840,1,101,3,4,2,2} -> sha384;
        {2,16,840,1,101,3,4,2,3} -> sha512;
        _ -> unknown
    end;
pss_hash(_) -> unknown.
signature_digest({1,2,840,113549,1,1,4}) -> md5;
signature_digest({1,2,840,113549,1,1,5}) -> sha1;
signature_digest({1,2,840,113549,1,1,11}) -> sha256;
signature_digest({1,2,840,113549,1,1,12}) -> sha384;
signature_digest({1,2,840,113549,1,1,13}) -> sha512;
signature_digest({1,2,840,113549,1,1,14}) -> sha224;
signature_digest({1,2,840,10045,4,1}) -> sha1;
signature_digest({1,2,840,10045,4,3,1}) -> sha224;
signature_digest({1,2,840,10045,4,3,2}) -> sha256;
signature_digest({1,2,840,10045,4,3,3}) -> sha384;
signature_digest({1,2,840,10045,4,3,4}) -> sha512;
signature_digest({1,2,840,10040,4,3}) -> sha1;
signature_digest({2,16,840,1,101,3,4,3,2}) -> sha256;
signature_digest(_) -> unknown.
digest_strength(unknown) -> {unknown, null};
digest_strength(D) when D =:= md5; D =:= sha1; D =:= sha224 -> {fail, atom_to_binary(D, utf8)};
digest_strength(D) -> {pass, atom_to_binary(D, utf8)}.
algorithm_oid(T) when is_tuple(T), tuple_size(T) >= 2 -> element(2, T).
pq_oid({2,16,840,1,101,3,4,3,N}) when N >= 17, N =< 31 -> true;
pq_oid(_) -> false.
key_pq_status(#{<<"kind">> := <<"standardized_PQ_signature">>}) -> pass;
key_pq_status(#{<<"kind">> := <<"unknown">>}) -> unknown;
key_pq_status(_) -> fail.

%% X.509 time forms, strict seconds + UTC. No silently guessed time zones.
timestamp({utcTime, Text}) ->
    B = iolist_to_binary(Text),
    match = re:run(B, <<"^[0-9]{12}Z$">>, [{capture, none}]),
    <<YY:2/binary, Rest/binary>> = B, Y = binary_to_integer(YY),
    timestamp({generalTime, <<(integer_to_binary(case Y < 50 of true -> 2000 + Y; false -> 1900 + Y end))/binary,
                              Rest/binary>>});
timestamp({generalTime, Text}) ->
    match = re:run(iolist_to_binary(Text), <<"^[0-9]{14}Z$">>, [{capture, none}]),
    <<Y0:4/binary, M0:2/binary, D0:2/binary, H0:2/binary, I0:2/binary, S0:2/binary, "Z">> = iolist_to_binary(Text),
    [Y,M,D,H,I,S] = [binary_to_integer(V) || V <- [Y0,M0,D0,H0,I0,S0]],
    true = calendar:valid_date({Y,M,D}),
    true = H < 24 andalso I < 60 andalso S < 60,
    calendar:datetime_to_gregorian_seconds({{Y,M,D},{H,I,S}}) - 62167219200.
iso(Seconds) -> list_to_binary(calendar:system_time_to_rfc3339(Seconds, [{unit, second}, {offset, "Z"}])).

tls_features(absent) -> [];
tls_features(L) when is_list(L) ->
    true = lists:all(fun(N) -> is_integer(N) andalso N >= 0 end, L), L;
tls_features(B) when is_binary(B) ->
    {16#30, Body, <<>>} = tlv(B),
    feature_integers(Body, []).
feature_integers(<<>>, Acc) -> Acc;
feature_integers(B, Acc) ->
    {2, V, Rest} = tlv(B), true = byte_size(V) > 0 andalso byte_size(V) =< 4,
    feature_integers(Rest, [binary:decode_unsigned(V) | Acc]).

sct_count(absent) -> 0;
sct_count(B) when is_binary(B) ->
    %% Extension's extnValue contains a DER OCTET STRING wrapping the TLS list.
    try
        {4, List, <<>>} = tlv(B), <<Size:16, Body:Size/binary>> = List,
        sct_entries(Body, 0)
    catch _:_ -> null end;
sct_count(_) -> null.
sct_entries(<<>>, Count) -> Count;
sct_entries(<<Size:16, _:Size/binary, Rest/binary>>, Count) when Size > 0, Count < 256 ->
    sct_entries(Rest, Count + 1).
tlv(<<Tag, Len, Rest/binary>>) when Len < 128 ->
    <<Body:Len/binary, Tail/binary>> = Rest, {Tag, Body, Tail};
tlv(<<Tag, N, Rest/binary>>) when N >= 129, N =< 132 ->
    Bytes = N band 127, <<LenBin:Bytes/binary, R/binary>> = Rest,
    Len = binary:decode_unsigned(LenBin), true = Len >= 128 andalso Len =< 65536,
    <<Body:Len/binary, Tail/binary>> = R, {Tag, Body, Tail}.
oid(O) -> iolist_to_binary(lists:join($., [integer_to_list(N) || N <- tuple_to_list(O)])).
bool(true) -> pass;
bool(false) -> fail.
c(Status, Severity, Detail, Evidence) -> damage_tls_report:check(Status, Severity, configuration, Detail, Evidence).
pq_check(Status, Detail, Evidence) -> damage_tls_report:check(Status, info, pqc_readiness, Detail, Evidence).
