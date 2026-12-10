-module(ecai_compute_boundary_tests).
-include_lib("eunit/include/eunit.hrl").

anthropic_native_payload_stays_provider_neutral_test() ->
    P = #{<<"model">> => <<"test">>, <<"messages">> =>
        [#{<<"role">> => <<"user">>, <<"content">> => <<"hello">>}]},
    Bounded = ecai_compute:bound_payload(native_chat, P, 128),
    ?assertEqual(P, Bounded),
    ?assertEqual(ok, ecai_ollama_client:anthropic_native_options(Bounded)),
    %% Reaches the Anthropic auth boundary rather than rejecting fabricated
    %% Ollama options. No provider call can occur with auth explicitly absent.
    ?assertEqual({error, anthropic_api_key_required},
        ecai_ollama_client:native_chat_with_meta(Bounded,
            #{provider => anthropic, model => <<"test">>, auth => none,
              max_output_tokens => 128, enforce_node_limits => true})).

ollama_native_output_bounds_test() ->
    Opts = #{enforce_node_limits => true, max_output_tokens => 128},
    [begin
        Request = #{<<"prompt">> => <<"hello">>, <<"options">> => #{<<"num_predict">> => Input}},
        {ok, Bounded} = ecai_ollama_client:bounded_native_request(Request, Opts),
        ?assertEqual(Expected, maps:get(<<"num_predict">>, maps:get(<<"options">>, Bounded)))
    end || {Input, Expected} <- [{-1,128}, {-2,128}, {999999,128}, {0,128}, {64,64}]],
    {ok, Defaulted} = ecai_ollama_client:bounded_native_request(#{<<"prompt">> => <<"hi">>}, Opts),
    ?assertEqual(128, maps:get(<<"num_predict">>, maps:get(<<"options">>, Defaulted))),
    ?assertEqual({error, invalid_native_options},
        ecai_ollama_client:bounded_native_request(#{<<"options">> => []}, Opts)),
    %% Trusted internal clients retain their established unlimited option.
    Internal = #{<<"options">> => #{<<"num_predict">> => -1}},
    ?assertEqual({ok, Internal}, ecai_ollama_client:bounded_native_request(Internal, #{})).

model_policy_cannot_raise_account_cap_test() ->
    Base = ecai_model_internals:defaults(),
    O = maps:get(<<"ollama">>, Base),
    Config = Base#{<<"ollama">> := O#{<<"max_output_tokens">> := 8192}},
    Snapshot = #{config => Config, kind => text, role => synthesis,
                 revision => 1, config_sha256 => <<"test">>},
    Lease = lease(#{max_output_tokens => 1024}),
    Opts = #{max_output_tokens => 256, enforce_node_limits => true,
             compute_request_scope => <<"account-request">>, model_internals_snapshot => Snapshot},
    Final = ecai_ollama_pool:client_opts(Lease, Opts),
    ?assertEqual(256, maps:get(max_output_tokens, Final)),
    ?assertEqual(128, maps:get(max_output_tokens,
        ecai_ollama_pool:client_opts(lease(#{max_output_tokens => 128}), Opts))),
    ?assertEqual(8192, maps:get(max_output_tokens,
        ecai_ollama_pool:client_opts(Lease, maps:remove(enforce_node_limits, Opts)))).

receipt_scope_isolation_test() ->
    Lease = lease(#{}),
    Request = fun(Scope) -> ecai_ollama_pool:inference_request_id(
        text, chat, <<"same prompt">>, Lease, #{compute_request_scope => Scope}) end,
    ?assertEqual(Request(<<"alice-request-1">>), Request(<<"alice-request-1">>)),
    ?assertNotEqual(Request(<<"alice-request-1">>), Request(<<"bob-request-1">>)),
    ?assertNotEqual(Request(<<"alice-request-1">>), Request(<<"alice-request-2">>)).

account_model_discovery_contract_test() ->
    Models = ecai_compute:account_models(#{<<"selected_connector">> => <<"my-claude">>,
        <<"connectors">> => [#{<<"id">> => <<"my-claude">>, <<"enabled">> => true,
            <<"provider">> => <<"anthropic">>, <<"model">> => <<"my-model">>}]}),
    ?assertEqual(3, length(Models)),
    [begin
        ?assert(lists:all(fun(K) -> maps:is_key(K, M) end,
            [name, backend_model, provider, profile, modified_at, digest, size, details, capabilities])),
        ?assertEqual(anthropic, maps:get(provider, M)),
        ?assertEqual(<<"my-model">>, maps:get(backend_model, M))
    end || M <- Models].

unauthenticated_cannot_enter_compute_test() ->
    [ ?assertEqual({error, authenticated_account_required},
        ecai_compute:execute(O, text, chat, <<"hello">>, #{}))
      || O <- [undefined, <<>>, <<"anonymous">>, <<"authenticated">>, <<"guest">>]].

lease(ClientOpts) -> #{client_opts => ClientOpts, provider => ollama,
    host => <<"node-private-host">>, port => 11434, transport => tcp,
    proxy => direct, model => <<"node-model">>}.
