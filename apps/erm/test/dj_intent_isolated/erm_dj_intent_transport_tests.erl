-module(erm_dj_intent_transport_tests).
-include_lib("eunit/include/eunit.hrl").

bounded_model_fallback_test() ->
    erase(dj_intent_call),
    put(dj_intent_reply, {ok, jsx:encode(#{action => <<"select">>,
        artist => <<"Massive Attack">>, tags => [], tempo_min => 0, tempo_max => 0, value => 0})}),
    ?assertEqual({ok, #{action => select, context => #{artist => <<"Massive Attack">>}}},
        erm_dj_intent:plan(<<"Can you put on Massive Attack for me">>,
            #{ollama_timeout_ms => 900000, auto_pull_model => true, model => <<"local-music">>})),
    {_System, Raw, Schema, Opts} = get(dj_intent_call),
    ?assertEqual(<<"Can you put on Massive Attack for me">>, Raw),
    ?assertEqual(false, maps:get(additionalProperties, Schema)),
    ?assertEqual(false, maps:get(auto_pull_model, Opts)),
    ?assertEqual(15000, maps:get(ollama_timeout_ms, Opts)),
    ?assertEqual(<<"local-music">>, maps:get(model, Opts)).

deterministic_input_never_uses_model_test() ->
    erase(dj_intent_call),
    ?assertEqual({ok, #{action => select, context => #{tags => [<<"jazz">>]}}},
        erm_dj_intent:plan(<<"play jazz">>, #{})),
    ?assertEqual(undefined, get(dj_intent_call)),
    ?assertEqual({error, invalid_tempo}, erm_dj_intent:plan(<<"play -120 bpm">>, #{})),
    ?assertEqual(undefined, get(dj_intent_call)).

failed_and_untrusted_model_results_test() ->
    put(dj_intent_reply, {error, unavailable}),
    ?assertEqual({error, {intent_unavailable, unavailable}},
        erm_dj_intent:plan(<<"please choose something unusual">>, #{})),
    put(dj_intent_reply, {ok, <<"not json">>}),
    ?assertEqual({error, invalid_dj_intent},
        erm_dj_intent:plan(<<"please choose something unusual">>, #{})),
    put(dj_intent_reply, {ok, jsx:encode(#{action => <<"select">>,
        artist => <<"Artist">>, tags => [], tempo_min => 0, tempo_max => 0, value => 0,
        url => <<"https://example.test/untrusted.mp3">>})}),
    ?assertEqual({error, invalid_dj_intent},
        erm_dj_intent:plan(<<"please choose something unusual">>, #{})).
