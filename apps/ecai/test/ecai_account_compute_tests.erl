-module(ecai_account_compute_tests).
-include_lib("eunit/include/eunit.hrl").
-export([encrypt_store/3, retrieve_decrypt/2, sync/0]).

account_compute_test_() ->
    {setup, fun setup/0, fun cleanup/1,
     fun(Ctx) -> [?_test(isolation_and_persistence(Ctx)),
                  ?_test(credential_destination_protection(Ctx)),
                  ?_test(vault_isolation_and_failure(Ctx)),
                  ?_test(no_implicit_node_endpoint(Ctx)),
                  ?_test(lease_limits_and_owner_exit(Ctx))] end}.

setup() ->
    Dir = filename:join("/tmp", "ecai-account-compute-tests-" ++
                        integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, "keep")),
    Path = filename:join(Dir, "settings.dets"),
    _ = ets:new(?MODULE, [named_table, public, set]),
    {ok, Pid} = ecai_account_compute:start_link(#{path => Path, vault_module => ?MODULE}),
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

body(Revision, Id, Cs) -> #{<<"revision">> => Revision, <<"mode">> => <<"account">>,
    <<"selected_connector">> => Id, <<"connectors">> => Cs}.
connector(Id) -> #{<<"id">> => Id, <<"provider">> => <<"openai">>,
    <<"model">> => <<"model-test">>, <<"enabled">> => true,
    <<"api_key">> => <<"unit-test-secret-never-public">>}.

