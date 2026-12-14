%%%-------------------------------------------------------------------
%%% media_scan.erl — robust media discovery for MPV
%%%  - Expands ~/$HOME paths and converts local paths to absolute paths
%%%  - Recursively walks directories in deterministic order
%%%  - Accepts a broad MPV/ffmpeg extension set without probing every file
%%%  - Uses ffprobe for unknown extensions when available
%%%-------------------------------------------------------------------
-module(media_scan).

-include_lib("kernel/include/file.hrl").

-export([
    ensure_started/0,
    scan_and_index/1,
    discover/1,
    discover/2,
    is_media/1,
    probe/2,
    thumbnail/2,
    audio_window/2,
    terminate_owned_tool/1,
    normalize_path/1
]).

ensure_started() -> ok.

%% Add a directory as a persistent playlist source. Let playlist own source
%% tracking and persistence instead of discovering a batch and losing the root.
scan_and_index(Root0) ->
    Root = normalize_path(Root0),
    playlist:add_files(Root, true).

discover(Root) ->
    discover(Root, true).

discover(Root0, Recurse) when Recurse =:= true; Recurse =:= false ->
    Root = normalize_path(Root0),
    case path_kind(Root) of
        directory ->
            discover_dir(Root, Recurse);
        file ->
            case is_media(Root) of
                true -> [Root];
                false -> []
            end;
        other ->
            []
    end.

