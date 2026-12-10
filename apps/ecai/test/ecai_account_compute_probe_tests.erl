-module(ecai_account_compute_probe_tests).
-include_lib("eunit/include/eunit.hrl").
-export([encrypt_store/3, retrieve_decrypt/2, sync/0, probe/1]).

probe_test_() ->
    {foreach, fun setup/0, fun cleanup/1,
        [fun(C) -> ?_test(saved_connection_only(C)) end,
         fun(C) -> ?_test(owner_isolation(C)) end,
         fun(C) -> ?_test(invalid_or_stale_never_network(C)) end,
         fun(C) -> ?_test(credential_and_endpoint_revocation(C)) end,
         fun(C) -> ?_test(provider_errors_redacted(C)) end,
         fun(C) -> ?_test(update_during_network_is_stale(C)) end,
         fun(C) -> ?_test(capacity_and_rate_limit(C)) end,
         fun(C) -> ?_test(caller_death_releases_probe(C)) end,
         fun(C) -> ?_test(draft_models_do_not_save_credentials(C)) end,
         fun(C) -> ?_test(draft_reuses_only_owner_saved_destination(C)) end,
         fun(C) -> ?_test(draft_supplied_key_is_independent(C)) end,
         fun(C) -> ?_test(draft_rejects_invalid_requests(C)) end,
         fun(C) -> ?_test(draft_keyless_endpoint_is_explicit(C)) end,
         fun(C) -> ?_test(draft_can_change_keyless_destination(C)) end,
         fun(C) -> ?_test(draft_update_during_network_is_stale(C)) end,
         fun(C) -> ?_test(draft_endpoint_revoked_during_network(C)) end,
         fun(C) -> ?_test(draft_saved_key_revoked_during_network(C)) end,
         fun(C) -> ?_test(draft_shares_probe_limits(C)) end,
         fun(C) -> ?_test(draft_caller_death_releases_worker(C)) end,
         fun(C) -> ?_test(draft_provider_errors_are_redacted(C)) end]}.

setup() ->
    Dir = filename:join("/tmp", "ecai-probe-tests-" ++
        integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "keep")),
    Path = filename:join(Dir, "settings.dets"),
    _ = ets:new(?MODULE, [named_table, public, set]),
    ets:insert(?MODULE, [{calls, 0}, {mode, success}]),
    {ok, Pid} = ecai_account_compute:start_link(#{path => Path,
        vault_module => ?MODULE, probe_client_module => ?MODULE}),
    unlink(Pid),
    #{path => Path, dir => Dir}.
