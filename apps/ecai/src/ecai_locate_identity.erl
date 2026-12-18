%% Optional full-node adapter. The content point is a public index identifier.
%% Authenticity of a supplied digest or the provenance of a run is a separate question.
-module(ecai_locate_identity).
-license("Apache-2.0").
-export([from_sha256/1, resolve/1, resolve/2]).

-define(DOMAIN, <<"ECAI-LOCATE:CONTENT-SHA256:V1">>).

-spec from_sha256(binary()) -> {ok, map()} | {error, atom()}.
from_sha256(Hex) when is_binary(Hex), byte_size(Hex) =:= 64 ->
    try
        Sha = binary:decode_hex(Hex),
        case ecai:hash_to_curve(?DOMAIN, Sha) of
            {X, Y, Counter} when byte_size(X) =:= 32, byte_size(Y) =:= 32 ->
                {ok, #{<<"domain">> => ?DOMAIN, <<"sha256">> => hex(Sha),
                       <<"x_le">> => hex(X), <<"y_le">> => hex(Y), <<"counter">> => Counter}};
            {error, Reason} -> {error, Reason}
        end
    catch
        error:badarg -> {error, invalid_sha256};
        error:undef -> {error, ecai_nif_unavailable};
        error:nif_library_not_loaded -> {error, ecai_nif_unavailable}
    end;
from_sha256(_) -> {error, invalid_sha256}.

%% Accept precisely the canonical identity returned by elocate --json --identity.
%% Check the binding via the native module before looking up candidate paths.
resolve(Identity) -> resolve(Identity, #{}).
resolve(#{<<"sha256">> := Hex} = Identity, Options) ->
    case from_sha256(Hex) of
        {ok, Identity} -> ecai_locate:sha256(Hex, Options);
        {ok, _} -> {error, identity_mismatch};
        Error -> Error
    end;
resolve(_, _) -> {error, invalid_identity}.

hex(Bytes) -> binary:encode_hex(Bytes, lowercase).
