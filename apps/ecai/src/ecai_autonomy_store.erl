%% Small persistence helpers for the trusted maintenance authority.
%% The directory MUST be outside the candidate builder's write permissions.
-module(ecai_autonomy_store).
-include_lib("kernel/include/file.hrl").
-export([root/1, safe/1, encode/1, digest/1, hex/1, read/2, write/2, private_file/1]).

root(Opts) ->
    case maps:get(state_root, Opts, application:get_env(ecai, autonomy_state_root, undefined)) of
        undefined ->
            case ecai_code_paths:state_root() of
                {ok, Base} -> ensure_root(filename:join(Base, "autonomy"));
                Error -> Error
            end;
        Path when is_binary(Path); is_list(Path) -> ensure_root(Path);
        _ -> {error, invalid_autonomy_state_root}
    end.

ensure_root(Path0) ->
    Path = case is_binary(Path0) of true -> binary_to_list(Path0); false -> Path0 end,
    case filename:pathtype(Path) of
        absolute ->
            case filelib:ensure_dir(filename:join(Path, ".keep")) of
                ok ->
                    case file:read_link_info(Path) of
                        {ok, #file_info{type = directory}} ->
                            case file:change_mode(Path, 8#700) of
                                ok -> {ok, Path};
                                Error -> Error
                            end;
                        _ -> {error, unsafe_autonomy_state_root}
                    end;
                Error -> Error
            end;
        _ -> {error, autonomy_state_root_must_be_absolute}
    end.

%% No executable terms, references, floats, ports or process identities.
safe(Term) -> safe(Term, 0).
safe(_, Depth) when Depth > 24 -> false;
safe(Term, _) when is_binary(Term) -> byte_size(Term) =< 1048576;
safe(Term, _) when is_integer(Term) -> abs(Term) < (1 bsl 128);
safe(Term, _) when is_atom(Term) -> true;
safe(Term, Depth) when is_list(Term) ->
    length_bounded(Term, 10000) andalso lists:all(fun(V) -> safe(V, Depth + 1) end, Term);
safe(Term, Depth) when is_map(Term), map_size(Term) =< 100000 ->
    lists:all(fun({K,V}) -> (is_atom(K) orelse is_binary(K) orelse is_integer(K))
        andalso safe(K, Depth + 1) andalso safe(V, Depth + 1) end, maps:to_list(Term));
safe(_, _) -> false.

length_bounded([], _) -> true;
length_bounded([_|Tail], N) when N > 0 -> length_bounded(Tail, N - 1);
length_bounded(_, _) -> false.

encode(Term) -> term_to_binary(Term, [deterministic, {minor_version, 2}]).
digest(Term) -> hex(crypto:hash(sha256, encode(Term))).
hex(Bin) -> iolist_to_binary([io_lib:format("~2.16.0b",[Byte]) || <<Byte>> <= Bin]).

private_file(Path) ->
    case file:read_link_info(Path) of
        {error, enoent} -> ok;
        {ok, #file_info{type = regular, mode = Mode}} when Mode band 8#077 =:= 0 -> ok;
        _ -> {error, unsafe_authority_file}
    end.

read(Path, Default) ->
    case private_file(Path) of
        ok ->
            case file:read_file(Path) of
                {error, enoent} -> {ok, Default};
                {ok, <<"ECAIA1", Hash:32/binary, Payload/binary>>} when byte_size(Payload) =< 67108864 ->
                    try
                        Hash = crypto:hash(sha256, Payload),
                        Value = binary_to_term(Payload, [safe]),
                        true = safe(Value),
                        {ok, Value}
                    catch _:_ -> {error, corrupt_authority_state} end;
                {ok, _} -> {error, corrupt_authority_state};
                Error -> Error
            end;
        Error -> Error
    end.

%% A complete, checksummed snapshot is synced before atomic rename. A failed
%% write is never reported as authorization. The containing filesystem must
%% provide durable atomic rename; use a local journaled filesystem, not NFS.
write(Path, Value) ->
    case safe(Value) andalso private_file(Path) =:= ok of
        true ->
            Payload = encode(Value),
            Hash = crypto:hash(sha256, Payload),
            Temp = Path ++ ".tmp." ++ binary_to_list(hex(crypto:strong_rand_bytes(12))),
            case file:open(Temp, [write, binary, raw, exclusive]) of
                {ok, Io} ->
                    Result = case file:change_mode(Temp, 8#600) of
                        ok -> case file:write(Io, <<"ECAIA1", Hash/binary, Payload/binary>>) of
                            ok -> file:sync(Io);
                            Error1 -> Error1
                        end;
                        Error2 -> Error2
                    end,
                    Close = file:close(Io),
                    case {Result, Close} of
                        {ok, ok} ->
                            case file:rename(Temp, Path) of
                                ok -> ok;
                                Error3 -> _ = file:delete(Temp), Error3
                            end;
                        _ -> _ = file:delete(Temp), {error, authority_write_failed}
                    end;
                Error -> Error
            end;
        false -> {error, invalid_authority_state}
    end.
