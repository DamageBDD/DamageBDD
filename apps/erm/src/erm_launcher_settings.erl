%% Layout only. Never read application names or actions from preferences.
-module(erm_launcher_settings).
-include_lib("kernel/include/file.hrl").
-export([load/1, save/1]).

path() -> filename:join(filename:basedir(user_config, "erm"), "launcher.json").

load(Mode) ->
    Default = case Mode =:= desktop orelse os:getenv("ERM_LAYOUT_PROFILE") =:= "pinephone" of
        true -> #{view => icons, search => bottom};
        false -> #{view => list, search => top}
    end,
    try
        Path = path(),
        {ok, #file_info{type = regular, size = N}} = file:read_link_info(Path),
        true = N =< 4096,
        {ok, Data} = file:read_file(Path),
        #{<<"view">> := V, <<"search">> := P} = json:decode(Data),
        #{view => case V of <<"icons">> -> icons; <<"list">> -> list end,
          search => case P of <<"top">> -> top; <<"bottom">> -> bottom end}
    catch error:_ -> Default end.

save(#{view := V, search := P})
        when (V =:= icons orelse V =:= list), (P =:= top orelse P =:= bottom) ->
    Path = path(),
    case file:read_link_info(Path) of
        {error, enoent} -> publish(Path, V, P);
        {ok, #file_info{type = regular}} -> publish(Path, V, P);
        _ -> {error, unsafe_path}
    end.

publish(Path, View, Position) ->
    Temp = Path ++ "." ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    try
        ok = filelib:ensure_dir(Path),
        {ok, F} = file:open(Temp, [write, raw, binary, exclusive]),
        try
            try
                ok = file:change_mode(Temp, 8#600),
                ok = file:write(F, [json:encode(#{view => View, search => Position}), "\n"]),
                ok = file:sync(F)
            after ok = file:close(F) end,
            file:rename(Temp, Path)
        after file:delete(Temp) end
    catch error:{badmatch, {error, Reason}} -> {error, Reason} end.
