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
        Missing = filename:join(Dir, "missing"),
        ?assertEqual({error, {whisper_model_not_found, Missing}},
            erm_dj_voice:capture(O#{whisper_model => Missing}, fun(_) -> ok end)),
        ?assertEqual(false, filelib:is_file(filename:join(Dir, "args")))
    end).

configured_wake_model_and_sibling_cli_test() ->
    with_fixture(fun(O, Dir) ->
        Stream = filename:join(Dir, "whisper-stream"),
        ok = file:write_file(Stream, <<"#!/bin/sh\nexit 0\n">>),
        ok = file:change_mode(Stream, 8#700),
        Old = application:get_env(erm, whisper_trigger),
        try
            %% Legacy proplist from a working whisper-stream setup. The DJ
            %% can use the same model even with hands-free capture disabled.
            ok = application:set_env(erm, whisper_trigger, [{enabled,false},
                {bin, Stream}, {model, maps:get(whisper_model, O)}]),
            Talk = maps:without([whisper_cli, whisper_model], O),
            {ok, Resolved} = erm_dj_voice:configuration(Talk),
            ?assertEqual(maps:get(whisper_model,O), maps:get(whisper_model,Resolved)),
            ?assertEqual(maps:get(whisper_cli,O), maps:get(whisper_cli,Resolved)),
            ?assertMatch({ok, <<"play ambient", _/binary>>}, erm_dj_voice:capture(Talk, fun(_) -> ok end))
        after restore_env(whisper_trigger, Old) end
    end).

next_talk_uses_saved_settings_without_restarting_session_test() ->
    with_fixture(fun(O, Dir) ->
        %% A session started before a UI save may still pass its old voice map.
        Stale = O#{voice => #{whisper_cli => filename:join(Dir, "old-cli"),
                               whisper_model => filename:join(Dir, "old-model")}},
        {ok, _} = erm_voice_settings:save((maps:with([whisper_cli, whisper_model], O))#{
                                               backend=>phrases, enabled=>false}),
        ?assertMatch({ok, <<"play ambient", _/binary>>},
                     erm_dj_voice:capture(Stale, fun(_) -> ok end))
    end).