isolation_and_persistence(#{path := Path}) ->
    A = <<"owner-a">>, B = <<"owner-b">>, Id = <<"same-id">>,
    ?assertEqual({ok, node}, ecai_account_compute:checkout(A)),
    {ok, First} = ecai_account_compute:update(A, body(0, Id, [connector(Id)])),
    ?assertEqual(1, maps:get(<<"revision">>, First)),
    ?assertEqual(nomatch, binary:match(term_to_binary(First), <<"unit-test-secret">>)),
    ?assertEqual(nomatch, binary:match(term_to_binary(First), <<"credential_ref">>)),
    {ok, Bob} = ecai_account_compute:snapshot(B),
    ?assertEqual([], maps:get(<<"connectors">>, Bob)),
    ?assertEqual({ok, node}, ecai_account_compute:checkout(B)),
    ?assertEqual({error, stale_revision}, ecai_account_compute:update(A, body(0, Id, []))),
    {ok, L, Opts, Meta} = ecai_account_compute:checkout(A),
    ?assertMatch(#{auth := #{type := bearer, token := <<"unit-test-secret-never-public">>}}, Opts),
    ?assertMatch(#{scope := account, connector_id := Id}, Meta),
    ok = ecai_account_compute:release(L),
    {ok, Bytes} = file:read_file(Path),
    ?assertEqual(nomatch, binary:match(Bytes, <<"unit-test-secret-never-public">>)),
    ok = gen_server:stop(ecai_account_compute),
    {ok, Pid} = ecai_account_compute:start_link(#{path => Path, vault_module => ?MODULE}),
    unlink(Pid),
    ?assertEqual({ok, First}, ecai_account_compute:snapshot(A)),
    %% Public snapshots are safe to roundtrip without revealing vault names.
    {ok, _} = ecai_account_compute:update(A, First),
    ?assertEqual({error, authenticated_account_required}, ecai_account_compute:checkout(<<"anonymous">>)).

credential_destination_protection(_) ->
    Owner = <<"owner-dest">>, Id = <<"dest">>,
    {ok, Snap} = ecai_account_compute:update(Owner, body(0, Id, [connector(Id)])),
    [C] = maps:get(<<"connectors">>, Snap),
    New = C#{<<"provider">> => <<"anthropic">>, <<"host">> => <<"api.anthropic.com">>},
    ?assertEqual({error, credential_destination_changed},
        ecai_account_compute:update(Owner, body(1, Id, [New]))),
    ?assertEqual({error, unexpected_connector_fields},
        ecai_account_compute:update(Owner, body(1, Id, [C#{<<"credential_ref">> => <<"node-key">>}]))),
    ?assertEqual({error, unexpected_connector_fields},
        ecai_account_compute:update(Owner, body(1, Id, [C#{<<"api_key_env">> => <<"OPENAI_API_KEY">>}]))),
    ?assertEqual({error, selected_connector_unavailable},
        ecai_account_compute:update(Owner, body(1, Id, [C#{<<"enabled">> => false}]))),
    ?assertEqual({error, duplicate_connector_id},
        ecai_account_compute:update(Owner, body(1, Id, [C, C]))),
    {ok, _} = ecai_account_compute:update(Owner,
        body(1, Id, [New#{<<"api_key">> => <<"new-anthropic-key">>}])).

vault_isolation_and_failure(_) ->
    A = <<"vault-owner-a">>, B = <<"vault-owner-b">>, Id = <<"shared-id">>,
    {ok, _} = ecai_account_compute:update(A, body(0, Id, [connector(Id)])),
    {ok, _} = ecai_account_compute:update(B, body(0, Id,
        [(connector(Id))#{<<"api_key">> => <<"other-account-key">>}])),
    {ok, L1, #{auth := #{token := Key1}}, _} = ecai_account_compute:checkout(A),
    {ok, L2, #{auth := #{token := Key2}}, _} = ecai_account_compute:checkout(B),
    ?assertNotEqual(Key1, Key2),
    ok = ecai_account_compute:release(L1), ok = ecai_account_compute:release(L2),
    %% Losing a selected account credential must never run node compute.
    [ets:delete(?MODULE, K) || {K = {{agent, Owner, <<"compute">>}, _}, _} <- ets:tab2list(?MODULE),
                            Owner =:= A],
    ?assertEqual({error, account_credential_unavailable}, ecai_account_compute:checkout(A)),
    {ok, L3, #{auth := #{token := Key2}}, _} = ecai_account_compute:checkout(B),
    ok = ecai_account_compute:release(L3).

no_implicit_node_endpoint(_) ->
    Owner = <<"owner-endpoint">>, Id = <<"local">>,
    C = #{<<"id">> => Id, <<"provider">> => <<"ollama">>, <<"enabled">> => true,
          <<"model">> => <<"test">>, <<"host">> => <<"127.0.0.1">>,
          <<"port">> => 11434, <<"transport">> => <<"tcp">>},
    ?assertEqual({error, account_endpoint_not_allowed},
        ecai_account_compute:update(Owner, body(0, Id, [C]))),
    application:set_env(ecai, account_compute_ollama_endpoints,
        [#{host => <<"127.0.0.1">>, port => 11434, transport => tcp, requires_key => false}]),
    {ok, _} = ecai_account_compute:update(Owner, body(0, Id, [C])),
    {ok, L, #{auth := none}, _} = ecai_account_compute:checkout(Owner),
    ok = ecai_account_compute:release(L),
    application:unset_env(ecai, account_compute_ollama_endpoints),
    %% Revoked operator permissions apply to previously saved connectors too.
    ?assertEqual({error, account_endpoint_not_allowed}, ecai_account_compute:checkout(Owner)).

lease_limits_and_owner_exit(_) ->
    Owner = <<"owner-leases">>, Id = <<"lease">>,
    {ok, _} = ecai_account_compute:update(Owner, body(0, Id, [connector(Id)])),
    application:set_env(ecai, account_compute_max_inflight, 1),
    Parent = self(),
    Worker = spawn(fun() ->
        {ok, Lease, _, _} = ecai_account_compute:checkout(Owner),
        Parent ! {lease, Lease}, receive stop -> ok end
    end),
    Lease = receive {lease, Ref} -> Ref after 1000 -> error(no_lease) end,
    ?assertEqual({error, account_compute_busy}, ecai_account_compute:checkout(Owner)),
    ?assertEqual({error, lease_not_owned}, ecai_account_compute:release(Lease)),
    M = monitor(process, Worker), Worker ! stop,
    receive {'DOWN', M, process, Worker, _} -> ok after 1000 -> error(worker_alive) end,
    %% Synchronize with DOWN delivery without depending on scheduling order.
    {ok, Next, _, _} = retry_checkout(Owner, 100),
    ok = ecai_account_compute:release(Next),
    application:unset_env(ecai, account_compute_max_inflight).
retry_checkout(_, 0) -> error(lease_not_reclaimed);
retry_checkout(Owner, N) ->
    case ecai_account_compute:checkout(Owner) of
        {error, account_compute_busy} -> receive after 1 -> retry_checkout(Owner, N - 1) end;
        Other -> Other
    end.
