-module(erm_dj_voice_tests).
-include_lib("eunit/include/eunit.hrl").

local_capture_and_cleanup_test() ->
    with_fixture(fun(O, Dir) ->
        Parent = self(),
        ?assertEqual({ok, <<"play ambient by Test Artist at 90 bpm">>},
            erm_dj_voice:capture(O, fun(P) -> Parent ! {phase, P} end)),
        ?assertEqual(listening, receive {phase, P1} -> P1 after 1000 -> timeout end),
        ?assertEqual(transcribing, receive {phase, P2} -> P2 after 1000 -> timeout end),
        ?assertEqual({ok, []}, file:list_dir(filename:join(Dir, "audio"))),
        {ok, Args} = file:read_file(filename:join(Dir, "args")),
        ?assertNotEqual(nomatch, binary:match(Args, <<"pipewire">>))
    end).

missing_model_never_opens_microphone_test() ->
    with_fixture(fun(O, Dir) ->
        ?assertEqual({error, configure_local_whisper_cli_and_model},
            erm_dj_voice:capture(O#{whisper_model => filename:join(Dir, "missing")}, fun(_) -> ok end)),
        ?assertEqual(false, filelib:is_file(filename:join(Dir, "args")))
    end).

silent_input_not_transcribed_test() ->
    with_fixture(fun(O, Dir) ->
        ok = file:write_file(filename:join(Dir, "silent"), <<>>),
        Meter = fun(Level) -> self() ! {silent_meter,Level} end,
        ?assertEqual({error, no_speech_audio}, erm_dj_voice:capture(O#{mic_level_fun => Meter}, fun(_) -> ok end)),
        receive {silent_meter,Level} -> ?assertEqual(0.0,Level) after 1000 -> error(no_silence_level) end,
        ?assertEqual(false, filelib:is_file(filename:join(Dir, "transcribed"))),
        ?assertEqual({ok, []}, file:list_dir(filename:join(Dir, "audio")))
    end).

meter_reads_aligned_pcm_test() ->
    with_fixture(fun(O, Dir) ->
        ok = file:write_file(filename:join(Dir,"odd_packet"), <<>>),
        Meter = fun(Level) -> self() ! {mic_meter,Level} end,
        ?assertMatch({ok,_}, erm_dj_voice:capture(O#{mic_level_fun => Meter}, fun(_) -> ok end)),
        Expected = 1.0 + 20.0 * math:log10(200 / 32768) / 60.0,
        receive {mic_meter,Level} -> ?assert(abs(Level-Expected) < 0.000001)
        after 1000 -> error(no_level) end
    end).

capture_cancel_removes_audio_test() ->
    with_fixture(fun(O, Dir) ->
        ok = file:write_file(filename:join(Dir, "wait_capture"), <<>>),
        Parent = self(),
        {Pid, Mon} = spawn_monitor(fun() ->
            R = erm_dj_voice:capture(O, fun(P) -> Parent ! {phase, P} end),
            Parent ! {result, R}
        end),
        receive {phase, listening} -> ok after 2000 -> error(capture_not_started) end,
        ?assertEqual(ok, await_file(filename:join(Dir, "args"), 100)),
        Pid ! cancel,
        ?assertEqual({error, cancelled}, receive {result, R} -> R after 2000 -> timeout end),
        receive {'DOWN', Mon, process, Pid, _} -> ok after 1000 -> error(worker_alive) end,
        ?assertEqual({ok, []}, file:list_dir(filename:join(Dir, "audio")))
    end).

transcription_cancel_removes_audio_test() ->
    with_fixture(fun(O, Dir) ->
        ok = file:write_file(filename:join(Dir, "wait_transcribe"), <<>>),
        Parent = self(),
        {Pid, Mon} = spawn_monitor(fun() ->
            R = erm_dj_voice:capture(O, fun(P) -> Parent ! {phase, P} end),
            Parent ! {result, R}
        end),
        receive {phase, transcribing} -> ok after 2000 -> error(transcriber_not_started) end,
        Pid ! cancel,
        ?assertEqual({error, cancelled}, receive {result, R} -> R after 2000 -> timeout end),
        receive {'DOWN', Mon, process, Pid, _} -> ok after 1000 -> error(worker_alive) end,
        ?assertEqual({ok, []}, file:list_dir(filename:join(Dir, "audio")))
    end).

killed_worker_guardian_cleans_audio_test() ->
    with_fixture(fun(O, Dir) ->
        ok = file:write_file(filename:join(Dir, "wait_transcribe"), <<>>),
        Parent = self(),
        {Pid, Mon} = spawn_monitor(fun() ->
            erm_dj_voice:capture(O, fun(P) -> Parent ! {phase, P} end)
        end),
        receive {phase, transcribing} -> ok after 2000 -> error(transcriber_not_started) end,
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, _} -> ok after 1000 -> error(worker_alive) end,
        ?assertEqual(ok, await_empty(filename:join(Dir, "audio"), 100))
    end).

oversized_transcript_rejected_test() ->
    with_fixture(fun(O, Dir) ->
        ok = file:write_file(filename:join(Dir, "oversize"), <<>>),
        ?assertEqual({error, missing_or_oversized_transcript},
            erm_dj_voice:capture(O, fun(_) -> ok end)),
        ?assertEqual({ok, []}, file:list_dir(filename:join(Dir, "audio")))
    end).

invalid_recording_limit_test() ->
    ?assertEqual({error, invalid_voice_configuration},
        erm_dj_voice:configuration(#{recording_ms => 999999})).

await_empty(_, 0) -> timeout;
await_empty(Dir, N) ->
    case file:list_dir(Dir) of
        {ok, []} -> ok;
        _ -> receive after 10 -> await_empty(Dir, N-1) end
    end.

await_file(_, 0) -> timeout;
await_file(Path, N) ->
    case filelib:is_regular(Path) of
        true -> ok;
        false -> receive after 10 -> await_file(Path, N-1) end
    end.

with_fixture(Fun) ->
    Dir = filename:join("/tmp", "erm-dj-voice-test-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok = file:make_dir(Dir),
    Capture = filename:join(Dir, "arecord"), Whisper = filename:join(Dir, "whisper-cli"),
    Model = filename:join(Dir, "model.bin"),
    ok = file:write_file(Capture, capture_script()), ok = file:change_mode(Capture, 8#700),
    ok = file:write_file(Whisper, whisper_script()), ok = file:change_mode(Whisper, 8#700),
    ok = file:write_file(Model, <<"fixture">>),
    O = #{arecord => Capture, whisper_cli => Whisper, whisper_model => Model,
        input_device => "pipewire", recording_ms => 2000,
        temporary_directory => filename:join(Dir, "audio")},
    try Fun(O, Dir) after file:del_dir_r(Dir) end.

capture_script() ->
    <<"#!/usr/bin/python3\n"
      "import os, sys, struct, select\n"
      "base=os.path.dirname(__file__)\n"
      "open(base+'/args','w').write(repr(sys.argv[1:]))\n"
      "if os.path.exists(base+'/wait_capture'): select.select([sys.stdin],[],[],5); sys.exit(0)\n"
      "sample=0 if os.path.exists(base+'/silent') else 200\n"
      "pcm=struct.pack('<h',sample)*16000\n"
      "if os.path.exists(base+'/odd_packet'):\n"
      " os.write(1,pcm[:1]); select.select([],[],[],0.03); pcm=pcm[1:]\n"
      "sys.stdout.buffer.write(pcm)\n">>.

whisper_script() ->
    <<"#!/usr/bin/python3\n"
      "import os, sys, select\n"
      "base=os.path.dirname(__file__)\n"
      "if os.path.exists(base+'/wait_transcribe'): select.select([sys.stdin],[],[],5); sys.exit(0)\n"
      "open(base+'/transcribed','w').write('yes')\n"
      "out=sys.argv[sys.argv.index('-of')+1]+'.txt'\n"
      "text='x'*4097 if os.path.exists(base+'/oversize') else 'play ambient by Test Artist at 90 bpm\\n'\n"
      "open(out,'w').write(text)\n">>.
