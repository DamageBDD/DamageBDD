%% Only scheduling preferences belong here. The private SQLite catalogue
%% remains authoritative for roots and their per-directory hashing policy.
-module(erm_locate_schedule).
-include_lib("kernel/include/file.hrl").
-export([defaults/0, load/0, save/1, path/0]).

defaults() -> #{enabled => true, interval => 300, rescan_at => <<>>}.

path() ->
    %% The installed user VM can have an ephemeral -home for its cookie.
    Home = case {os:getenv("ERM_USER_SERVICE"), os:getenv("ERM_USER_DESKTOP_HOME")} of
        {"1", [$/ | _] = Desktop} -> Desktop;
        _ -> os:getenv("HOME", "")
    end,
    Base = case os:getenv("XDG_CONFIG_HOME") of
        [$/ | _] = Config -> Config;
        _ -> filename:join(Home, ".config")
    end,
    filename:join([Base, "erm", "locate.json"]).

valid(#{enabled := On, interval := N, rescan_at := Clock} = C)
  when map_size(C) =:= 3, is_boolean(On), is_integer(N), N >= 1, N =< 86400 ->
    case Clock of
        <<>> -> true;
        <<A, B, $:, D, E>> when A >= $0, A =< $2, B >= $0, B =< $9,
                                  D >= $0, D =< $5, E >= $0, E =< $9 ->
            A < $2 orelse B =< $3;
        _ -> false
    end;
valid(_) -> false.

load() ->
    P = path(),
    case file:read_link_info(P) of
        {error, enoent} -> {ok, defaults()};
        {ok, #file_info{type = regular, size = N}} when N =< 4096 ->
            try
                {ok, Bytes} = file:read_file(P),
                #{<<"enabled">> := On, <<"interval">> := Seconds,
                  <<"rescan_at">> := Daily} = M = json:decode(Bytes),
                3 = map_size(M),
                C = #{enabled => On, interval => Seconds, rescan_at => Daily},
                true = valid(C),
                {ok, C}
            catch error:_ -> {error, invalid_schedule} end;
        _ -> {error, unreadable_schedule}
    end.

save(Config) ->
    case valid(Config) of
        false -> {error, invalid_schedule};
        true ->
            P = path(),
            case file:read_link_info(P) of
                {error, enoent} -> publish(P, Config);
                {ok, #file_info{type = regular}} -> publish(P, Config);
                _ -> {error, unsafe_schedule_path}
            end
    end.

publish(P, Config) ->
    Tmp = P ++ "." ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(10))),
    try
        absolute = filename:pathtype(P),
        ok = filelib:ensure_dir(P),
        {ok, F} = file:open(Tmp, [exclusive, write, raw, binary]),
        try
            try
                ok = file:change_mode(Tmp, 8#600),
                ok = file:write(F, [json:encode(Config), <<"\n">>]),
                ok = file:sync(F)
            after file:close(F) end,
            ok = file:rename(Tmp, P)
        after file:delete(Tmp) end
    catch error:_ -> {error, schedule_write_failed} end.
