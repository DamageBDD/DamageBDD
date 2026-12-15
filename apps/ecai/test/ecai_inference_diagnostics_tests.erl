-module(ecai_inference_diagnostics_tests).
-include_lib("eunit/include/eunit.hrl").

transport_phase_is_preserved_test() ->
    ?assertEqual(#{code => ollama_request_failed, phase => response_body, reason => timeout},
        ecai_inference_diagnostics:public_error(
            {ollama_request_failed, {await_body_failed, {error, timeout}}})),
    ?assertEqual(#{code => ollama_request_failed, phase => connect, reason => shutdown},
        ecai_inference_diagnostics:public_error(
            {ollama_request_failed, {await_up_failed, {down, shutdown}}})).

error_payloads_never_escape_test() ->
    Secret = <<"SECRET-TOKEN-AND-PROMPT">>,
    ?assertEqual(#{code => ollama_http_status, http_status => 401},
        ecai_inference_diagnostics:public_error({ollama_http_status, 401, Secret})),
    ?assertEqual(#{code => auth_secret_lookup_exception},
        ecai_inference_diagnostics:public_error({auth_secret_lookup_exception, node, Secret, error, Secret})),
    ?assertEqual(#{code => inference_error},
        ecai_inference_diagnostics:public_error({unknown, Secret})),
    ?assertEqual(#{code => ollama_request_failed, phase => transport, reason => request_failed},
        ecai_inference_diagnostics:public_error({ollama_request_failed, {unknown, Secret}})).

ollama_rate_limit_header_test() ->
    Secret = <<"SECRET-TOKEN-AND-PROMPT">>,
    Response = #{status => 429, body => Secret, json => #{<<"error">> => Secret},
                 headers => [{<<"set-cookie">>, Secret}, {<<"retry-after">>, <<" \t0042 ">>}]},
    {error, Reason} = ecai_ollama_client:ollama_rate_limit(Response),
    ?assertEqual({ollama_http_status, 429, #{retry_after_seconds => 42}}, Reason),
    ?assertEqual(#{code => ollama_http_status, http_status => 429, retry_after_seconds => 42},
        ecai_inference_diagnostics:public_error(Reason)),
    ?assertEqual(#{code => ollama_http_status, http_status => 503},
        ecai_inference_diagnostics:public_error({ollama_http_status, 503,
            #{retry_after_seconds => 42}})).

ollama_rate_limit_ignores_invalid_hints_test() ->
    Values = [<<>>, <<"-1">>, <<"+8">>, <<"60\n">>, <<"1.5">>, <<"86401">>, <<"1e1">>,
              <<"Wed, 21 Oct 2015 07:28:00 GMT">>, binary:copy(<<"1">>, 1000), 32, undefined],
    Invalid = [[], undefined, [{<<"retry-after">>, <<"1">>}, {<<"retry-after">>, <<"2">>}]
               | [[{<<"retry-after">>, V}] || V <- Values]],
    lists:foreach(fun(Headers) ->
        ?assertEqual({error, {ollama_http_status, 429, #{}}},
            ecai_ollama_client:ollama_rate_limit(#{status => 429, headers => Headers}))
    end, Invalid),
    lists:foreach(fun(N) ->
        ?assertEqual({error, {ollama_http_status, 429, #{retry_after_seconds => N}}},
            ecai_ollama_client:ollama_rate_limit(#{status => 429,
                headers => [{<<"retry-after">>, integer_to_binary(N)}]}))
    end, [0, 86400]).