discover_dir(Dir, Recurse) ->
    discover_dir(Dir, Recurse, #{}).

discover_dir(Dir, Recurse, Ancestors) when map_size(Ancestors) < 256 ->
    %% Follow ordinary directory symlinks, but stop cycles by identifying the
    %% target directory. The depth bound also covers filesystems without stable
    %% inode numbers. Track ancestors, not all visited directories, so aliases
    %% remain usable and traversal order stays unchanged.
    case file:read_file_info(Dir) of
        {ok, #file_info{type = directory, major_device = Device,
                       minor_device = Minor, inode = Inode}} ->
            Key = case Inode of
                N when is_integer(N), N > 0 -> {Device, Minor, Inode};
                _ -> Dir
            end,
            case maps:is_key(Key, Ancestors) of
                true -> [];
                false -> discover_entries(Dir, Recurse, Ancestors#{Key => true})
            end;
        _ -> []
    end;
discover_dir(_Dir, _Recurse, _Ancestors) -> [].

discover_entries(Dir, Recurse, Ancestors) ->
    case file:list_dir(Dir) of
        {ok, Entries0} ->
            %% file:list_dir/1 order is filesystem-dependent. Stable sorting
            %% keeps initial playlist population deterministic.
            Entries = lists:sort(Entries0),
            Paths = [filename:join(Dir, Entry) || Entry <- Entries],
            lists:append([discover_entry(Path, Recurse, Ancestors) || Path <- Paths]);
        {error, _Reason} ->
            []
    end.

discover_entry(Path, Recurse, Ancestors) ->
    case path_kind(Path) of
        directory when Recurse =:= true ->
            discover_dir(Path, true, Ancestors);
        directory ->
            [];
        file ->
            case is_media(Path) of
                true -> [normalize_path(Path)];
                false -> []
            end;
        other ->
            []
    end.

%% ---------- Media checks ----------

is_media(Path0) ->
    Path = normalize_path(Path0),
    case is_image_ext(Path) of
        true ->
            false;
        false ->
            case has_known_ext(Path) of
                true ->
                    true;
                false ->
                    %% Avoid spawning ffprobe for every common media file. Probe only
                    %% unknown extensions so containers/codecs supported by MPV are not
                    %% silently omitted just because the extension list is incomplete.
                    case os:find_executable("ffprobe") of
                        false ->
                            false;
                        _ ->
                            case probe_kind(Path) of
                                audio -> true;
                                video -> true;
                                _ -> false
                            end
                    end
            end
    end.

probe_kind(Path) ->
    %% One bounded invocation covers every stream; uncommon extensions do not
    %% trigger separate audio and video processes.
    Args = ["-v", "quiet", "-protocol_whitelist", "file",
            "-show_entries", "stream=codec_type", "-of", "csv=p=0", "-i", Path],
    case probe(Args, 16384) of
        {ok, Output} ->
            Types = [string:trim(T) || T <- binary:split(Output, <<"\n">>, [global])],
            case {lists:member(<<"audio">>, Types), lists:member(<<"video">>, Types)} of
                {true, _} -> audio;
                {_, true} -> video;
                _ -> unknown
            end;
        {error, _} -> unknown
    end.

%% Shared with playlist metadata extraction. A separate port owner monitors its
%% caller so killing a scan cannot leave a hung ffprobe process behind. Closing
%% an Erlang port alone only closes its pipes; it does not terminate the child.
probe(Args, MaxBytes) when is_list(Args), is_integer(MaxBytes), MaxBytes > 0 ->
    media_tool("ffprobe", ffprobe_not_found, Args, MaxBytes, 2000).

%% Cover extraction uses the same bounded, cancellable port owner as metadata.
thumbnail(Args, MaxBytes) when is_list(Args), is_integer(MaxBytes), MaxBytes > 0 ->
    media_tool("ffmpeg", ffmpeg_not_found, Args, MaxBytes, 2000).

%% A bounded audio window may require an accurate seek before decoding.
audio_window(Args, MaxBytes) when is_list(Args), is_integer(MaxBytes), MaxBytes > 0 ->
    media_tool("ffmpeg", ffmpeg_not_found, Args, MaxBytes, 8000).

media_tool(Program, Missing, Args, MaxBytes, Timeout) ->
    Caller = self(), Ref = make_ref(),
    {Worker, Monitor} = spawn_monitor(fun() ->
        CallerMonitor = monitor(process, Caller),
        Result = run_probe(Program, Missing, Args, MaxBytes, CallerMonitor, Timeout),
        Caller ! {Ref, Result}
    end),
    receive
        {Ref, Result} -> demonitor(Monitor, [flush]), Result;
        {'DOWN', Monitor, process, Worker, _Reason} -> {error, probe_start_failed}
    end.

run_probe(Program, Missing, Args, MaxBytes, CallerMonitor, Timeout) ->
    case {os:find_executable(Program), os:find_executable("kill")} of
        {false, _} -> {error, Missing};
        {_, false} -> {error, probe_termination_unavailable};
        {Executable, Kill} ->
            try open_port({spawn_executable, Executable},
                          [binary, exit_status, stderr_to_stdout, use_stdio,
                           {args, Args}]) of
                Port ->
                    try
                        probe_output(Port, erlang:monotonic_time(millisecond) + Timeout,
                                     <<>>, MaxBytes, CallerMonitor, Kill)
                    after
                        try port_close(Port) catch error:badarg -> ok end
                    end
            catch _:_ -> {error, probe_start_failed} end
    end.

probe_output(Port, Deadline, Output, MaxBytes, CallerMonitor, Kill) ->
    Wait = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, Data}} when byte_size(Output) + byte_size(Data) =< MaxBytes ->
            probe_output(Port, Deadline, <<Output/binary, Data/binary>>,
                         MaxBytes, CallerMonitor, Kill);
        {Port, {data, _}} ->
            terminate_probe(Port, Kill), {error, output_limit};
        {Port, {exit_status, 0}} -> {ok, Output};
        {Port, {exit_status, Status}} -> {error, {exit_status, Status}};
        {'DOWN', CallerMonitor, process, _Pid, _Reason} ->
            terminate_probe(Port, Kill), {error, cancelled}
    after Wait ->
        terminate_probe(Port, Kill), {error, timeout}
    end.

%% Used by bounded local tools whose port owner also handles cancellation.
terminate_owned_tool(Port) when is_port(Port) ->
    case {erlang:port_info(Port, connected), os:find_executable("kill")} of
        {{connected, Owner}, Kill} when Owner =:= self(), is_list(Kill) ->
            terminate_probe(Port, Kill);
        _ -> ok
    end.

