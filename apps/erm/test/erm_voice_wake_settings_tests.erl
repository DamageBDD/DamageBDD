-module(erm_voice_wake_settings_tests).
-include_lib("eunit/include/eunit.hrl").
-export([init/1]).

%% Run only against this private supervisor and a stream holding a pipe. No
%% audio hardware, speaker templates or external model downloads are needed.
init([]) -> {ok, {#{strategy => one_for_one, intensity => 5}, [erm_voice_events:child_spec()]}}.

live_configuration_test() ->
    Base = filename:join(os:getenv("TMPDIR", "/tmp"),
                         "erm-wake-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok = file:make_dir(Base),
    {ok, Sup} = supervisor:start_link({local, erm_sup}, ?MODULE, []),
    unlink(Sup),
    try
        Bin = filename:join(Base, "whisper-stream"),
        Model = filename:join(Base, "small.bin"),
        ok = file:write_file(Bin, <<"#!/bin/sh\nexec /bin/cat\n">>),
        ok = file:change_mode(Bin, 8#700),
        ok = file:write_file(Model, <<"test">>),
        Off = #{enabled => false},
        First = #{backend => whisper_cpp, bin => Bin, model => Model,
                  trigger_phrases => [<<"audio">>], voice => #{enabled => false},
                  cleanup_existing => false},
        ok = erm_sup:apply_voice_settings(Off, First),
        Pid = whereis(whisper_trigger_srv),
        ?assert(is_pid(Pid)),
        ?assertEqual(true, whisper_trigger_srv:is_listening()),
        ok = erm_sup:apply_voice_settings(First, First),
        ?assertEqual(Pid, whereis(whisper_trigger_srv)),
        ?assertEqual({match, <<"audio">>}, whisper_trigger_srv:matches_trigger("AUDIO play")),
        ?assertMatch({error, _}, erm_sup:apply_voice_settings(First, First#{model => Model ++ "-missing"})),
        ?assertEqual(Pid, whereis(whisper_trigger_srv)),
        ?assertEqual(true, whisper_trigger_srv:is_listening()),

        %% A rejected backend switch restores the old listener. Preserve a
        %% manually stopped mic, including after the following alias change.
        ok = verify_microphone_hand_off(First),
        ok = whisper_trigger_srv:stop_listening(),
        Bad = First#{backend => phrases, native => #{}, phrases => #{}},
        ?assertMatch({error, {voice_child_start, erm_phrase_voice, _}},
                     erm_sup:apply_voice_settings(First, Bad)),
        ?assertEqual(false, whisper_trigger_srv:is_listening()),
        Second = First#{trigger_phrases => [<<"whisper">>, <<"studio">>]},
        ok = erm_sup:apply_voice_settings(First, Second),
        ?assertEqual(false, whisper_trigger_srv:is_listening()),
        ?assertEqual(nomatch, whisper_trigger_srv:matches_trigger("audio play")),
        ?assertEqual({match, <<"studio">>}, whisper_trigger_srv:matches_trigger("Hey STUDIO!")),

        %% A supervisor restart must reuse the configured words.
        Previous = whereis(whisper_trigger_srv),
        exit(Previous, kill),
        ok = await_listener(Previous, 100),
        ?assertEqual([<<"studio">>, <<"whisper">>], whisper_trigger_srv:trigger_phrases()),
        ?assertEqual(false, whisper_trigger_srv:is_listening()),
        ok = erm_sup:apply_voice_settings(Second, Off),
        ?assertEqual(undefined, whereis(whisper_trigger_srv)),
        ?assertMatch({error, {unknown_wake_backend, _}},
                     erm_sup:apply_voice_settings(Off, #{backend => invalid})),
        ?assertEqual(undefined, whereis(whisper_trigger_srv))
    after
        gen_server:stop(Sup),
        file:del_dir_r(Base)
    end.

await_listener(_, 0) -> {error, restart_timeout};
await_listener(Previous, N) ->
    case whereis(whisper_trigger_srv) of
        Pid when is_pid(Pid), Pid =/= Previous -> ok;
        _ -> timer:sleep(10), await_listener(Previous, N - 1)
    end.

verify_microphone_hand_off(Opts) ->
    Pid = whereis(whisper_trigger_srv),
    #{os_pid := StreamPid} = whisper_trigger_srv:status(),
    {links, Links} = process_info(Pid, links),
    [Port] = [P || P <- Links, is_port(P)],
    {ok, Ticket} = whisper_trigger_srv:reserve_microphone(),
    case file:read_file("/proc/" ++ integer_to_list(StreamPid) ++ "/stat") of
        {error, enoent} -> ok;
        {ok, Stat} -> ?assertEqual(match, re:run(Stat, "\\)\\s+Z\\s", [{capture, none}]))
    end,
    ?assertMatch(#{listening := false, microphone_reserved := true}, whisper_trigger_srv:status()),
    Pid ! {Port, {data, <<"Audio play music\n">>}},
    ?assertMatch(#{trigger_count := 0, transcript_count := 0}, whisper_trigger_srv:status()),
    ?assertEqual({error, wake_microphone_busy}, whisper_trigger_srv:reserve_microphone()),
    ?assertEqual({error, wake_microphone_busy},
                 erm_sup:apply_voice_settings(Opts, Opts#{trigger_phrases => [<<"music">>]})),
    ok = whisper_trigger_srv:stop_listening(),
    ok = whisper_trigger_srv:release_microphone(Ticket),
    ?assertEqual(false, whisper_trigger_srv:is_listening()),
    ok = whisper_trigger_srv:start_listening(),

    %% Losing a capture owner must return a live mic to the wake listener.
    Parent = self(),
    Recorder = spawn(fun() ->
        {ok, _} = whisper_trigger_srv:reserve_microphone(),
        Parent ! {reserved, self()},
        receive stop -> ok end
    end),
    receive {reserved, Recorder} -> ok after 2000 -> error(reservation_timeout) end,
    ?assertEqual(false, whisper_trigger_srv:is_listening()),
    exit(Recorder, kill),
    ok = await_listening(100),
    ?assertMatch(#{listening := true, microphone_reserved := false}, whisper_trigger_srv:status()),

    %% The supervisor may restart the listener while the recording is in
    %% progress. Preserve a user's Stop in the replacement and after release.
    {ok, SecondTicket} = whisper_trigger_srv:reserve_microphone(),
    ok = whisper_trigger_srv:stop_listening(),
    Current = whereis(whisper_trigger_srv),
    exit(Current, kill),
    ok = await_listener(Current, 100),
    ?assertMatch(#{listening := false, microphone_reserved := true}, whisper_trigger_srv:status()),
    ok = whisper_trigger_srv:release_microphone(SecondTicket),
    ?assertEqual(false, whisper_trigger_srv:is_listening()),
    ok = whisper_trigger_srv:start_listening(),

    %% Explicitly switching wake off is always allowed, even while Talk is
    %% recording. Releasing that recording cannot reopen a disabled mic.
    {ok, ThirdTicket} = whisper_trigger_srv:reserve_microphone(),
    ok = erm_sup:apply_voice_settings(Opts, #{enabled => false}),
    ok = whisper_trigger_srv:release_microphone(ThirdTicket),
    ?assertEqual(undefined, whereis(whisper_trigger_srv)),
    {ok, NoWake} = whisper_trigger_srv:reserve_microphone(),
    ?assertEqual({error, wake_microphone_busy}, erm_sup:apply_voice_settings(#{enabled => false}, Opts)),
    ok = whisper_trigger_srv:release_microphone(NoWake),
    ok = erm_sup:apply_voice_settings(#{enabled => false}, Opts).

await_listening(0) -> error(handoff_timeout);
await_listening(N) ->
    case whisper_trigger_srv:is_listening() of
        true -> ok;
        false -> timer:sleep(10), await_listening(N - 1)
    end.
