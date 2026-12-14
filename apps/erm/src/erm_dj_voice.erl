%% Explicit, bounded DJ requests. Capture uses the existing ALSA device and
%% local Whisper model settings, without enabling the ambient command stream.
%% Audio is temporary; neither voice notes nor training examples are created.
-module(erm_dj_voice).
-include_lib("kernel/include/file.hrl").
-export([capture/2, configuration/1]).

capture(Input, Notify) when is_map(Input), is_function(Notify, 1) ->
    try
        {ok, O} = configuration(Input),
        check_cancel(),
        with_directory(O, fun(Dir, Owner) ->
            case record(Owner, O, Notify, maps:get(mic_level_fun, Input, undefined)) of
                {ok, PCM} ->
                    check_cancel(),
                    case has_audio(PCM) of
                        false -> {error, no_speech_audio};
                        true ->
                            Wav = filename:join(Dir, "request.wav"),
                            ok = private_write(Wav, [wav_header(byte_size(PCM)), PCM]),
                            Notify(transcribing),
                            transcribe(Owner, Wav, Dir, O)
                    end;
                Error -> Error
            end
        end)
    catch
        throw:cancelled -> {error, cancelled};
        throw:{microphone, Why} -> {error, Why};
        throw:{tool_open, Kind, Why} -> {error, {tool_open, Kind, Why}};
        error:{badmatch, {error, Reason}} -> {error, Reason};
        Class:Reason -> {error, {voice_request_failed, Class, Reason}}
    end;
capture(_, _) -> {error, invalid_voice_options}.

