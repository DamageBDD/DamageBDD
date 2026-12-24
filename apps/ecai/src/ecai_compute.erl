%% Account-facing inference boundary. Only authenticated server code supplies Owner.
%% Node maintenance continues to use ecai_ollama_pool directly.
-module(ecai_compute).
-export([execute/5, snapshot/1, resolve_model/2, models/1]).
-ifdef(TEST).
-export([bound_payload/3, account_models/1]).
-endif.

snapshot(Owner) ->
    case ecai_account_compute:snapshot(Owner) of
        {ok, S} -> {ok, S#{<<"billing">> => ecai_compute_meter:public_status(Owner)}};
        Error -> Error
    end.

execute(Owner, Kind, Role, Payload, Opts) when is_map(Opts) ->
    case valid_owner(Owner) of
        false -> {error, authenticated_account_required};
        true ->
            try execute_owned(Owner, Kind, Role, Payload, Opts)
            catch
                throw:Why when is_atom(Why) -> {error, Why};
                _:_ -> {error, compute_unavailable}
            end
    end.

execute_owned(Owner, Kind, Role, Payload0, Opts0) ->
    true = lists:member(Kind, [text, json, chat_messages, native_chat, native_generate]),
    true = lists:member(Role, [chat, synthesis, learning, audit, patch, bdd]),
    %% No endpoint, authentication, transport or retry controls from a request.
    Opts1 = maps:with([provider, model, system, temperature, format, max_output_tokens], Opts0),
    Max = output_limit(),
    Limit = bounded_tokens(maps:get(max_output_tokens, Opts1, Max), Max),
    Opts = Opts1#{max_output_tokens => Limit, cluster_attempts => 1,
                    enforce_node_limits => true},
    Payload = bound_payload(Kind, Payload0, Limit),
    case ecai_account_compute:checkout(Owner) of
        {ok, node} ->
            case node_available(Role, Opts) of
                false -> {error, node_compute_unavailable};
                true ->
                    Key = request_key(maps:get(idempotency_key, Opts0, undefined)),
                    Fingerprint = crypto:hash(sha256, term_to_binary(
                        {Kind, Role, Payload, Opts}, [deterministic])),
                    Scope = crypto:hash(sha256, term_to_binary({Owner, Key}, [deterministic])),
                    Fun = fun() ->
                        case invoke_node(Kind, Role, Payload,
                            Opts#{compute_request_scope => Scope}) of
                            {ok, _, _} = Success -> Success;
                            _ -> {error, inference_failed}
                        end
                    end,
                    metered(ecai_compute_meter:run(Owner, Key, Fingerprint, Fun))
            end;
        {ok, Lease, ClientOpts, Public} ->
            try
                AccountLimit = bounded_tokens(maps:get(max_output_tokens, ClientOpts, Limit), Limit),
                %% Registry owns model, endpoint and key. Explicit node-model pins
                %% cannot redirect an account connector to another destination.
                Safe = maps:merge(maps:with([system, temperature, format], Opts), ClientOpts),
                Result = invoke_account(Kind, bound_payload(Kind, Payload, AccountLimit),
                    Safe#{max_output_tokens => AccountLimit, enforce_node_limits => true}),
                case Result of
                    {ok, Value, Meta} -> {ok, Value, maps:merge(Meta, Public#{
                        billing => #{currency => <<"DAMAGE">>, charged_units => 0,
                                     payer => <<"provider_account">>}})};
                    {error, _} -> {error, account_provider_failed}
                end
            after ecai_account_compute:release(Lease) end;
        Error -> Error
    end.