missing_executables_are_identified_before_recording_test() ->
    with_fixture(fun(O, Dir) ->
        Missing = filename:join(Dir, "missing"),
        ?assertMatch({error,{whisper_cli_not_found,_}}, erm_dj_voice:capture(O#{whisper_cli=>Missing},fun(_)->ok end)),
        ?assertMatch({error,{recorder_not_found,_}}, erm_dj_voice:capture(O#{arecord=>Missing},fun(_)->ok end)),
        ?assertNot(filelib:is_file(filename:join(Dir,"args")))
    end).

restore_env(Key, {ok, V}) -> application:set_env(erm, Key, V);
restore_env(Key, undefined) -> application:unset_env(erm, Key).

running_wake_listener_yields_only_while_recording_test() ->
    with_fixture(fun(O,Dir) ->
        with_wake(Dir,O,true,fun() ->
            ok = file:write_file(filename:join(Dir,"hold_capture"),<<>>),
            Notify = fun(listening) ->
                         ?assertNot(whisper_trigger_srv:is_listening()),
                         file:write_file(filename:join(Dir,"resume_capture"),<<>>);
                        (transcribing) -> ?assert(whisper_trigger_srv:is_listening())
                     end,
            ?assertMatch({ok,_},erm_dj_voice:capture(O,Notify)),
            ok = whisper_trigger_srv:stop_listening(),
            ?assertMatch({ok,_},erm_dj_voice:capture(O,fun(_) -> ok end)),
            ?assertNot(whisper_trigger_srv:is_listening())
        end)
    end).

capture_failure_restores_wake_listener_test() ->
    with_fixture(fun(O,Dir) ->
        with_wake(Dir,O,true,fun() ->
            ok = file:write_file(filename:join(Dir,"fail_capture"),<<>>),
            ?assertEqual({error,{capture_exit,42}},erm_dj_voice:capture(O,fun(_) -> ok end)),
            ?assert(whisper_trigger_srv:is_listening())
        end)
    end).

busy_microphone_never_opens_recorder_test() ->
    with_fixture(fun(O,Dir) ->
        {ok,Lease} = whisper_trigger_srv:reserve_microphone(),
        try
            ?assertEqual({error,wake_microphone_busy},erm_dj_voice:capture(O,fun(_) -> ok end)),
            ?assertNot(filelib:is_file(filename:join(Dir,"args")))
        after ok = whisper_trigger_srv:release_microphone(Lease) end
    end).

capture_owner_death_restores_wake_listener_test() ->
    with_fixture(fun(O,Dir) ->
        with_wake(Dir,O,true,fun() ->
            ok = file:write_file(filename:join(Dir,"wait_capture"),<<>>),
            Parent = self(),
            {Pid,Mon} = spawn_monitor(fun() ->
                erm_dj_voice:capture(O,fun(listening) -> Parent ! armed end)
            end),
            receive armed -> ok after 2000 -> error(did_not_record) end,
            ?assertNot(whisper_trigger_srv:is_listening()),
            exit(Pid,kill),
            receive {'DOWN',Mon,process,Pid,killed} -> ok after 2000 -> error(worker_alive) end,
            ?assertEqual(ok, await_empty(filename:join(Dir,"audio"),200)),
            ?assert(whisper_trigger_srv:is_listening())
        end)
    end).

with_wake(Dir,O,Auto,Fun) ->
    Bin = filename:join(Dir,"whisper-stream"),
    ok = file:write_file(Bin,<<"#!/bin/sh\nexec sleep 30\n">>),
    ok = file:change_mode(Bin,8#700),
    {ok,_} = whisper_trigger_srv:start_link(#{bin=>Bin,model=>maps:get(whisper_model,O),
                trigger_phrases=>["bob"],auto_start=>Auto,cleanup_existing=>false,echo_output=>false}),
    try Fun() after whisper_trigger_srv:stop() end.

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

capture_cancel_resumes_wake_and_removes_audio_test() ->
    with_fixture(fun(O, Dir) ->
        with_wake(Dir,O,true,fun() ->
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
            ?assertEqual({ok, []}, file:list_dir(filename:join(Dir, "audio"))),
            ?assert(whisper_trigger_srv:is_listening())
        end)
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
        OsPid = decoder_pid(Dir),
        Pid ! cancel,
        ?assertEqual({error, cancelled}, receive {result, R} -> R after 2000 -> timeout end),
        receive {'DOWN', Mon, process, Pid, _} -> ok after 1000 -> error(worker_alive) end,
        ?assertEqual(ok, await_exit(OsPid,100)),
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
        OsPid = decoder_pid(Dir),
        exit(Pid, kill),
        receive {'DOWN', Mon, process, Pid, _} -> ok after 1000 -> error(worker_alive) end,
        ?assertEqual(ok, await_empty(filename:join(Dir, "audio"), 100)),
        ?assertEqual(ok, await_exit(OsPid,100))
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

decoder_pid(Dir) ->
    P = filename:join(Dir, "decoder.pid"),
    ok = await_file(P, 100), {ok, B} = file:read_file(P),
    integer_to_list(binary_to_integer(B)).

await_exit(_, 0) -> timeout;
await_exit(Pid, N) ->
    case filelib:is_dir(filename:join("/proc", Pid)) of
        true -> receive after 10 -> await_exit(Pid,N-1) end;
        false -> ok
    end.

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
    Prev = os:getenv("XDG_CONFIG_HOME"),
    true = os:putenv("XDG_CONFIG_HOME", filename:join(Dir, "config")),
    try Fun(O, Dir)
    after
        case Prev of false -> os:unsetenv("XDG_CONFIG_HOME"); _ -> os:putenv("XDG_CONFIG_HOME",Prev) end,
        file:del_dir_r(Dir)
    end.

capture_script() ->
    <<"#!/usr/bin/python3\n"
      "import os, sys, struct, select, time\n"
      "base=os.path.dirname(__file__)\n"
      "open(base+'/args','w').write(repr(sys.argv[1:]))\n"
      "if os.path.exists(base+'/fail_capture'): sys.exit(42)\n"
      "if os.path.exists(base+'/hold_capture'):\n"
      " for n in range(100):\n"
      "  if os.path.exists(base+'/resume_capture'): break\n"
      "  time.sleep(0.01)\n"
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
      "if os.path.exists(base+'/wait_transcribe'):\n"
      " open(base+'/decoder.tmp','w').write(str(os.getpid())); os.rename(base+'/decoder.tmp',base+'/decoder.pid')\n"
      " select.select([],[],[],5); sys.exit(0)\n"
      "open(base+'/transcribed','w').write('yes')\n"
      "out=sys.argv[sys.argv.index('-of')+1]+'.txt'\n"
      "text='x'*4097 if os.path.exists(base+'/oversize') else 'play ambient by Test Artist at 90 bpm\\n'\n"
      "open(out,'w').write(text)\n">>.