terminate_probe(Port, Kill) ->
    case erlang:port_info(Port, os_pid) of
        {os_pid, Pid} when is_integer(Pid), Pid > 0 ->
            %% Pid comes from the live owned port, never from a request or path.
            %% These FFmpeg commands run in a single process.
            try open_port({spawn_executable, Kill},
                          [binary, exit_status, stderr_to_stdout, use_stdio,
                           {args, ["-KILL", integer_to_list(Pid)]}]) of
                Killer ->
                    try await_termination(Killer, erlang:monotonic_time(millisecond) + 500)
                    after try port_close(Killer) catch error:badarg -> ok end end
            catch _:_ -> ok end;
        _ -> ok
    end.

await_termination(Port, Deadline) ->
    Wait = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {exit_status, _}} -> ok;
        {Port, {data, _}} -> await_termination(Port, Deadline)
    after Wait -> ok
    end.

%% ---------- Extension fallback ----------

has_known_ext(Path) ->
    Ext = string:lowercase(filename:extension(Path)),
    lists:member(Ext, known_exts()).

is_image_ext(Path) ->
    Ext = string:lowercase(filename:extension(Path)),
    lists:member(Ext, [
        ".jpg",
        ".jpeg",
        ".png",
        ".gif",
        ".webp",
        ".bmp",
        ".tif",
        ".tiff",
        ".heic",
        ".heif",
        ".avif",
        ".svg"
    ]).

known_exts() ->
    Audio = [
        ".mp3",
        ".flac",
        ".wav",
        ".ogg",
        ".oga",
        ".opus",
        ".m4a",
        ".aac",
        ".ac3",
        ".eac3",
        ".dts",
        ".aiff",
        ".aif",
        ".aifc",
        ".alac",
        ".ape",
        ".wv",
        ".tta",
        ".spx",
        ".mp2",
        ".mpga",
        ".mka",
        ".caf",
        ".snd",
        ".amr",
        ".mid",
        ".midi",
        ".pcm",
        ".wma"
    ],
    Video = [
        ".mp4",
        ".m4v",
        ".mkv",
        ".webm",
        ".avi",
        ".mov",
        ".qt",
        ".wmv",
        ".flv",
        ".ts",
        ".m2ts",
        ".mts",
        ".vob",
        ".ogv",
        ".3gp",
        ".3g2",
        ".mpeg",
        ".mpg",
        ".mpe",
        ".mpv",
        ".rmvb",
        ".divx",
        ".asf",
        ".f4v",
        ".h264",
        ".hevc",
        ".y4m"
    ],
    Audio ++ Video.

%% ---------- Path helpers ----------

normalize_path(Bin) when is_binary(Bin) ->
    normalize_path(unicode:characters_to_list(Bin));
normalize_path(Path0) when is_list(Path0) ->
    Path = lists:flatten(Path0),
    case has_uri_scheme(Path) of
        true ->
            Path;
        false ->
            filename:absname(expand_user_path(Path))
    end;
normalize_path(Value) when is_atom(Value) ->
    normalize_path(atom_to_list(Value)).

expand_user_path(Path) ->
    case Path of
        "~" ->
            home_dir();
        [$~, $/ | Rest] ->
            filename:join(home_dir(), Rest);
        "$HOME" ->
            home_dir();
        [$$, $H, $O, $M, $E, $/ | Rest] ->
            filename:join(home_dir(), Rest);
        "${HOME}" ->
            home_dir();
        [$$, ${, $H, $O, $M, $E, $}, $/ | Rest] ->
            filename:join(home_dir(), Rest);
        _ ->
            Path
    end.

home_dir() ->
    case os:getenv("HOME") of
        false -> ".";
        "" -> ".";
        Home -> Home
    end.

has_uri_scheme(Path) when is_list(Path) ->
    case string:find(Path, "://") of
        nomatch -> false;
        _ -> true
    end.

path_kind(Path) ->
    case filelib:is_dir(Path) of
        true ->
            directory;
        false ->
            case filelib:is_file(Path) of
                true -> file;
                false -> other
            end
    end.