metered({ok, {ok, Value, Meta}, Billing}) ->
    {ok, Value, Meta#{compute_scope => node, billing => Billing}};
metered({ok, {error, _}, Billing}) ->
    {error, {compute_failed, inference_failed, Billing}};
metered({error, _} = Error) -> Error;
metered(_) -> {error, compute_unavailable}.

invoke_node(text, R, P, O) -> ecai_ollama_pool:generate_text(R, P, O);
invoke_node(json, R, P, O) -> ecai_ollama_pool:generate_json(R, P, O);
invoke_node(chat_messages, R, P, O) -> ecai_ollama_pool:chat_messages(R, P, O);
invoke_node(native_chat, R, P, O) -> ecai_ollama_pool:native_chat(R, P, O);
invoke_node(native_generate, R, P, O) -> ecai_ollama_pool:native_generate(R, P, O).

invoke_account(text, P, O) -> ecai_ollama_client:generate_text_with_meta(P, O);
invoke_account(json, P, O) -> ecai_ollama_client:generate_json_with_meta(P, O);
invoke_account(chat_messages, P, O) -> ecai_ollama_client:evaluation_chat_with_meta(P, O);
invoke_account(native_chat, P, O) -> ecai_ollama_client:native_chat_with_meta(P, O);
invoke_account(native_generate, P, O) -> ecai_ollama_client:native_generate_with_meta(P, O).

bound_payload(Kind, P, _Limit) when Kind =:= native_chat; Kind =:= native_generate ->
    %% Keep provider-neutral native payloads intact. Ollama adds its native
    %% output cap only after routing; Anthropic rejects Ollama's options map.
    true = is_map(P),
    true = is_map(maps:get(<<"options">>, P, #{})),
    P;
bound_payload(_, P, _) -> P.

output_limit() ->
    case application:get_env(ecai, compute_max_output_tokens, 4096) of
        N when is_integer(N), N > 0, N =< 32768 -> N;
        _ -> throw(invalid_compute_tariff)
    end.
bounded_tokens(N, Max) when is_integer(N), N > 0 -> min(N, Max);
bounded_tokens(_, Max) -> Max.

request_key(undefined) -> binary:encode_hex(crypto:strong_rand_bytes(24));
request_key(K) when is_binary(K), byte_size(K) >= 1, byte_size(K) =< 128 -> K;
request_key(_) -> throw(invalid_idempotency_key).

valid_owner(O) -> is_binary(O) andalso byte_size(O) > 0 andalso byte_size(O) =< 256
    andalso not lists:member(O, [<<"anonymous">>, <<"authenticated">>, <<"guest">>]).

node_available(Role, Opts) ->
    try ecai_ollama_pool:status() of
        #{nodes := Ns} -> lists:any(fun(N) ->
            Provider = maps:get(provider, Opts, any), Model = maps:get(model, Opts, undefined),
            Models = maps:get(configured_models, N, all),
            maps:get(enabled, N, true) andalso maps:get(health, N, unknown) =/= down
                andalso lists:member(Role, maps:get(roles, N, []))
                andalso (Provider =:= any orelse Provider =:= maps:get(provider, N))
                andalso (Model =:= undefined orelse Models =:= all
                    orelse lists:member(Model, Models))
        end, Ns);
        _ -> false
    catch _:_ -> false end.

resolve_model(Owner, PublicModel) ->
    case [M || M <- models(Owner), maps:get(name, M) =:= PublicModel] of
        [M | _] -> {ok, M};
        [] -> {error, model_not_found}
    end.

models(Owner) ->
    case valid_owner(Owner) of
        false -> ecai_ollama_model_registry:list();
        true ->
            try ecai_account_compute:snapshot(Owner) of
                {ok, #{<<"mode">> := <<"node">>}} -> ecai_ollama_model_registry:list();
                {ok, S} -> account_models(S);
                _ -> []
            catch _:_ -> [] end
    end.

account_models(S) ->
    Id = maps:get(<<"selected_connector">>, S),
    case [C || C <- maps:get(<<"connectors">>, S), maps:get(<<"id">>, C) =:= Id,
               maps:get(<<"enabled">>, C)] of
        [C] ->
            Model = maps:get(<<"model">>, C),
            Provider = case maps:get(<<"provider">>, C) of
                <<"openai">> -> openai; <<"anthropic">> -> anthropic;
                <<"gemini">> -> gemini; <<"ollama">> -> ollama
            end,
            Base = #{name => Model, backend_model => Model, provider => Provider,
                profile => passthrough, digest => <<>>, size => 0,
                modified_at => <<"1970-01-01T00:00:00Z">>,
                details => #{}, capabilities => [<<"completion">>]},
            [Base, Base#{name => <<"ecai/chat:latest">>, profile => rag},
                   Base#{name => <<"ecai/code:latest">>, profile => code}];
        _ -> []
    end.