%% Talk transcribes arbitrary requests with local Whisper, independently of
%% the listener selected for hands-free commands.
%% Checking availability never opens the microphone or enables wake listening.
configuration(Input) ->
    try
        Trigger = as_map(application:get_env(erm, whisper_trigger, #{})),
        Native = maps:merge(as_map(maps:get(native, Trigger, #{})), native_settings()),
        Notes = as_map(application:get_env(erm, voice_notes, #{})),
        Keys = [arecord, input_device, whisper_cli, whisper_model, language,
                recording_ms, transcription_timeout_ms, temporary_directory],
        Overrides = maps:merge(maps:with(Keys, Input), as_map(maps:get(voice, Input, #{}))),
        Defaults = #{arecord => maps:get(arecord, Native, "arecord"),
                     input_device => maps:get(device, Native, "default"),
                     language => maps:get(language, Trigger, maps:get(language, Native, "auto")),
                     recording_ms => 8000, transcription_timeout_ms => 30000,
                     temporary_directory => filename:basedir(user_cache, "erm/dj-voice")},
        Options = maps:merge(maps:merge(Defaults, maps:with([language], Notes)), Overrides),
        Ms = maps:get(recording_ms, Options), Timeout = maps:get(transcription_timeout_ms, Options),
        true = is_integer(Ms) andalso Ms >= 2000 andalso Ms =< 15000,
        true = is_integer(Timeout) andalso Timeout >= 1000 andalso Timeout =< 120000,
        O = lists:foldl(fun(K, Acc) -> Acc#{K => text(maps:get(K, Acc))} end, Options,
                        [arecord, input_device, language, temporary_directory]),
        Settings = case erm_voice_settings:get(maps:with([whisper_cli, whisper_model], Overrides)) of
            {ok, Effective} -> Effective;
            {error, ConfigError} -> throw({voice_configuration, ConfigError})
        end,
        {ok, Cli} = erm_voice_settings:resolve_cli(Settings),
        {ok, Model} = erm_voice_settings:resolve_model(Settings),
        case os:find_executable(maps:get(arecord, O)) of
            false -> {error, {recorder_not_found, maps:get(arecord, O)}};
            Recorder -> {ok, O#{arecord => filename:absname(Recorder), whisper_cli => Cli,
                                whisper_model => Model}}
        end
    catch
        throw:{voice_configuration,_}=Failure -> {error, Failure};
        error:{badmatch, {error, Why}} -> {error, Why};
        _:_ -> {error, invalid_voice_configuration}
    end.

record(Owner, O, Notify, Meter) ->
    check_cancel(),
    Seconds = (maps:get(recording_ms, O) + 999) div 1000,
    Args = ["-q", "-D", maps:get(input_device, O), "-t", "raw",
            "-f", "S16_LE", "-r", "16000", "-c", "1", "-d", integer_to_list(Seconds)],
    Port = open_tool(Owner, maps:get(arecord, O), Args, [], recorder),
    try
        Notify(listening),
        Now = now_ms(),
        capture_wait(Port, Now + Seconds * 1000 + 3000, Seconds * 32000, <<>>, Meter, Now)
    after Owner ! {release, Port} end.

capture_wait(Port, Deadline, Limit, Audio, Meter, NextLevel) ->
    Remaining = max(0, Deadline - now_ms()),
    receive
        cancel -> {error, cancelled};
        {cancel, _} -> {error, cancelled};
        {Port, {data, B}} when byte_size(Audio) + byte_size(B) =< Limit ->
            Samples = <<Audio/binary, B/binary>>,
            Next = report_level(Samples, Meter, NextLevel, now_ms()),
            capture_wait(Port, Deadline, Limit, Samples, Meter, Next);
        {Port, {data, _}} -> {error, capture_size_limit};
        {Port, {exit_status, 0}} -> {ok, Audio};
        {Port, {restore_error, Why}} -> {error, {wake_microphone_restore, Why}};
        {Port, {tool_exit, Why}} -> {error, {capture_exit, Why}};
        {Port, {exit_status, Code}} -> {error, {capture_exit, Code}}
    after Remaining -> {error, capture_timeout} end.

%% Meter the most recent 100 ms of complete mono S16_LE samples. Port writes
%% can split a sample; align the window to the beginning of the recording.
report_level(Audio, Meter, Next, Now)
  when is_function(Meter, 1), Now >= Next, byte_size(Audio) >= 2 ->
    End = byte_size(Audio) - byte_size(Audio) rem 2,
    Size = min(3200, End),
    Window = binary:part(Audio, End - Size, Size),
    Power = sum_squares(Window, 0) / ((Size div 2) * 32768 * 32768),
    %% RMS from -60 dBFS to full scale, normalized for the native control.
    Level = max(0.0, 1.0 + math:log10(max(Power, 1.0e-6)) / 6.0),
    Meter(Level),
    Now + 100;
report_level(_, _, Next, _) -> Next.

sum_squares(<<Sample:16/little-signed, Rest/binary>>, Sum) ->
    sum_squares(Rest, Sum + Sample * Sample);
sum_squares(<<>>, Sum) -> Sum.

transcribe(Owner, Wav, Dir, O) ->
    check_cancel(),
    Prefix = filename:join(Dir, "transcript"),
    Args = ["-m", filename:absname(maps:get(whisper_model, O)), "-f", Wav,
            "-otxt", "-of", Prefix, "-l", maps:get(language, O), "-t", "4", "-nt"],
    Port = open_tool(Owner, maps:get(whisper_cli, O), Args, [stderr_to_stdout], transcriber),
    try
        case transcription_wait(Port, now_ms() + maps:get(transcription_timeout_ms, O), 0) of
            ok -> read_transcript(Prefix ++ ".txt");
            Error -> Error
        end
    after Owner ! {release, Port} end.

transcription_wait(Port, Deadline, Bytes) ->
    Remaining = max(0, Deadline - now_ms()),
    receive
        cancel -> {error, cancelled};
        {cancel, _} -> {error, cancelled};
        {Port, {data, B}} when Bytes + byte_size(B) =< 1048576 ->
            transcription_wait(Port, Deadline, Bytes + byte_size(B));
        {Port, {data, _}} -> {error, transcriber_output_limit};
        {Port, {exit_status, 0}} -> ok;
        {Port, {tool_exit, Why}} -> {error, {transcriber_exit, Why}};
        {Port, {exit_status, Code}} -> {error, {transcriber_exit, Code}}
    after Remaining -> {error, transcription_timeout} end.

read_transcript(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, size = N}} when N =< 4096 ->
            case file:read_file(Path) of
                {ok, Raw} ->
                    case unicode:characters_to_binary(Raw) of
                        B when is_binary(B) ->
                            case string:trim(B) of
                                <<>> -> {error, empty_transcript};
                                Text -> {ok, Text}
                            end;
                        _ -> {error, invalid_transcript_utf8}
                    end;
                Error -> Error
            end;
        _ -> {error, missing_or_oversized_transcript}
    end.

%% The guardian owns both the private directory and the live OS port. It can
%% terminate a decoder which ignores stdin EOF even if the DJ worker is killed.
with_directory(O, Fun) ->
    Parent = self(), Ref = make_ref(),
    {Guardian, Mon} = spawn_monitor(fun() -> directory_owner(Parent, Ref, O) end),
    receive
        {Ref, {ok, Dir}} ->
            try Fun(Dir, Guardian)
            after
                Guardian ! {done, Ref},
                receive {'DOWN', Mon, process, Guardian, _} -> ok after 1000 ->
                    erlang:demonitor(Mon, [flush]) end
            end;
        {Ref, Error} ->
            erlang:demonitor(Mon, [flush]), Error;
        {'DOWN', Mon, process, Guardian, Reason} -> {error, {temporary_audio_directory, Reason}}
    end.

open_tool(Owner, Exe, Args, Flags, Kind) ->
    Ref = make_ref(),
    Owner ! {open, Ref, Kind, Exe, Flags ++ [binary, exit_status, use_stdio, {args, Args}]},
    receive
        {Ref, {ok, Port}} -> Port;
        {Ref, {microphone, Why}} -> throw({microphone, Why});
        {Ref, {error, Why}} -> throw({tool_open, Kind, Why});
        cancel -> throw(cancelled);
        {cancel, _} -> throw(cancelled)
    after 10000 -> throw({tool_open, Kind, timeout}) end.

directory_owner(Parent, Ref, O) ->
    process_flag(trap_exit, true),
    Mon = erlang:monitor(process, Parent),
    case make_directory(maps:get(temporary_directory, O)) of
        {ok, Dir} ->
            Parent ! {Ref, {ok, Dir}},
            try owner_loop(Parent, Mon, Ref)
            after _ = file:del_dir_r(Dir) end;
        Error -> Parent ! {Ref, Error}
    end.

owner_loop(Parent, Mon, Ref) ->
    receive
        {open, Call, Kind, Exe, Flags} ->
            case reserve(Kind) of
                {ok, Lease} ->
                    %% Keep cancellation and port lifetime inside the reservation.
                    %% Resume an interrupted wake listener before telling the
                    %% worker the recording finished or opening whisper-cli.
                    Result = try run_tool(Parent, Mon, Ref, Call, Exe, Flags)
                             catch Class:Why -> {open_error,{Class,Why}} end,
                    Resumed = release(Lease),
                    case Result of
                        done -> ok;
                        {open_error, OpenWhy} ->
                            Parent ! {Call, {error,OpenWhy}}, owner_loop(Parent,Mon,Ref);
                        {exit, Port, Event} ->
                            case Resumed of
                                ok -> Parent ! {Port,Event};
                                {error,Error} -> Parent ! {Port,{restore_error,Error}}
                            end,
                            owner_loop(Parent,Mon,Ref);
                        released -> owner_loop(Parent,Mon,Ref)
                    end;
                {error, Why} -> Parent ! {Call,{microphone,Why}}, owner_loop(Parent,Mon,Ref)
            end;
        {done, Ref} -> ok;
        {'DOWN', Mon, process, Parent, _} -> ok;
        _ -> owner_loop(Parent,Mon,Ref)
    end.

reserve(recorder) -> whisper_trigger_srv:reserve_microphone();
reserve(transcriber) -> {ok,none}.
release(none) -> ok;
release(Lease) -> whisper_trigger_srv:release_microphone(Lease).

run_tool(Parent, Mon, Ref, Call, Exe, Flags) ->
    %% The worker might have died while whisper-stream released the device.
    receive
        {done, Ref} -> done;
        {'DOWN', Mon, process, Parent, _} -> done
    after 0 ->
        Port = open_port({spawn_executable,Exe},Flags),
        Parent ! {Call,{ok,Port}},
        watch_tool(Parent,Mon,Ref,Port)
    end.

watch_tool(Parent, Mon, Ref, Port) ->
    receive
        {Port, {data, _}} = Chunk ->
            Parent ! Chunk, watch_tool(Parent,Mon,Ref,Port);
        {Port, {exit_status, _} = Status} -> {exit,Port,Status};
        {'EXIT', Port, Why} -> {exit,Port,{tool_exit,Why}};
        {release, Port} -> stop_tool(Port), released;
        {done, Ref} -> stop_tool(Port), done;
        {'DOWN', Mon, process, Parent, _} -> stop_tool(Port), done
    end.

stop_tool(Port) ->
    media_scan:terminate_owned_tool(Port),
    %% Wait until ALSA has been released before returning the microphone.
    receive
        {Port,{exit_status,_}} -> ok;
        {'EXIT',Port,_} -> ok
    after 500 -> ok end,
    try port_close(Port) catch error:badarg -> ok end.

make_directory(Base0) ->
    Base = filename:absname(Base0),
    case filelib:ensure_dir(filename:join(Base, "request")) of
        ok ->
            %% Randomness and exclusive mkdir prevent adopting another request.
            Suffix = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16))),
            Dir = filename:join(Base, "request-" ++ Suffix),
            case file:make_dir(Dir) of
                ok -> case file:change_mode(Dir, 8#700) of
                    ok -> {ok, Dir};
                    Error -> file:del_dir(Dir), Error
                end;
                Error -> Error
            end;
        Error -> Error
    end.

private_write(Path, Data) ->
    case file:open(Path, [write, exclusive, binary, raw]) of
        {ok, F} ->
            try
                case file:change_mode(Path, 8#600) of
                    ok -> file:write(F, Data);
                    Error -> Error
                end
            after file:close(F) end;
        Error -> Error
    end.

has_audio(B) when byte_size(B) >= 16000, byte_size(B) rem 2 =:= 0 ->
    %% Stop at the first audible sample instead of allocating a list for the recording.
    audible(B);
has_audio(_) -> false.

audible(<<X:16/little-signed, _/binary>>) when abs(X) > 32 -> true;
audible(<<_:16, Rest/binary>>) -> audible(Rest);
audible(<<>>) -> false.

wav_header(N) -> <<"RIFF", (36+N):32/little, "WAVEfmt ", 16:32/little,
    1:16/little, 1:16/little, 16000:32/little, 32000:32/little, 2:16/little,
    16:16/little, "data", N:32/little>>.
check_cancel() -> receive cancel -> throw(cancelled); {cancel, _} -> throw(cancelled) after 0 -> ok end.
now_ms() -> erlang:monotonic_time(millisecond).
as_map(M) when is_map(M) -> M;
as_map(L) when is_list(L) -> proplists:to_map(L).
text(V) ->
    T = unicode:characters_to_list(V),
    true = is_list(T) andalso length(T) > 0 andalso length(T) =< 4096,
    true = not lists:member(0, T), T.
native_settings() ->
    case whereis(erm_native_voice) of
        undefined -> #{};
        _ ->
            try erm_native_voice:status() of
                Status when is_map(Status) ->
                    Device = maps:with([device], as_map(maps:get(speaker_settings, Status, #{}))),
                    maps:merge(Device, maps:with([arecord], Status))
            catch _:_ -> #{} end
    end.
