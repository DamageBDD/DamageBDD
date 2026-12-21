-module(erm_voice_settings_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.
-include_lib("kernel/include/file.hrl").

voice_settings_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun(C) -> ?_test(known_legacy_paths(C)) end,
        fun(C) -> ?_test(whisper_files(C)) end,
        fun(C) -> ?_test(same_readiness_for_cli_only_install(C)) end,
        fun(C) -> ?_test(published_erm_cache(C)) end,
        fun(C) -> ?_test(backend_switch_retains_aliases(C)) end,
        fun(C) -> ?_test(saved_settings(C)) end,
        fun(C) -> ?_test(rejected_live_changes(C)) end,
        fun(C) -> ?_test(caller_can_close_during_handover(C)) end,
        fun(C) -> ?_test(bad_file_and_inputs(C)) end
    ]}.

setup() ->
    Root = os:getenv("VOICE_SETTINGS_TEST_DIR"),
    Dir = filename:join(Root, integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    true = os:putenv("XDG_CONFIG_HOME", filename:join(Dir,"config")),
    true = os:putenv("XDG_DATA_HOME", filename:join(Dir,"data")),
    true = os:putenv("XDG_CACHE_HOME", filename:join(Dir,"cache")),
    Dir.
cleanup(_) ->
    [application:unset_env(erm,K) || K <- [dj_session,voice_notes,whisper_trigger,model_pull,fixture_voice_apply]],
    ok.

known_legacy_paths(_) ->
    application:set_env(erm,whisper_trigger,
        [{enabled,false},{enabled,true},{model,"/active/whisper.bin"},
         {native,[{whisper_model,"/native/whisper.bin"},{speaker_model,"/owner/speaker.onnx"}]},
         {trigger_phrases,["Hey Atlas"]}]),
    application:set_env(erm,voice_notes,[{whisper_model,<<>>}]),
    {ok, S} = erm_voice_settings:get(),
    ?assertMatch(#{backend:=whisper_cpp, enabled:=false, trigger_phrases:=[<<"Hey Atlas">>],
                   whisper_model:="/active/whisper.bin"},S),
    application:set_env(erm,dj_session,#{voice=>#{whisper_model=>"/specific/dj.bin"}}),
    ?assertMatch({ok,#{whisper_model:="/specific/dj.bin"}},erm_voice_settings:get()),
    ?assertMatch({ok,#{model:="/active/whisper.bin"}},erm_voice_settings:trigger_options()),
    ?assertMatch({ok,_},erm_voice_settings:save(#{trigger_phrases=>[<<"Aurelia">>]})),
    {ok,#{model:="/active/whisper.bin",trigger_phrases:=[<<"Aurelia">>],native:=N}} =
        erm_voice_settings:trigger_options(),
    ?assertEqual("/owner/speaker.onnx",proplists:get_value(speaker_model,N)),
    ?assertMatch({ok,#{whisper_model:="/specific/dj.bin"}},erm_voice_settings:get()).

whisper_files(Dir) ->
    Missing = filename:join(Dir,"absent"),
    Path = filename:join([os:getenv("XDG_DATA_HOME"),"whisper.cpp","models","ggml-tiny.en-q5.bin"]),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path,<<"installed">>),
    ?assertEqual({ok,Path},erm_voice_settings:resolve_model(#{})),
    ?assertEqual({error,{whisper_model_not_found,Missing}},erm_voice_settings:resolve_model(#{whisper_model=>Missing})),
    Bin = filename:join(Dir,"whisper-cli"),
    ok = file:write_file(Bin,<<>>),
    ?assertMatch({error,{whisper_cli_not_found,_}},erm_voice_settings:resolve_cli(#{whisper_cli=>Bin})),
    ok = file:change_mode(Bin,8#700),
    ?assertEqual({ok,Bin},erm_voice_settings:resolve_cli(#{whisper_stream=>filename:join(Dir,"whisper-stream")})),
    ?assertEqual({error,{whisper_cli_not_found,Missing}},erm_voice_settings:resolve_cli(#{whisper_cli=>Missing})),
    Stream = filename:join(Dir,"stream"), ok = file:write_file(Stream,<<>>), ok = file:change_mode(Stream,8#700),
    ?assertEqual({ok,Stream},erm_voice_settings:resolve_stream(#{whisper_stream=>Stream})).

same_readiness_for_cli_only_install(Dir) ->
    Cli = filename:join(Dir,"whisper-cli"),
    Stream = filename:join(Dir,"whisper-stream"),
    Model = filename:join(Dir,"speech.bin"),
    [begin ok = file:write_file(P,<<"fixture">>), ok = file:change_mode(P,8#700) end
      || P <- [Cli,Stream,Model]],
    application:set_env(erm,voice_notes,#{whisper_cli=>Cli, whisper_model=>Model}),
    {ok, UI} = erm_voice_settings:get(),
    ?assertEqual({ok,Stream},erm_voice_settings:resolve_stream(UI)),
    ?assertEqual({ok,Model},erm_voice_settings:resolve_model(UI)),
    ?assertEqual({ok,#{bin=>Stream, model=>Model}},whisper_trigger_srv:availability()),
    %% A configured wake model (including auto) owns the wake side. A missing
    %% explicit file must not be silently replaced by the valid DJ model.
    Missing = filename:join(Dir,"missing.bin"),
    application:set_env(erm,whisper_trigger,#{native=>#{whisper_model=>Missing}}),
    ?assertEqual({error,{whisper_model_not_found,Missing}},whisper_trigger_srv:availability()),
    application:set_env(erm,whisper_trigger,#{model=>auto}),
    ?assertMatch({ok,#{model:=auto}},erm_voice_settings:trigger_options()).

published_erm_cache(Dir) ->
    application:set_env(erm,model_pull,#{cache_dir=>Dir}),
    Id = native_voice_base_en,
    Manifest = maps:get(Id,erm_model_catalog:all()),
    Digest = binary:encode_hex(crypto:hash(sha256,term_to_binary(Manifest)),lowercase),
    Published = filename:join([Dir,binary_to_list(Digest),"ggml-base.en.bin"]),
    Staged = filename:join([Dir,binary_to_list(Digest)++".stage-test","ggml-base.en.bin"]),
    ok = filelib:ensure_dir(Staged),
    ok = file:write_file(Staged,<<"unpublished">>),
    ?assertEqual({error,not_installed},erm_model_pull:installed_path(Id,whisper_model)),
    ok = filelib:ensure_dir(Published),
    ok = file:write_file(Published,<<"published">>),
    ?assertEqual({ok,Published},erm_model_pull:installed_path(Id,whisper_model)),
    ?assertEqual({ok,Published},erm_voice_settings:resolve_model(#{})).

backend_switch_retains_aliases(_) ->
    application:set_env(erm,whisper_trigger,#{backend=>whisper}),
    Words = [<<"Hey Bob">>,<<"Atlas">>],
    {ok,#{backend:=whisper_cpp}} = erm_voice_settings:save(#{trigger_phrases=>Words}),
    {ok,#{backend:=phrases,trigger_phrases:=Words}} = erm_voice_settings:save(#{backend=>phrases}),
    ?assertMatch({ok,#{trigger_phrases:=[<<"bob">>]}},erm_voice_settings:trigger_options()),
    {ok,_} = erm_voice_settings:save(#{backend=>whisper_cpp}),
    ?assertMatch({ok,#{trigger_phrases:=Words}},erm_voice_settings:trigger_options()).

saved_settings(_) ->
    ?assertMatch({ok,#{backend:=native}},erm_voice_settings:save(#{backend=>native})),
    Pid = self(),
    [spawn(fun() -> Pid ! {saved,erm_voice_settings:save(Patch)} end)
      || Patch <- [#{enabled=>false},#{whisper_model=>"/chosen.bin"}]],
    [receive {saved,{ok,_}} -> ok after 5000 -> error(save_timeout) end || _ <- [1,2]],
    {ok,Final} = erm_voice_settings:get(#{whisper_model=>"/old/dj-config.bin"}),
    ?assertMatch(#{enabled:=false,backend:=native,whisper_model:="/chosen.bin"}, Final),
    ?assertMatch({ok,#{native:=#{whisper_model:="/chosen.bin"}}},erm_voice_settings:trigger_options()),
    {ok,#file_info{mode=Mode}} = file:read_file_info(settings_file()),
    ?assertEqual(8#600, Mode band 8#777),
    ?assertMatch({ok,[#{whisper_model:="/chosen.bin",enabled:=false}]},file:consult(settings_file())).

rejected_live_changes(_) ->
    ?assertMatch({ok,_},erm_voice_settings:save(#{enabled=>false})),
    true = register(erm_sup,self()),
    try
        %% The test supervisor returns an error on every live apply. A CLI-only
        %% edit must still succeed, including when the stream is unavailable.
        ?assertMatch({ok,_},erm_voice_settings:save(#{whisper_cli=>"/chosen/cli"})),
        ?assertEqual({error,fixture_cannot_start},erm_voice_settings:save(#{enabled=>true})),
        ?assertMatch({ok,#{enabled:=false,whisper_cli:="/chosen/cli"}},erm_voice_settings:get())
    after unregister(erm_sup) end.

caller_can_close_during_handover(_) ->
    {ok,_} = erm_voice_settings:save(#{enabled=>false}),
    true = register(erm_sup,self()),
    application:set_env(erm,fixture_voice_apply,self()),
    try
        Window = spawn(fun() -> erm_voice_settings:save(#{enabled=>true}) end),
        receive
            {handover, Worker} ->
                Ref = erlang:monitor(process,Worker),
                exit(Window,kill),
                Worker ! release,
                receive {'DOWN',Ref,process,Worker,normal} -> ok after 3000 -> error(save_timeout) end
        after 3000 -> error(handover_timeout) end,
        ?assertMatch({ok,#{enabled:=true}},erm_voice_settings:get())
    after unregister(erm_sup) end.

bad_file_and_inputs(_) ->
    ?assertMatch({error,invalid_wake_phrase},erm_voice_settings:save(#{trigger_phrases=>["?!"]})),
    ?assertMatch({error,{invalid_voice_backend,_}},erm_voice_settings:save(#{backend=>unknown})),
    ?assertMatch({error,{unknown_voice_setting,_}},erm_voice_settings:save(#{unrelated=>42})),
    File = settings_file(),
    ok = filelib:ensure_dir(File),
    Corrupt = <<"invalid or interrupted settings">>,
    ok = file:write_file(File,Corrupt),
    ?assertMatch({error,_},erm_voice_settings:save(#{backend=>native})),
    ?assertEqual({ok,Corrupt},file:read_file(File)).
settings_file() -> filename:join(filename:basedir(user_config,"erm"),"voice.config").
-endif.
