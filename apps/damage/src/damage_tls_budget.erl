%% Native filesystem admission: no flock executable, ports, NIF or shell.
%% Atomic mkdir serializes cooperating native runners sharing this LOCAL dir.
%% A stale mutex is NEVER stolen: inspect stopped workers before manual recovery.
-module(damage_tls_budget).
-license("Apache-2.0").
-include_lib("kernel/include/file.hrl").
-export([acquire/1, release/1, reserve/4, stamp_path/2]).

-spec acquire(file:filename()) -> {ok, map()} | {error, term()}.
acquire(Dir) ->
    try
        {ok, #file_info{type = directory, mode = Mode, uid = UID}} = file:read_link_info(Dir),
        true = (Mode band 8#077) =:= 0,
        true = parents_are_directories(Dir),
        %% A newly-created file carries this process's effective filesystem UID.
        %% This avoids an external `id` command or Linux-only /proc dependency.
        Nonce = hex(crypto:strong_rand_bytes(16)),
        Identity = filename:join(Dir, ".uid-" ++ binary_to_list(Nonce)),
        {ok, Fd} = file:open(Identity, [write, exclusive, binary, raw]),
        SameOwner = try
            {ok, #file_info{uid = EffectiveUID}} = file:read_file_info(Fd),
            EffectiveUID =:= UID
        after file:close(Fd), file:delete(Identity) end,
        true = SameOwner,
        Mutex = filename:join(Dir, "native-active.lock"),
        case file:make_dir(Mutex) of
            ok ->
                Token = filename:join(Mutex, "token"),
                case initialize_mutex(Mutex, Token, Nonce) of
                    ok -> {ok, #{dir => Dir, mutex => Mutex, token => Nonce, uid => UID}};
                    {error, _} ->
                        _ = file:delete(Token), _ = file:del_dir(Mutex),
                        {error, tls_mutex_initialization_failed}
                end;
            {error, eexist} -> {error, tls_assessment_busy_or_stale_lock};
            {error, _} -> {error, tls_mutex_unavailable}
        end
    catch _:_ -> {error, unsafe_or_missing_tls_lock_directory} end.

initialize_mutex(Mutex, Token, Nonce) ->
    case file:change_mode(Mutex, 8#700) of
        ok ->
            case file:open(Token, [write, exclusive, binary, raw]) of
                {ok, Fd} ->
                    try
                        ok = file:change_mode(Token, 8#600),
                        ok = file:write(Fd, Nonce), file:sync(Fd)
                    catch _:_ -> {error, token_write_failed}
                    after file:close(Fd) end;
                Error -> Error
            end;
        Error -> Error
    end.

-spec release(map()) -> ok | {error, atom()}.
release(#{mutex := Mutex, token := Nonce}) ->
    Token = filename:join(Mutex, "token"),
    case file:read_file(Token) of
        {ok, Nonce} ->
            case file:delete(Token) of
                ok -> file:del_dir(Mutex);
                _ -> {error, tls_mutex_release_failed}
            end;
        _ -> {error, tls_mutex_ownership_lost}
    end.

-spec reserve(map(), map(), inet:ip_address(), proplists:proplist()) -> ok | {error, term()}.
reserve(#{dir := Dir, uid := UID}, #{origin := Origin}, IP, Settings) ->
    Keys = [<<"origin:", Origin/binary>>, <<"ip:", (list_to_binary(inet:ntoa(IP)))/binary>>],
    Now = erlang:system_time(second),
    Cooldown = proplists:get_value(cooldown_seconds, Settings),
    try
        lists:foreach(fun(K) ->
            case read_stamp(stamp_path(Dir, K), UID) of
                absent -> ok;
                {ok, Previous} when Previous =< Now, Now - Previous >= Cooldown -> ok;
                {ok, _} -> throw(origin_or_ip_cooldown);
                {error, Why} -> throw(Why)
            end
        end, Keys),
        %% Both stamps are consumed and file:sync'ed BEFORE the first socket.
        %% Any partial write/error consumes budget and prevents a network scan.
        lists:foreach(fun(K) ->
            ok = write_stamp(stamp_path(Dir, K), UID, Now)
        end, Keys),
        ok
    catch
        throw:Why -> {error, Why};
        _:_ -> {error, tls_cooldown_write_failed}
    end.

stamp_path(Dir, Key) -> filename:join(Dir, binary_to_list(hex(crypto:hash(sha256, Key))) ++ ".stamp").

read_stamp(Path, UID) ->
    case file:read_link_info(Path) of
        {error, enoent} -> absent;
        {ok, #file_info{size = Size} = Info} when Size > 0, Size =< 128 ->
            case safe_info(Info, UID) of
                true ->
                    case file:open(Path, [read, binary, raw]) of
                        {ok, Fd} ->
                            try
                                ok = same_file(Fd, Info, UID),
                                {ok, Raw} = file:read(Fd, 129),
                                decode_stamp(Raw)
                            catch _:_ -> {error, invalid_tls_cooldown_state}
                            after file:close(Fd) end;
                        _ -> {error, tls_cooldown_read_failed}
                    end;
                false -> {error, unsafe_tls_cooldown_file}
            end;
        _ -> {error, invalid_tls_cooldown_state}
    end.

decode_stamp(<<"v2:", Rest/binary>>) ->
    case binary:split(string:trim(Rest), <<":">>, [global]) of
        [Seconds, Hash] ->
            case hex(crypto:hash(sha256, <<"damage-tls-budget-v2:", Seconds/binary>>)) of
                Hash -> positive_timestamp(Seconds);
                _ -> {error, invalid_tls_cooldown_checksum}
            end;
        _ -> {error, invalid_tls_cooldown_state}
    end;
decode_stamp(Raw) ->
    %% Migration: honor old Python timestamps without resetting the cooldown.
    %% Truncated/empty/native-corrupt records must never be treated as absent.
    case re:run(Raw, <<"^[0-9]{10,12}(?:\\.[0-9]{1,9})?$">>, [{capture, none}]) of
        match ->
            case binary:split(Raw, <<".">>) of
                [Whole] -> positive_timestamp(Whole);
                [Whole, Fraction] ->
                    {ok, N} = positive_timestamp(Whole),
                    %% Round upwards so migration never shortens a cooldown.
                    {ok, N + case binary_to_integer(Fraction) of 0 -> 0; _ -> 1 end}
            end;
        _ -> {error, invalid_tls_cooldown_state}
    end.

positive_timestamp(Bin) ->
    N = binary_to_integer(Bin),
    case N >= 0 of true -> {ok, N}; false -> {error, invalid_tls_cooldown_state} end.

write_stamp(Path, UID, Now) ->
    Open = case file:read_link_info(Path) of
        {error, enoent} -> file:open(Path, [read, write, exclusive, binary, raw]);
        {ok, Info} ->
            true = safe_info(Info, UID),
            {ok, Existing} = file:open(Path, [read, write, binary, raw]),
            try
                ok = same_file(Existing, Info, UID),
                {ok, Existing}
            catch _:_ ->
                file:close(Existing),
                {error, unsafe_tls_cooldown_file}
            end
    end,
    {ok, Fd} = Open,
    try
        ok = file:change_mode(Path, 8#600),
        {ok, Info2} = file:read_file_info(Fd),
        true = safe_info(Info2, UID),
        Seconds = integer_to_binary(Now),
        Hash = hex(crypto:hash(sha256, <<"damage-tls-budget-v2:", Seconds/binary>>)),
        {ok, 0} = file:position(Fd, bof),
        ok = file:write(Fd, <<"v2:", Seconds/binary, ":", Hash/binary, "\n">>),
        ok = file:truncate(Fd),
        ok = file:sync(Fd),
        {ok, 0} = file:position(Fd, bof),
        {ok, Written} = file:read(Fd, 129),
        {ok, Now} = decode_stamp(Written),
        ok
    after file:close(Fd) end.

safe_info(#file_info{type = regular, links = 1, uid = UID, mode = M}, UID) -> (M band 8#077) =:= 0;
safe_info(_, _) -> false.
same_file(Fd, #file_info{inode = Inode, major_device = Device}, UID) ->
    {ok, #file_info{inode = Inode, major_device = Device} = Info} = file:read_file_info(Fd),
    true = safe_info(Info, UID), ok.
parents_are_directories(Dir) ->
    case file:read_link_info(Dir) of
        {ok, #file_info{type = directory}} ->
            Parent = filename:dirname(Dir),
            Parent =:= Dir orelse parents_are_directories(Parent);
        _ -> false
    end.
hex(Bin) -> string:lowercase(binary:encode_hex(Bin)).
