-module(erm_dj_intent_transport_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.

raw() -> <<"Can you put on Massive Attack for me">>.
result() -> #{action => <<"select">>, artist => <<"Massive Attack">>, tags => [],
              tempo_min => 0, tempo_max => 0, value => 0}.
expected() -> {ok, #{action => select, context => #{artist => <<"Massive Attack">>}}}.
plan(Opts) ->
    erm_dj_intent:plan(raw(), Opts#{intent_progress => fun(Stage) -> put(model_stage, Stage) end}).

standalone_ollama_test() ->
    with_http(200, reply(result()), fun(Port) ->
        Old = application:get_env(erm, whisper_trigger),
        application:set_env(erm, whisper_trigger, [{voice, [{ollama_port, Port}, {model, <<"voice-default">>}]}]),
        try
            ?assertEqual(expected(), plan(#{intent_backend => ollama})),
            ?assertEqual(ollama, get(model_stage)),
            {<<"/api/chat">>, Headers, Body} = received(),
            ?assertEqual(undefined, maps:get(<<"authorization">>, Headers, undefined)),
            ?assertEqual(<<"voice-default">>, maps:get(<<"model">>, Body)),
            ?assertEqual(false, maps:get(<<"stream">>, Body)),
            ?assertEqual(false, maps:get(<<"additionalProperties">>, maps:get(<<"format">>, Body)))
        after restore(whisper_trigger, Old) end
    end).

gateway_test() ->
    with_http(200, reply(result()), fun(Port) ->
        WithKey = gateway(Port),
        try
            ?assertEqual(expected(), plan(WithKey)),
            ?assertEqual(ecai, get(model_stage)),
            {<<"/prefix/api/chat">>, Headers, Body} = received(),
            ?assertEqual(<<"Bearer dj-fixture">>, maps:get(<<"authorization">>, Headers)),
            ?assertEqual(32, byte_size(maps:get(<<"idempotency-key">>, Headers))),
            ?assertEqual(<<"ecai/chat:latest">>, maps:get(<<"model">>, Body)),
            [#{<<"content">> := S}, #{<<"role">> := <<"user">>, <<"content">> := U}] = maps:get(<<"messages">>, Body),
            ?assertNotEqual(nomatch, binary:match(S, <<"additionalProperties">>)),
            ?assertEqual(raw(), U),
            ?assertEqual(false, maps:is_key(<<"options">>, Body))
        after os:unsetenv("ERM_DJ_MODEL_FIXTURE_KEY") end
    end).

pool_test() ->
    with_pool(fun() ->
        put(pool_reply, {ok, result(), #{}}),
        ?assertEqual(expected(), plan(#{})),
        ?assertEqual(ecai, get(model_stage)),
        {chat, Text, Opts} = get(pool_call),
        ?assertEqual(raw(), Text),
        ?assertEqual(false, maps:is_key(model, Opts)),
        ?assertEqual(1, maps:get(cluster_attempts, Opts)),
        ?assertEqual(false, maps:get(additionalProperties, maps:get(format, Opts))),
        ?assertEqual(expected(), plan(#{ecai_model => <<"selected">>, ecai_timeout_ms => 900000,
                                       plan_timeout_ms => 8000})),
        {chat, _, Bounded} = get(pool_call),
        ?assertEqual(<<"selected">>, maps:get(model, Bounded)),
        ?assert(maps:get(timeout, Bounded) < 8000),
        put(pool_reply, {error, {inference_queue_timeout, chat, any, any}}),
        ?assertEqual({error, {intent_unavailable, {ecai, busy}}}, plan(#{intent_backend => ecai})),
        put(pool_reply, {error, {inference_uncertain, chat, <<"private">>, <<"request">>, unknown}}),
        ?assertEqual({error, {intent_unavailable, {ecai, pending}}}, plan(#{}))
    end).

deterministic_input_never_uses_model_test() ->
    with_pool(fun() ->
        erase(pool_call),
        ?assertEqual({ok, #{action => select, context => #{tags => [<<"jazz">>]}}},
                     erm_dj_intent:plan(<<"play jazz">>, #{})),
        ?assertEqual({error, invalid_tempo}, erm_dj_intent:plan(<<"play -120 bpm">>, #{})),
        ?assertMatch({ok,#{context:=#{mood:=<<"focus">>}}},
                     erm_dj_intent:plan(<<"play music for focus">>,#{})),
        ?assertEqual({error,unsupported_request},erm_dj_intent:plan(<<"mystery cached only">>,#{})),
        ?assertEqual({error,unsupported_exclusion},erm_dj_intent:plan(<<"play jazz without vocals">>,#{})),
        ?assertEqual(undefined, get(pool_call))
    end).

free_form_mood_uses_validated_metadata_test() ->
    with_pool(fun() ->
        put(pool_reply,{ok,(result())#{artist=><<>>,mood=><<"calm">>},#{}}),
        {ok,#{context:=C}} = erm_dj_intent:plan(<<"I would like to wind down after work">>,#{}),
        ?assertEqual(<<"calm">>,maps:get(mood,C)),
        ?assert(lists:member(<<"ambient">>,maps:get(preferred_tags,C))),
        ?assertNot(maps:is_key(tempo,C)),
        {chat,_,#{format:=#{properties:=#{mood:=#{enum:=Allowed}}}}} = get(pool_call),
        ?assert(lists:member(<<"calm">>,Allowed)),
        ?assertMatch({ok,#{context:=#{source:=ektoplazm,tempo:=95,mood:=<<"calm">>}}},
            erm_dj_intent:plan(<<"Help me wind down from Ektoplazm at 95 BPM">>,#{})),
        put(pool_reply,{ok,(result())#{mood=><<"foreign">>},#{}}),
        ?assertEqual({error,invalid_dj_intent},plan(#{}))
    end).

invalid_and_unauthorized_gateway_test() ->
    os:unsetenv("ERM_DJ_MODEL_FIXTURE_KEY"),
    ?assertEqual({error, {intent_unavailable, {ecai, unauthorized}}},
                 plan(#{intent_backend => ecai, ecai_token_env => "ERM_DJ_MODEL_FIXTURE_KEY"})),
    try
        O = gateway(9003),
        ?assertEqual({error, {intent_unavailable, {ecai, invalid_configuration}}},
                     plan(O#{ecai_url => <<"http://example.invalid">>})),
        with_http(401, <<"{\"error\":\"private-provider-body\"}">>, fun(Port) ->
            ?assertEqual({error, {intent_unavailable, {ecai, unauthorized}}}, plan(gateway(Port))),
            received()
        end)
    after os:unsetenv("ERM_DJ_MODEL_FIXTURE_KEY") end.

no_second_provider_after_dispatch_test() ->
    with_pool(fun() ->
        erase(pool_call),
        try
            with_http(402, <<"{\"error\":\"private-provider-body\"}">>, fun(Port) ->
                ?assertEqual({error, {intent_unavailable, {ecai, insufficient_balance}}}, plan(gateway(Port))),
                received(),
                ?assertEqual(undefined, get(pool_call))
            end),
            with_http(404, <<"{\"error\":\"model not found\"}">>, fun(Port) ->
                ?assertEqual({error, {intent_unavailable, {ollama, model_unavailable}}},
                    plan(#{intent_backend => ollama, ollama_port => Port, auto_pull_model => true})),
                received(),
                ?assertEqual(undefined, get(pool_call))
            end)
        after os:unsetenv("ERM_DJ_MODEL_FIXTURE_KEY") end
    end).

malformed_and_wrong_shape_are_distinct_test() ->
    O = #{intent_backend => ollama},
    Envelope = jsx:encode(#{message => #{content => <<"Here is your playlist.">>}}),
    with_http(200, Envelope, fun(Port) ->
        ?assertEqual({error, invalid_dj_json}, plan(O#{ollama_port => Port})),
        received()
    end),
    with_http(200, reply(#{type => <<"object">>, properties => #{}}), fun(Port) ->
        ?assertEqual({error, invalid_dj_intent}, plan(O#{ollama_port => Port})),
        {_, _, #{<<"messages">> := [#{<<"content">> := Instruction}, _]}} = received(),
        ?assertNotEqual(nomatch, binary:match(Instruction, <<"Return exactly one JSON object">>))
    end).

untrusted_response_test() ->
    O = #{intent_backend => ollama},
    with_http(200, reply((result())#{url => <<"https://example.test/untrusted.mp3">>}), fun(Port) ->
        ?assertEqual({error, invalid_dj_intent}, plan(O#{ollama_port => Port})),
        received()
    end),
    with_http(200, <<"not-even-a-response-envelope">>, fun(Port) ->
        ?assertEqual({error, {intent_unavailable, {ollama, invalid_response}}},
                     plan(O#{ollama_port => Port})),
        received()
    end).

reply(Plan) -> jsx:encode(#{message => #{content => jsx:encode(Plan)}}).

gateway(Port) ->
    os:putenv("ERM_DJ_MODEL_FIXTURE_KEY", "dj-fixture"),
    #{ecai_url => iolist_to_binary(["http://127.0.0.1:", integer_to_list(Port), "/prefix"]),
      ecai_token_env => "ERM_DJ_MODEL_FIXTURE_KEY"}.

with_pool(F) ->
    P = spawn(fun() -> receive stop -> ok end end),
    true = register(ecai_ollama_pool, P),
    try F() after unregister(ecai_ollama_pool), P ! stop end.

restore(Key, undefined) -> application:unset_env(erm, Key);
restore(Key, {ok, Value}) -> application:set_env(erm, Key, Value).

with_http(Status, Body, F) ->
    {ok, LS} = gen_tcp:listen(0, [binary, {ip,{127,0,0,1}}, {active,false}, {packet,http_bin}]),
    {ok, Port} = inet:port(LS),
    Parent = self(),
    Server = spawn_link(fun() ->
        {ok, S} = gen_tcp:accept(LS),
        try
            {ok, {http_request, 'POST', {abs_path, Path}, _}} = gen_tcp:recv(S, 0, 2000),
            H = headers(S, #{}),
            ok = inet:setopts(S, [{packet,raw}]),
            {ok, Request} = gen_tcp:recv(S, binary_to_integer(maps:get(<<"content-length">>, H)), 2000),
            Parent ! {seen, Path, H, jsx:decode(Request, [return_maps])},
            ok = gen_tcp:send(S, ["HTTP/1.1 ", integer_to_binary(Status), " Test\r\nConnection: close\r\n",
                                 "Content-Type: application/json\r\nContent-Length: ",integer_to_binary(byte_size(Body)),
                                 "\r\n\r\n",Body])
        after gen_tcp:close(S) end
    end),
    try F(Port) after unlink(Server), exit(Server, kill), gen_tcp:close(LS) end.

headers(S, Acc) ->
    case gen_tcp:recv(S, 0, 2000) of
        {ok, http_eoh} -> Acc;
        {ok, {http_header, _, _, Key, V}} -> headers(S, Acc#{string:lowercase(Key) => V})
    end.

received() -> receive {seen, P, H, B} -> {P, H, B} after 1000 -> error(missing_model_request) end.
-endif.
