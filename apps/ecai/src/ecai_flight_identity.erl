%% ECAI indexing identity only: neither a signature nor an optimality proof.
-module(ecai_flight_identity).
-export([mode/0, key/2, digest/1, canonical/1]).

mode() ->
    try
        {X, Y, N} = ecai:hash_to_curve(<<"ECAI-FLIGHT-INDEX-V1">>, <<"probe">>),
        true = is_binary(X) andalso is_binary(Y) andalso is_integer(N),
        native_ecai
    catch _:_ -> sha256_fallback end.

key(Term, Mode) ->
    Bytes = canonical(Term),
    Digest = digest(Term),
    case Mode of
        native_ecai ->
            {X, Y, Counter} = ecai:hash_to_curve(<<"ECAI-FLIGHT-INDEX-V1">>, Bytes),
            %% Both coordinates and counter, length-delimited; retain digest as
            %% a collision guard and never recover source content from a point.
            PointKey = binary:encode_hex(crypto:hash(sha256,
                [<<(byte_size(X)):32>>, X, <<(byte_size(Y)):32>>, Y, <<Counter:32>>])),
            #{<<"mode">> => <<"native_ecai">>, <<"key">> => PointKey,
              <<"sha256">> => Digest, <<"x_le_hex">> => binary:encode_hex(X),
              <<"y_le_hex">> => binary:encode_hex(Y), <<"counter">> => Counter};
        sha256_fallback ->
            #{<<"mode">> => <<"sha256_fallback">>, <<"key">> => Digest,
              <<"sha256">> => Digest}
    end.

digest(Term) -> binary:encode_hex(crypto:hash(sha256,
    [<<"ECAI-FLIGHT-CANONICAL-V1",0>>, canonical(Term)])).

%% Portable canonical subset: UTF-8 strings, integers, booleans, null,
%% arrays and binary-key maps. No floats, atoms, arbitrary ETF or JSON ambiguity.
canonical(null) -> <<"n">>;
canonical(true) -> <<"t">>;
canonical(false) -> <<"f">>;
canonical(N) when is_integer(N) -> [<<"i">>, integer_to_binary(N), <<";">>];
canonical(B) when is_binary(B) -> [<<"s">>, integer_to_binary(byte_size(B)), <<":">>, B];
canonical(L) when is_list(L) -> [<<"[">>, [canonical(V) || V <- L], <<"]">>];
canonical(M) when is_map(M) ->
    Keys = lists:sort(maps:keys(M)),
    true = lists:all(fun is_binary/1, Keys),
    [<<"{">>, [[canonical(K), canonical(maps:get(K,M))] || K <- Keys], <<"}">>].