cleanup(#{path := Path, dir := Dir}) ->
    catch gen_server:stop(ecai_account_compute),
    catch ets:delete(?MODULE),
    application:unset_env(ecai, account_compute_max_inflight),
    application:unset_env(ecai, account_compute_ollama_endpoints),
    file:delete(Path), file:del_dir(Dir).

encrypt_store(Scope, Ref, Key) -> ets:insert(?MODULE, {{Scope, Ref}, Key}), ok.
retrieve_decrypt(Scope, Ref) ->
    case ets:lookup(?MODULE, {Scope, Ref}) of
        [{{Scope, Ref}, Key}] -> {ok, Key}; _ -> {error, not_found}
    end.
sync() -> ok.

%% The only provider function implemented by this fake is read-only discovery.
%% Generation, payment or any other provider method cannot silently succeed.
probe(Opts) ->
    ets:update_counter(?MODULE, calls, 1),
    ets:insert(?MODULE, {last_options, Opts}),
    case ets:lookup_element(?MODULE, mode, 2) of
        success -> {ok, #{models => #{<<"saved-model">> => #{private_metadata => hidden}}}};
        missing -> {ok, #{models => #{<<"another-model">> => #{}}}};
        catalogue -> {ok, #{models => #{<<"qwen3:32b">> => #{owner => <<"private">>},
            <<"example:latest">> => #{}, <<"cloud-exact-id">> => #{}}}};
        hold ->
            Test = ets:lookup_element(?MODULE, controller, 2),
            Test ! {probe_entered, self()},
            receive continue -> {ok, #{models => #{<<"saved-model">> => #{}}}} end;
        {error, Reason} -> {error, Reason}
    end.

connector() -> #{<<"id">> => <<"provider">>, <<"provider">> => <<"openai">>,
    <<"model">> => <<"saved-model">>, <<"enabled">> => true,
    <<"api_key">> => <<"test-secret-never-public">>}.
body(C) -> #{<<"revision">> => 0, <<"mode">> => <<"node">>,
    <<"selected_connector">> => <<>>, <<"connectors">> => [C]}.
save(Owner) -> ecai_account_compute:update(Owner, body(connector())).
calls() -> ets:lookup_element(?MODULE, calls, 2).

saved_connection_only(_) ->
    Owner = <<"saved-owner">>,
    {ok, Before} = ecai_account_compute:update(Owner,
        body((connector())#{<<"enabled">> := false})),
    {ok, Result} = ecai_account_compute:probe(Owner, <<"provider">>, 1),
    ?assertMatch(#{id := <<"provider">>, revision := 1,
        models := [<<"saved-model">>], default_model_available := true,
        generation_tested := false}, Result),
    ?assert(is_integer(maps:get(elapsed_ms, Result))),
    ?assertEqual(nomatch, binary:match(term_to_binary(Result), <<"test-secret">>)),
    ?assertEqual(nomatch, binary:match(term_to_binary(Result), <<"private_metadata">>)),
    ?assertEqual({ok, Before}, ecai_account_compute:snapshot(Owner)),
    ?assertMatch(#{auth := #{token := <<"test-secret-never-public">>},
        host := "api.openai.com", model := <<"saved-model">>, health_timeout := 8000,
        connect_timeout := 3000, max_response_bytes := 1048576},
        ets:lookup_element(?MODULE, last_options, 2)),
    ?assertEqual(1, calls()),
    ?assertEqual({ok, node}, ecai_account_compute:checkout(Owner)).

owner_isolation(_) ->
    {ok, _} = save(<<"alice">>),
    ?assertEqual({error, connector_not_found},
        ecai_account_compute:probe(<<"bob">>, <<"provider">>, 0)),
    ?assertEqual(0, calls()),
    {ok, _} = ecai_account_compute:update(<<"bob">>,
        body((connector())#{<<"api_key">> := <<"bob-own-secret">>})),
    {ok, _} = ecai_account_compute:probe(<<"bob">>, <<"provider">>, 1),
    ?assertMatch(#{auth := #{token := <<"bob-own-secret">>}},
        ets:lookup_element(?MODULE, last_options, 2)),
    {ok, _} = ecai_account_compute:probe(<<"alice">>, <<"provider">>, 1),
    ?assertMatch(#{auth := #{token := <<"test-secret-never-public">>}},
        ets:lookup_element(?MODULE, last_options, 2)).

invalid_or_stale_never_network(_) ->
    {ok, _} = save(<<"owner">>),
    ?assertEqual({error, authenticated_account_required},
        ecai_account_compute:probe(<<"guest">>, <<"provider">>, 0)),
    ?assertEqual({error, stale_revision},
        ecai_account_compute:probe(<<"owner">>, <<"provider">>, 0)),
    ?assertEqual({error, invalid_probe},
        ecai_account_compute:probe(<<"owner">>, <<"provider">>, -1)),
    ?assertEqual({error, connector_not_found},
        ecai_account_compute:probe(<<"owner">>, <<"not-saved">>, 1)),
    ?assertEqual(0, calls()).

credential_and_endpoint_revocation(_) ->
    Owner = <<"owner">>, {ok, _} = save(Owner),
    [ets:delete(?MODULE, K) || {K = {{agent, O, <<"compute">>}, _}, _} <- ets:tab2list(?MODULE), O =:= Owner],
    ?assertEqual({error, account_credential_unavailable},
        ecai_account_compute:probe(Owner, <<"provider">>, 1)),
    application:set_env(ecai, account_compute_ollama_endpoints,
        [#{host => <<"approved.example">>, port => 443, transport => tls, requires_key => false}]),
    {ok, _} = ecai_account_compute:update(<<"ollama-owner">>,
        body((maps:remove(<<"api_key">>, connector()))#{<<"provider">> := <<"ollama">>,
            <<"host">> => <<"approved.example">>})),
    application:unset_env(ecai, account_compute_ollama_endpoints),
    ?assertEqual({error, account_endpoint_not_allowed},
        ecai_account_compute:probe(<<"ollama-owner">>, <<"provider">>, 1)),
    ?assertEqual(0, calls()).

provider_errors_redacted(_) ->
    Cases = [{{openai_http_status, 401, <<"test-secret-never-public">>}, connection_auth_failed},
             {{anthropic_http_status, 403}, connection_auth_failed},
             {{ollama_request_failed, timeout}, connection_timeout},
             {{openai_request_failed, {econnrefused, <<"private-host">>}}, connection_unreachable}],
    [begin
        Owner = atom_to_binary(Expected, utf8),
        Unique = <<Owner/binary, (integer_to_binary(N))/binary>>,
        {ok, _} = save(Unique), ets:insert(?MODULE, {mode, {error, Reason}}),
        ?assertEqual({error, Expected}, ecai_account_compute:probe(Unique, <<"provider">>, 1))
    end || {N, {Reason, Expected}} <- lists:zip(lists:seq(1, length(Cases)), Cases)],
    {ok, _} = save(<<"missing-model">>), ets:insert(?MODULE, {mode, missing}),
    ?assertMatch({ok, #{default_model_available := false, generation_tested := false}},
        ecai_account_compute:probe(<<"missing-model">>, <<"provider">>, 1)).

hold(Owner) ->
    ets:insert(?MODULE, [{mode, hold}, {controller, self()}]),
    Parent = self(), Caller = spawn(fun() ->
        Parent ! {answer, ecai_account_compute:probe(Owner, <<"provider">>, 1)} end),
    Worker = receive {probe_entered, P} -> P after 1000 -> error(no_probe_worker) end,
    {Caller, Worker}.
answer() -> receive {answer, Result} -> Result after 1000 -> error(no_probe_reply) end.

update_during_network_is_stale(_) ->
    Owner = <<"owner">>, {ok, Snapshot} = save(Owner),
    {_, Worker} = hold(Owner),
    %% Settings calls remain responsive while the provider is in flight.
    {ok, New} = ecai_account_compute:update(Owner, Snapshot),
    ?assertEqual(2, maps:get(<<"revision">>, New)),
    Worker ! continue,
    ?assertEqual({error, stale_revision}, answer()),
    ?assertEqual({ok, New}, ecai_account_compute:snapshot(Owner)).

capacity_and_rate_limit(_) ->
    Owner = <<"owner">>,
    {ok, _} = ecai_account_compute:update(Owner,
        (body(connector()))#{<<"mode">> := <<"account">>, <<"selected_connector">> := <<"provider">>}),
    application:set_env(ecai, account_compute_max_inflight, 1),
    {ok, Lease, _, _} = ecai_account_compute:checkout(Owner),
    ?assertEqual({error, account_compute_busy}, ecai_account_compute:probe(Owner, <<"provider">>, 1)),
    ok = ecai_account_compute:release(Lease),
    {_, Worker} = hold(Owner),
    ?assertEqual({error, account_compute_busy}, ecai_account_compute:checkout(Owner)),
    ?assertEqual({error, account_compute_busy}, ecai_account_compute:probe(Owner, <<"provider">>, 1)),
    Worker ! continue, ?assertMatch({ok, _}, answer()),
    ?assertEqual({error, connection_test_rate_limited},
        ecai_account_compute:probe(Owner, <<"provider">>, 1)),
    {ok, Next, _, _} = ecai_account_compute:checkout(Owner),
    ok = ecai_account_compute:release(Next).

caller_death_releases_probe(_) ->
    Owner = <<"owner">>,
    {ok, _} = ecai_account_compute:update(Owner,
        (body(connector()))#{<<"mode">> := <<"account">>, <<"selected_connector">> := <<"provider">>}),
    application:set_env(ecai, account_compute_max_inflight, 1),
    {Caller, Worker} = hold(Owner), M = monitor(process, Worker),
    exit(Caller, kill),
    receive {'DOWN', M, process, Worker, _} -> ok after 1000 -> error(orphan_probe) end,
    {ok, Lease, _, _} = ecai_account_compute:checkout(Owner),
    ok = ecai_account_compute:release(Lease).

draft() -> #{<<"revision">> => 0, <<"connector">> => #{<<"id">> => <<"provider">>,
    <<"provider">> => <<"openai">>, <<"host">> => <<"api.openai.com">>,
    <<"port">> => 443, <<"transport">> => <<"tls">>,
    <<"api_key">> => <<"transient-draft-secret">>}}.
draft_without_key(Revision) ->
    B = draft(), B#{<<"revision">> := Revision,
        <<"connector">> := maps:remove(<<"api_key">>, maps:get(<<"connector">>, B))}.
vault_entries() -> [Entry || Entry = {{{agent, _, <<"compute">>}, _}, _} <- ets:tab2list(?MODULE)].

draft_models_do_not_save_credentials(_) ->
    Owner = <<"new-owner">>, {ok, Before} = ecai_account_compute:snapshot(Owner),
    ets:insert(?MODULE, {mode, catalogue}),
    {ok, Result} = ecai_account_compute:models(Owner, draft()),
    ?assertMatch(#{id := <<"provider">>, revision := 0, generation_tested := false,
        models := [<<"cloud-exact-id">>, <<"example:latest">>, <<"qwen3:32b">>]}, Result),
    ?assertNot(maps:is_key(default_model_available, Result)),
    ?assertEqual(nomatch, binary:match(term_to_binary(Result), <<"transient-draft-secret">>)),
    ?assertEqual(nomatch, binary:match(term_to_binary(Result), <<"private">>)),
    ?assertEqual({ok, Before}, ecai_account_compute:snapshot(Owner)),
    ?assertEqual([], vault_entries()),
    Opts = ets:lookup_element(?MODULE, last_options, 2),
    ?assertMatch(#{auth := #{token := <<"transient-draft-secret">>}, proxy := direct,
        host := "api.openai.com", health_timeout := 8000, max_response_bytes := 1048576}, Opts),
    ?assertNot(maps:is_key(model, Opts)),
    ?assertEqual({ok, node}, ecai_account_compute:checkout(Owner)).

draft_reuses_only_owner_saved_destination(_) ->
    {ok, Before} = save(<<"alice">>),
    ?assertEqual({error, credential_required},
        ecai_account_compute:models(<<"bob">>, draft_without_key(0))),
    B = draft_without_key(1), C = maps:get(<<"connector">>, B),
    ?assertEqual({error, credential_destination_changed}, ecai_account_compute:models(<<"alice">>,
        B#{<<"connector">> := C#{<<"provider">> := <<"anthropic">>,
                                <<"host">> := <<"api.anthropic.com">>}})),
    ?assertEqual({error, credential_required}, ecai_account_compute:models(<<"alice">>,
        B#{<<"connector">> := C#{<<"id">> := <<"different-id">>}})),
    ?assertEqual(0, calls()),
    {ok, _} = ecai_account_compute:models(<<"alice">>, B),
    ?assertMatch(#{auth := #{token := <<"test-secret-never-public">>}},
        ets:lookup_element(?MODULE, last_options, 2)),
    ?assertEqual({ok, Before}, ecai_account_compute:snapshot(<<"alice">>)),
    {ok, _} = save(<<"blank-owner">>),
    {ok, _} = ecai_account_compute:models(<<"blank-owner">>,
        B#{<<"connector">> := C#{<<"api_key">> => <<>>}}),
    ?assertEqual(2, length(vault_entries())).

draft_supplied_key_is_independent(_) ->
    Owner = <<"saved-owner">>, {ok, Before} = save(Owner), OldVault = vault_entries(),
    B = draft(), C = maps:get(<<"connector">>, B),
    {ok, _} = ecai_account_compute:models(Owner, B#{<<"revision">> := 1,
        <<"connector">> := C#{<<"provider">> := <<"anthropic">>,
                                <<"host">> := <<"api.anthropic.com">>}}),
    ?assertMatch(#{auth := #{token := <<"transient-draft-secret">>}, provider := anthropic},
        ets:lookup_element(?MODULE, last_options, 2)),
    ?assertEqual(OldVault, vault_entries()),
    ?assertEqual({ok, Before}, ecai_account_compute:snapshot(Owner)).

draft_rejects_invalid_requests(_) ->
    B = draft(), C = maps:get(<<"connector">>, B),
    Cases = [{B#{<<"owner">> => <<"other">>}, unexpected_fields},
        {B#{<<"revision">> := -1}, invalid_model_discovery},
        {B#{<<"revision">> := 1}, stale_revision},
        {B#{<<"connector">> := C#{<<"model">> => <<"manual-model">>}}, unexpected_connector_fields},
        {B#{<<"connector">> := maps:remove(<<"host">>, C)}, unexpected_connector_fields},
        {B#{<<"connector">> := C#{<<"host">> := <<"127.0.0.1">>}}, account_endpoint_not_allowed},
        {B#{<<"connector">> := C#{<<"transport">> := <<"tcp">>}}, account_endpoint_not_allowed},
        {B#{<<"connector">> := C#{<<"api_key">> := <<"short">>}}, invalid_api_key},
        {B#{<<"connector">> := C#{<<"api_key">> := <<"line\nbreak-secret">>}}, invalid_text}],
    [?assertEqual({error, Why}, ecai_account_compute:models(<<"owner">>, Body)) || {Body,Why} <- Cases],
    ?assertEqual({error, authenticated_account_required}, ecai_account_compute:models(<<"guest">>, B)),
    ?assertEqual(0, calls()), ?assertEqual([], vault_entries()).

keyless_draft() ->
    B = draft_without_key(0), C = maps:get(<<"connector">>, B),
    B#{<<"connector">> := C#{<<"provider">> := <<"ollama">>,
        <<"host">> := <<"approved.example">>}}.
allow_keyless() -> application:set_env(ecai, account_compute_ollama_endpoints,
    [#{host => <<"approved.example">>, port => 443, transport => tls, requires_key => false}]).

draft_keyless_endpoint_is_explicit(_) ->
    B = keyless_draft(),
    ?assertEqual({error, account_endpoint_not_allowed}, ecai_account_compute:models(<<"owner">>, B)),
    allow_keyless(),
    {ok, _} = ecai_account_compute:models(<<"owner">>, B),
    ?assertMatch(#{provider := ollama, host := "approved.example", auth := none},
        ets:lookup_element(?MODULE, last_options, 2)),
    ?assertEqual([], vault_entries()).

draft_can_change_keyless_destination(_) ->
    application:set_env(ecai, account_compute_ollama_endpoints,
        [#{host => H, port => 443, transport => tls, requires_key => false}
         || H <- [<<"approved.example">>, <<"other-approved.example">>]]),
    C = (maps:remove(<<"api_key">>, connector()))#{<<"provider">> := <<"ollama">>,
        <<"host">> => <<"approved.example">>},
    {ok, Before} = ecai_account_compute:update(<<"owner">>, body(C)),
    B = keyless_draft(), D = maps:get(<<"connector">>, B),
    {ok, _} = ecai_account_compute:models(<<"owner">>, B#{<<"revision">> := 1,
        <<"connector">> := D#{<<"host">> := <<"other-approved.example">>}}),
    ?assertMatch(#{host := "other-approved.example", auth := none},
        ets:lookup_element(?MODULE, last_options, 2)),
    ?assertEqual({ok, Before}, ecai_account_compute:snapshot(<<"owner">>)),
    ?assertEqual([], vault_entries()).

hold_models(Owner, B) ->
    ets:insert(?MODULE, [{mode, hold}, {controller, self()}]),
    Parent = self(), Caller = spawn(fun() ->
        Parent ! {answer, ecai_account_compute:models(Owner, B)} end),
    Worker = receive {probe_entered, P} -> P after 1000 -> error(no_models_worker) end,
    {Caller, Worker}.

draft_update_during_network_is_stale(_) ->
    Owner = <<"owner">>, {_, Worker} = hold_models(Owner, draft()),
    ?assertEqual(nomatch, binary:match(term_to_binary(sys:get_state(ecai_account_compute)),
        <<"transient-draft-secret">>)),
    {ok, _} = save(Owner), Worker ! continue,
    ?assertEqual({error, stale_revision}, answer()),
    ?assertEqual(1, length(vault_entries())).

draft_endpoint_revoked_during_network(_) ->
    allow_keyless(), {_, Worker} = hold_models(<<"owner">>, keyless_draft()),
    application:unset_env(ecai, account_compute_ollama_endpoints), Worker ! continue,
    ?assertEqual({error, account_endpoint_not_allowed}, answer()).

draft_saved_key_revoked_during_network(_) ->
    Owner = <<"owner">>, {ok, _} = save(Owner),
    {_, Worker} = hold_models(Owner, draft_without_key(1)),
    [ets:delete(?MODULE, K) || {K,_} <- vault_entries()], Worker ! continue,
    ?assertEqual({error, account_credential_unavailable}, answer()).

draft_shares_probe_limits(_) ->
    Owner = <<"owner">>, {ok, _} = save(Owner),
    {_, Worker} = hold_models(Owner, draft_without_key(1)),
    ?assertEqual({error, account_compute_busy}, ecai_account_compute:probe(Owner, <<"provider">>, 1)),
    ?assertEqual({error, account_compute_busy}, ecai_account_compute:models(Owner, draft_without_key(1))),
    Worker ! continue, ?assertMatch({ok, _}, answer()),
    ?assertEqual({error, connection_test_rate_limited},
        ecai_account_compute:probe(Owner, <<"provider">>, 1)).

draft_caller_death_releases_worker(_) ->
    {Caller, Worker} = hold_models(<<"owner">>, draft()), M = monitor(process, Worker),
    exit(Caller, kill),
    receive {'DOWN', M, process, Worker, _} -> ok after 1000 -> error(orphan_models_worker) end,
    ?assertEqual(#{}, maps:get(probes, sys:get_state(ecai_account_compute))),
    ?assertEqual([], vault_entries()).

draft_provider_errors_are_redacted(_) ->
    ets:insert(?MODULE, {mode, {error, {openai_http_status, 401,
        <<"transient-draft-secret-and-provider-body">>}}}),
    ?assertEqual({error, connection_auth_failed}, ecai_account_compute:models(<<"owner">>, draft())),
    ?assertEqual([], vault_entries()).
