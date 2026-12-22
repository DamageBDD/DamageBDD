%% Layout only. Never read application names or actions from preferences.
-module(erm_launcher_settings).
-include_lib("kernel/include/file.hrl").
-export([load/1, save/1]).
-export([progress/0, save_progress/1, stage/1, advance/1, cycle/1]).
-ifdef(TEST).
-export([progress/1, save_progress/2, load/2, save/2]).
-endif.

config_dir() -> filename:basedir(user_config, "erm").

%% Keep phone progress independent of the shared launcher preferences.
progress_path(Dir) -> filename:join(Dir, "phone-home.json").

progress() -> progress(config_dir()).

progress(Dir) ->
    try
        Path = progress_path(Dir),
        {ok, #file_info{type = regular, size = Size}} = file:read_link_info(Path),
        true = Size =< 4096,
        {ok, Data} = file:read_file(Path),
        #{<<"mode">> := Mode, <<"opens">> := N} = json:decode(Data),
        true = is_integer(N) andalso N >= 0 andalso N =< 20,
        {case Mode of
            <<"auto">> -> auto;
            <<"simple">> -> simple;
            <<"guided">> -> guided;
            <<"expert">> -> expert
        end, N}
    catch error:_ -> {auto, 0} end.

save_progress(P) -> save_progress(config_dir(), P).

save_progress(Dir, {Mode, N}) ->
    write_settings(progress_path(Dir), #{mode => Mode, opens => N}).

stage({auto, N}) when N < 5 -> simple;
stage({auto, N}) when N < 20 -> guided;
stage({auto, _}) -> expert;
stage({Mode, _}) -> Mode.

advance({auto, N}) -> {auto, min(20, N + 1)};
advance(Manual) -> Manual.

cycle({auto, N}) -> {simple, N};
cycle({simple, N}) -> {guided, N};
cycle({guided, N}) -> {expert, N};
cycle({expert, N}) -> {auto, N}.

path(Dir) -> filename:join(Dir, "launcher.json").

load(Mode) -> load(config_dir(), Mode).

load(Dir, Mode) ->
    Default = case Mode =:= desktop orelse os:getenv("ERM_LAYOUT_PROFILE") =:= "pinephone" of
        true -> #{view => icons, search => bottom};
        false -> #{view => list, search => top}
    end,
    try
        Path = path(Dir),
        {ok, #file_info{type = regular, size = N}} = file:read_link_info(Path),
        true = N =< 4096,
        {ok, Data} = file:read_file(Path),
        #{<<"view">> := V, <<"search">> := P} = json:decode(Data),
        #{view => case V of <<"icons">> -> icons; <<"list">> -> list end,
          search => case P of <<"top">> -> top; <<"bottom">> -> bottom end}
    catch error:_ -> Default end.

save(Prefs) -> save(config_dir(), Prefs).

save(Dir, #{view := V, search := P})
        when (V =:= icons orelse V =:= list), (P =:= top orelse P =:= bottom) ->
    write_settings(path(Dir), #{view => V, search => P}).

write_settings(Path, Data) ->
    case file:read_link_info(Path) of
        {error, enoent} -> publish(Path, Data);
        {ok, #file_info{type = regular}} -> publish(Path, Data);
        _ -> {error, unsafe_path}
    end.

publish(Path, Data) ->
    Temp = Path ++ "." ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))),
    try
        ok = filelib:ensure_dir(Path),
        {ok, F} = file:open(Temp, [write, raw, binary, exclusive]),
        try
            try
                ok = file:change_mode(Temp, 8#600),
                ok = file:write(F, [json:encode(Data), "\n"]),
                ok = file:sync(F)
            after ok = file:close(F) end,
            file:rename(Temp, Path)
        after file:delete(Temp) end
    catch error:{badmatch, {error, Reason}} -> {error, Reason} end.
