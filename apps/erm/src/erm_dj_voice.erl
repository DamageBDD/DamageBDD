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
        with_directory(O, fun(Dir) ->
            case record(O, Notify, maps:get(mic_level_fun, Input, undefined)) of
                {ok, PCM} ->
                    check_cancel(),
                    case has_audio(PCM) of
                        false -> {error, no_speech_audio};
                        true ->
                            Wav = filename:join(Dir, "request.wav"),
                            ok = private_write(Wav, [wav_header(byte_size(PCM)), PCM]),
                            Notify(transcribing),
                            transcribe(Wav, Dir, O)
                    end;
                Error -> Error
            end
        end)
    catch
        throw:cancelled -> {error, cancelled};
        error:{badmatch, {error, Reason}} -> {error, Reason};
        Class:Reason -> {error, {voice_request_failed, Class, Reason}}
    end;
capture(_, _) -> {error, invalid_voice_options}.

%% The operator's explicit DJ voice settings win over the shared local model.
%% No downloads, remote transcription or microphone access occur here.
configuration(Input) ->
    try
        Trigger = as_map(application:get_env(erm, whisper_trigger, #{})),
        Native = maps:merge(as_map(maps:get(native, Trigger, #{})), native_settings()),
        Notes = as_map(application:get_env(erm, voice_notes, #{})),
        Shared = #{arecord => maps:get(arecord, Native, executable("arecord", "/usr/bin/arecord")),
            input_device => maps:get(device, Native, "default"),
            whisper_cli => executable("whisper-cli", "/opt/whisper.cpp/build/bin/whisper-cli"),
            whisper_model => maps:get(whisper_model, Native, ""),
            language => maps:get(language, Native, "auto"),
            recording_ms => 8000, transcription_timeout_ms => 30000,
            temporary_directory => filename:basedir(user_cache, "erm/dj-voice")},
        Keys = [arecord, input_device, whisper_cli, whisper_model, language,
                recording_ms, transcription_timeout_ms, temporary_directory],
        Overrides = maps:merge(maps:with(Keys, Input), as_map(maps:get(voice, Input, #{}))),
        O0 = maps:merge(maps:merge(Shared,
            maps:with([whisper_cli, whisper_model, language], Notes)), Overrides),
        O1 = lists:foldl(fun(K, Acc) -> Acc#{K => text(maps:get(K, Acc))} end, O0,
            [arecord, input_device, whisper_cli, language, temporary_directory]),
        O = O1#{whisper_model => unicode:characters_to_list(maps:get(whisper_model, O1))},
        Ms = maps:get(recording_ms, O), Timeout = maps:get(transcription_timeout_ms, O),
        true = is_integer(Ms) andalso Ms >= 2000 andalso Ms =< 15000,
        true = is_integer(Timeout) andalso Timeout >= 1000 andalso Timeout =< 120000,
        case {regular_executable(maps:get(arecord, O)),
              regular_executable(maps:get(whisper_cli, O)),
              filelib:is_regular(maps:get(whisper_model, O))} of
            {false, _, _} -> {error, configure_arecord};
            {_, false, _} -> {error, configure_local_whisper_cli_and_model};
            {_, _, false} -> {error, configure_local_whisper_cli_and_model};
            {true, true, true} -> {ok, O}
        end
    catch _:_ -> {error, invalid_voice_configuration} end.

record(O, Notify, Meter) ->
    check_cancel(),
    Seconds = (maps:get(recording_ms, O) + 999) div 1000,
    Args = ["-q", "-D", maps:get(input_device, O), "-t", "raw",
            "-f", "S16_LE", "-r", "16000", "-c", "1", "-d", integer_to_list(Seconds)],
    Port = open_port({spawn_executable, filename:absname(maps:get(arecord, O))},
        [binary, exit_status, use_stdio, {args, Args}]),
    try
        Notify(listening),
        Now = now_ms(),
        capture_wait(Port, Now + Seconds * 1000 + 3000, Seconds * 32000, <<>>, Meter, Now)
    after close_port(Port) end.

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

transcribe(Wav, Dir, O) ->
    check_cancel(),
    Prefix = filename:join(Dir, "transcript"),
    Args = ["-m", filename:absname(maps:get(whisper_model, O)), "-f", Wav,
            "-otxt", "-of", Prefix, "-l", maps:get(language, O), "-t", "4", "-nt"],
    Port = open_port({spawn_executable, filename:absname(maps:get(whisper_cli, O))},
        [binary, exit_status, use_stdio, stderr_to_stdout, {args, Args}]),
    try
        case transcription_wait(Port, now_ms() + maps:get(transcription_timeout_ms, O), 0) of
            ok -> read_transcript(Prefix ++ ".txt");
            Error -> Error
        end
    after close_port(Port) end.

transcription_wait(Port, Deadline, Bytes) ->
    Remaining = max(0, Deadline - now_ms()),
    receive
        cancel -> {error, cancelled};
        {cancel, _} -> {error, cancelled};
        {Port, {data, B}} when Bytes + byte_size(B) =< 1048576 ->
            transcription_wait(Port, Deadline, Bytes + byte_size(B));
        {Port, {data, _}} -> {error, transcriber_output_limit};
        {Port, {exit_status, 0}} -> ok;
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

%% A separate owner also removes this one private directory if the caller is
%% killed during capture/inference. Normal cancellation closes its port first.
with_directory(O, Fun) ->
    Parent = self(), Ref = make_ref(),
    {Guardian, Mon} = spawn_monitor(fun() -> directory_owner(Parent, Ref, O) end),
    receive
        {Ref, {ok, Dir}} ->
            try Fun(Dir)
            after
                Guardian ! {done, Ref},
                receive {'DOWN', Mon, process, Guardian, _} -> ok after 1000 ->
                    erlang:demonitor(Mon, [flush]) end
            end;
        {Ref, Error} ->
            erlang:demonitor(Mon, [flush]), Error;
        {'DOWN', Mon, process, Guardian, Reason} -> {error, {temporary_audio_directory, Reason}}
    end.

directory_owner(Parent, Ref, O) ->
    Mon = erlang:monitor(process, Parent),
    case make_directory(maps:get(temporary_directory, O)) of
        {ok, Dir} ->
            Parent ! {Ref, {ok, Dir}},
            receive
                {done, Ref} -> ok;
                {'DOWN', Mon, process, Parent, _} -> ok
            end,
            _ = file:del_dir_r(Dir),
            erlang:demonitor(Mon, [flush]);
        Error -> Parent ! {Ref, Error}, erlang:demonitor(Mon, [flush])
    end.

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
    %% Reject empty/silent input before Whisper can hallucinate a music request.
    lists:any(fun(X) -> abs(X) > 32 end, [X || <<X:16/little-signed>> <= B]);
has_audio(_) -> false.

wav_header(N) -> <<"RIFF", (36+N):32/little, "WAVEfmt ", 16:32/little,
    1:16/little, 1:16/little, 16000:32/little, 32000:32/little, 2:16/little,
    16:16/little, "data", N:32/little>>.
check_cancel() -> receive cancel -> throw(cancelled); {cancel, _} -> throw(cancelled) after 0 -> ok end.
close_port(P) -> try port_close(P) catch _:_ -> ok end.
now_ms() -> erlang:monotonic_time(millisecond).
as_map(M) when is_map(M) -> M;
as_map(L) when is_list(L) -> maps:from_list(L).
text(V) ->
    T = unicode:characters_to_list(V),
    true = is_list(T) andalso length(T) > 0 andalso length(T) =< 4096,
    true = not lists:member(0, T), T.
executable(Name, Fallback) -> case os:find_executable(Name) of false -> Fallback; Path -> Path end.
native_settings() ->
    case whereis(erm_native_voice) of
        undefined -> #{};
        _ ->
            try erm_native_voice:status() of
                Status when is_map(Status) ->
                    Paths = as_map(maps:get(model_paths, Status, #{})),
                    Device = maps:with([device], as_map(maps:get(speaker_settings, Status, #{}))),
                    maps:merge(Paths, maps:merge(Device, maps:with([arecord], Status)))
            catch _:_ -> #{} end
    end.
regular_executable(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, mode = Mode}} -> Mode band 8#111 =/= 0;
        _ -> false
    end.
