-module(damage_ai_gemini_tests).
-include_lib("eunit/include/eunit.hrl").

chat_payload_and_decode_test() ->
    Profile = [{model, <<"models/gemini-2.5-flash">>},
               {max_output_tokens, 512},
               {temperature, 0.2},
               {json_mode, json_schema}],
    Schema = #{<<"type">> => <<"object">>},
    Req = #{operation => chat,
            json => true,
            schema => Schema,
            messages => [
                #{<<"role">> => <<"system">>, <<"content">> => <<"System rule">>},
                #{<<"role">> => <<"user">>, <<"content">> => <<"Classify this">>}
            ]},
    {Suffix, Model, Payload} = damage_ai_gemini:payload(Profile, Req),
    ?assertEqual(<<"/models/gemini-2.5-flash:generateContent">>, Suffix),
    ?assertEqual(<<"gemini-2.5-flash">>, Model),
    ?assertMatch(#{<<"systemInstruction">> := #{<<"parts">> := [#{<<"text">> := <<"System rule">>}]},
                   <<"generationConfig">> := #{<<"maxOutputTokens">> := 512,
                                               <<"responseMimeType">> := <<"application/json">>,
                                               <<"responseJsonSchema">> := Schema}}, Payload),
    RawResp = #{<<"modelVersion">> => <<"gemini-2.5-flash">>,
                <<"candidates">> => [#{
                    <<"finishReason">> => <<"STOP">>,
                    <<"content">> => #{<<"parts">> => [
                        #{<<"thought">> => true, <<"text">> => <<"thinking">>},
                        #{<<"text">> => <<"{\"label\":\"ok\"}">>}
                    ]}
                }],
                <<"usageMetadata">> => #{<<"promptTokenCount">> => 11,
                                         <<"candidatesTokenCount">> => 4,
                                         <<"totalTokenCount">> => 15}},
    ?assertEqual(#{text => <<"{\"label\":\"ok\"}">>,
                   model => <<"gemini-2.5-flash">>,
                   usage => #{input_tokens => 11, output_tokens => 4, total_tokens => 15}},
                 damage_ai_gemini:decode(chat, Model, RawResp)).

embedding_payload_and_decode_test() ->
    Profile = [{embedding_model, <<"gemini-embedding-001">>}],
    {Suffix, Model, _Payload} = damage_ai_gemini:payload(Profile, #{operation => embedding, input => <<"hello">>}),
    ?assertEqual(<<"/models/gemini-embedding-001:embedContent">>, Suffix),
    ?assertEqual(#{embedding => [0.1, -0.2], model => <<"gemini-embedding-001">>, usage => #{}},
                 damage_ai_gemini:decode(embedding, Model, #{<<"embedding">> => #{<<"values">> => [0.1, -0.2]}})).
