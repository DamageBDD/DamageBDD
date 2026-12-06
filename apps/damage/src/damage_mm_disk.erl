%% Apache-2.0. Checksummed, sync-before-rename local state. Never auto-reset corruption.
%% A persistent local disk is required. This is not multi-host consensus storage.
-module(damage_mm_disk).
-export([root/0, path/2, read/2, write/2]).
root() ->
    Root0 = case application:get_env(damage, mm_state_dir) of
        {ok, Dir} -> Dir;
        undefined ->
            Base = case code:ensure_loaded(damage_config) of
                {module, damage_config} -> damage_config:state_dir();
                _ -> filename:basedir(user_state, "damagebdd")
            end,
            filename:join(Base, "live-mm")
    end,
    unicode:characters_to_list(filename:absname(Root0)).
path(Symbol, Kind) ->
    S = damage_mm_math:symbol(Symbol),
    filename:join(root(), binary_to_list(S) ++ "." ++ atom_to_list(Kind)).
read(Path, Default) ->
    case file:read_file(Path) of
        {error, enoent} -> Default;
        {ok, B} when byte_size(B) =< 2097152 ->
            try
                {damage_mm_disk, 1, Digest, Payload} = binary_to_term(B, [safe]),
                Digest = crypto:hash(sha256, Payload),
                Value = binary_to_term(Payload, [safe]),
                true = is_map(Value), Value
            catch _:_ -> error(corrupt_market_maker_state) end;
        _ -> error(unreadable_market_maker_state)
    end.
write(Path0, Value) when is_map(Value) ->
    Path = unicode:characters_to_list(Path0),
    Payload = term_to_binary(Value, [deterministic]),
    Body = term_to_binary({damage_mm_disk, 1, crypto:hash(sha256, Payload), Payload}),
    true = byte_size(Body) =< 2097152,
    ok = filelib:ensure_dir(Path),
    Suffix = binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(8))),
    Temp = Path ++ "." ++ Suffix ++ ".tmp",
    {ok, F} = file:open(Temp, [write, binary, raw, exclusive]),
    try
        ok = file:change_mode(Temp, 8#600),
        ok = file:write(F, Body),
        ok = file:sync(F),
        ok = file:close(F),
        ok = file:rename(Temp, Path)
    after
        _ = file:close(F), _ = file:delete(Temp)
    end.
