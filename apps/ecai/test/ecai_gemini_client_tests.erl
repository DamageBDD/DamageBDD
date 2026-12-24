-module(ecai_gemini_client_tests).
-include_lib("eunit/include/eunit.hrl").

model_id_normalization_test() ->
    ?assertEqual({ok, <<"gemini-2.5-flash">>},
                 ecai_ollama_client:normalize_gemini_model_id(<<"models/gemini-2.5-flash">>)),
    ?assertEqual({ok, <<"gemini-2.5-pro">>},
                 ecai_ollama_client:normalize_gemini_model_id(<<"gemini-2.5-pro">>)),
    ?assertEqual(error, ecai_ollama_client:normalize_gemini_model_id(<<"../evil">>)),
    ?assertEqual(error, ecai_ollama_client:normalize_gemini_model_id(<<"models/a/b">>)).

headers_test() ->
    ?assertEqual({ok, [{<<"x-goog-api-key">>, <<"test-secret-key">>},
                       {<<"accept">>, <<"application/json">>}]},
                 ecai_ollama_client:gemini_headers(#{auth => #{type => bearer, token => <<"test-secret-key">>}})),
    ?assertEqual({error, invalid_bearer_token},
                 ecai_ollama_client:gemini_headers(#{auth => #{type => bearer, token => <<"bad\r\nkey">>}})),
    ?assertEqual({error, gemini_api_key_required},
                 ecai_ollama_client:gemini_headers(#{auth => none})).

payload_and_response_decode_test() ->
    Msgs = [
        #{<<"role">> => <<"system">>, <<"content">> => <<"Be concise.">>},
        #{<<"role">> => <<"user">>, <<"content">> => <<"Return JSON.">>}
    ],
    Opts = #{model => <<"gemini-2.5-flash">>, max_output_tokens => 1024, temperature => 0.3},
    {ok, Payload} = ecai_ollama_client:gemini_payload(Msgs, true, Opts),
    ?assertMatch(#{<<"contents">> := [#{<<"role">> := <<"user">>,
                                        <<"parts">> := [#{<<"text">> := <<"Return JSON.">>}]}],
                   <<"generationConfig">> := #{<<"maxOutputTokens">> := 1024,
                                               <<"responseMimeType">> := <<"application/json">>,
                                               <<"temperature">> := 0.3},
                   <<"systemInstruction">> := #{<<"parts">> := [#{<<"text">> := _}]}},
                 Payload),
    Json = #{<<"responseId">> => <<"resp-1">>,
             <<"modelVersion">> => <<"gemini-2.5-flash">>,
             <<"candidates">> => [#{
                 <<"finishReason">> => <<"STOP">>,
                 <<"content">> => #{<<"parts">> => [
                     #{<<"thought">> => true, <<"text">> => <<"internal">>},
                     #{<<"text">> => <<"{\"ok\":true}">>}
                 ]}
             }],
             <<"usageMetadata">> => #{<<"promptTokenCount">> => 9,
                                      <<"candidatesTokenCount">> => 5,
                                      <<"totalTokenCount">> => 14}},
    {ok, Text, Meta} = ecai_ollama_client:decode_gemini_response(Json, 42, Opts),
    ?assertEqual(<<"{\"ok\":true}">>, Text),
    ?assertMatch(#{provider := gemini, model := <<"gemini-2.5-flash">>,
                   done_reason := <<"STOP">>, input_tokens := 9,
                   output_tokens := 5, total_tokens := 14, wall_duration_ms := 42}, Meta),
    Truncated = Json#{<<"candidates">> => [#{<<"finishReason">> => <<"MAX_TOKENS">>}]},
    ?assertEqual({error, gemini_truncated},
                 ecai_ollama_client:decode_gemini_response(Truncated, 10, Opts)).

native_options_guard_test() ->
    ?assertEqual(ok, ecai_ollama_client:gemini_native_options(#{<<"messages">> => []})),
    ?assertEqual({error, {unsupported_native_option, gemini, <<"tools">>}},
                 ecai_ollama_client:gemini_native_options(#{<<"tools">> => [#{<<"name">> => <<"x">>}]})).
