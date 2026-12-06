%% Offline unit tests. Run in the real checkout: rebar3 eunit --module=damage_jabber_tests
-module(damage_jabber_tests).
-include_lib("eunit/include/eunit.hrl").

localpart_test_() ->
    [?_assertEqual(<<"alice-123">>, damage_jabber:localpart(<<"alice-123">>)),
     ?_assertThrow({bridge_error, invalid_localpart}, damage_jabber:localpart(<<"Alice">>)),
     ?_assertThrow({bridge_error, invalid_localpart}, damage_jabber:localpart(<<"a@host">>)),
     ?_assertThrow({bridge_error, invalid_localpart}, damage_jabber:localpart(<<"ab">>)),
     ?_assertThrow({bridge_error, reserved_localpart}, damage_jabber:localpart(<<"ecai">>))].

policy_test_() ->
    D = desired(),
    [?_assert(damage_jabber:allowed(D, xmpp)),
     ?_assert(damage_jabber:allowed(D, knowledge)),
     ?_assert(damage_jabber:allowed(D, chat)),
     ?_assertNot(damage_jabber:allowed(D#{operator_blocked := true}, xmpp)),
     ?_assertNot(damage_jabber:allowed(D#{owner_enabled := false}, chat)),
     ?_assertNot(damage_jabber:allowed(D#{revoked := true}, knowledge)),
     ?_assertNot(damage_jabber:allowed(D#{capabilities := 1}, knowledge)),
     ?_assertNot(damage_jabber:fresh(#{checked_at => 0})),
     ?_assertNot(damage_jabber:fresh(#{checked_at => damage_jabber:now() + 10}))].

origin_test_() ->
    Origin = <<"https://damage.example.org">>,
    H = #{origin => Origin, csrf => <<"1">>},
    [?_assertEqual(ok, damage_jabber_http:guard_origin(cookie, <<"POST">>, H, Origin)),
     ?_assertEqual({error, csrf_rejected}, damage_jabber_http:guard_origin(cookie, <<"POST">>, #{}, Origin)),
     ?_assertEqual({error, csrf_rejected}, damage_jabber_http:guard_origin(cookie, <<"POST">>, #{origin => Origin}, Origin)),
     ?_assertEqual({error, csrf_rejected}, damage_jabber_http:guard_origin(bearer, <<"POST">>, H#{origin := <<"https://evil.example">>}, Origin)),
     ?_assertEqual(ok, damage_jabber_http:guard_origin(bearer, <<"POST">>, #{}, Origin)),
     ?_assertEqual({error, csrf_rejected}, damage_jabber_http:guard_origin(cookie, <<"GET">>, H#{fetch_site => <<"cross-site">>}, Origin))].

planning_test_() ->
    A = #{desired => desired()},
    [?_assertEqual(activate, damage_jabber_sync:plan(A, true)),
     ?_assertEqual(suspend, damage_jabber_sync:plan(A, false)),
     ?_assertEqual(quarantine, damage_jabber_sync:plan(A#{inflight => #{command => register}}, true)),
     ?_assertEqual(quarantine, damage_jabber_sync:plan(A#{inflight => #{command => unban}}, false)),
     ?_assertEqual(suspend, damage_jabber_sync:plan(A#{desired := (desired())#{revoked := true}}, true))].

complete_snapshot_test() ->
    O = owner(), D = desired(),
    S = (damage_jabber_store:empty())#{accounts := #{O => #{desired => D, owned => true, credential => <<"proof">>}}},
    Next = damage_jabber_sync:merge_snapshot(S, #{accounts => #{O => D}, checked_at => 10}),
    ?assertEqual(<<"proof">>, maps:get(credential, maps:get(O, maps:get(accounts, Next)))),
    Orphan = damage_jabber_sync:merge_snapshot(S, #{accounts => #{}, checked_at => 11}),
    ?assert(maps:get(orphaned, maps:get(O, maps:get(accounts, Orphan)))),
    ?assertThrow({bridge_error, identity_conflict}, damage_jabber_sync:merge_snapshot(S,
        #{accounts => #{O => D#{localpart := <<"other-name">>}}, checked_at => 12})).

upstream_reply_test_() ->
    [?_assertEqual({ok, false}, damage_ejabberd:normalize(check_account, 200, 1)),
     ?_assertEqual({ok, true}, damage_ejabberd:normalize(check_account, 200, <<>>)),
     ?_assertEqual({error, ejabberd_bad_reply}, damage_ejabberd:normalize(check_account, 503, #{})),
     ?_assertEqual({error, ejabberd_bad_reply}, damage_ejabberd:normalize(register, 200, #{<<"status">> => <<"ok">>})),
     ?_assertEqual({ok, #{}}, damage_ejabberd:normalize(get_ban_details, 200, [])),
     ?_assertEqual({error, ejabberd_bad_reply}, damage_ejabberd:normalize(oauth_issue_token, 200,
         #{<<"token">> => <<"secret">>, <<"scopes">> => [<<"ejabberd:admin">>]})),
     ?_assertEqual({ok, <<"secret">>}, damage_ejabberd:normalize(oauth_issue_token, 200,
         #{<<"token">> => <<"secret">>, <<"scopes">> => [<<"sasl_auth">>]}))].

source_boundary_test() ->
    Source = #{<<"source_id">> => <<"s1">>, <<"index_id">> => <<"private">>,
               <<"title">> => <<"Evidence">>, <<"excerpt">> => <<"Fact">>,
               <<"source_integrity">> => <<"verified">>},
    [Safe] = damage_chat_gateway:sources([Source], [<<"private">>]),
    ?assertEqual(<<"not_checked">>, maps:get(<<"source_integrity">>, Safe)),
    ?assertThrow({bridge_error, index_forbidden}, damage_chat_gateway:sources([Source], [<<"public">>])),
    ?assertThrow({bridge_error, forbidden_field}, damage_jabber_registry:fields(#{<<"owner">> => owner()}, [<<"text">>])),
    ?assertThrow({bridge_error, not_found}, damage_jabber_registry:owned(<<"different">>, <<"id">>, #{<<"id">> => #{owner => owner()}})).

envelope_test() ->
    application:ensure_all_started(crypto),
    Key = crypto:strong_rand_bytes(32),
    Binding = {1, <<"ae_uat">>, <<"ct_fixture">>, <<"chat.example.org">>},
    Plain = #{secret => <<"do-not-publish">>},
    Envelope = damage_jabber_store:encrypt(Plain, Key, Binding),
    ?assertEqual(Plain, damage_jabber_store:decrypt(Envelope, Key, Binding)),
    ?assertException(error, _, damage_jabber_store:decrypt(Envelope, Key, {different, Binding})),
    ?assertException(error, _, damage_jabber_store:decrypt(Envelope, crypto:strong_rand_bytes(32), Binding)).

signature_test() ->
    application:ensure_all_started(crypto),
    {Pub, Priv} = crypto:generate_key(eddsa, ed25519),
    Raw = <<1, 2, 3, 4>>, Network = <<"ae_uat">>,
    Intent = #{owner => aeser_api_encoder:encode(account_pubkey, Pub),
               unsigned_tx => aeser_api_encoder:encode(transaction, Raw), network_id => Network},
    Signature = crypto:sign(eddsa, none, <<Network/binary, Raw/binary>>, [Priv, ed25519]),
    Tx = signed(Raw, Signature),
    ?assertEqual(ok, damage_jabber_chain:verify_signed(Intent, Tx)),
    ?assertEqual({error, invalid_signed_transaction}, damage_jabber_chain:verify_signed(Intent#{network_id := <<"ae_mainnet">>}, Tx)),
    ?assertEqual({error, invalid_signed_transaction}, damage_jabber_chain:verify_signed(Intent, signed(<<5,6>>, Signature))),
    HashSignature = crypto:sign(eddsa, none, <<Network/binary, (enacl:generichash(32, Raw))/binary>>, [Priv, ed25519]),
    ?assertEqual(ok, damage_jabber_chain:verify_signed(Intent, signed(Raw, HashSignature))).
signed(Raw, Signature) ->
    aeser_api_encoder:encode(transaction, aeser_rlp:encode([<<11>>, <<1>>, [Signature], Raw])).

store_and_gateway_test_() ->
    {timeout, 20, fun() ->
        application:ensure_all_started(crypto),
        Previous = application:get_env(damage, jabber_bridge),
        Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "damage-jabber-test-" ++ binary_to_list(damage_jabber:id())),
        File = filename:join(Dir, "bridge.dets"),
        Key = crypto:strong_rand_bytes(32), Binding = {test, 1},
        application:set_env(damage, jabber_bridge, #{chain_module => damage_jabber_test_backend,
            ecai_module => damage_jabber_test_backend, ecai_remote => false,
            network_id => <<"ae_uat">>, registry_contract => <<"ct_fixture">>,
            domain => <<"chat.example.org">>}),
        try
            {ok, Pid} = damage_jabber_store:start_link(File, Key, Binding), unlink(Pid),
            O = owner(),
            ok = damage_jabber_store:update(fun(S) ->
                {ok, S#{accounts := #{O => #{desired => desired(), sync_status => <<"ready">>}},
                        snapshot := #{checked_at => damage_jabber:now()}}}
            end),
            I = damage_jabber_registry:registration(O, #{<<"localpart">> => <<"alice">>}, <<"registration-key">>),
            ?assertEqual(<<"signature_required">>, maps:get(status, I)),
            ?assertEqual(I, damage_jabber_registry:registration(O, #{<<"localpart">> => <<"alice">>}, <<"registration-key">>)),
            ?assertThrow({bridge_error, idempotency_conflict}, damage_jabber_registry:registration(O, #{<<"localpart">> => <<"other">>}, <<"registration-key">>)),
            C = damage_chat_gateway:create(O, #{<<"mode">> => <<"knowledge">>, <<"index_ids">> => [<<"project">>]}, <<"conversation-key">>),
            CID = maps:get(conversation_id, C),
            ?assertThrow({bridge_error, not_found}, damage_chat_gateway:conversation(<<"another-owner">>, CID)),
            R = damage_chat_gateway:message(O, CID, #{<<"text">> => <<"What evidence?">>}, <<"message-key">>),
            ?assertEqual(R, damage_chat_gateway:message(O, CID, #{<<"text">> => <<"What evidence?">>}, <<"message-key">>)),
            {ok, Job} = damage_chat_gateway:claim(),
            Result = damage_chat_gateway:execute(Job),
            ?assertEqual(<<"abstention">>, maps:get(answer_type, Result)),
            ok = damage_chat_gateway:finish(Job, {ok, Result}),
            ?assertEqual(<<"completed">>, maps:get(status, damage_chat_gateway:request(O, maps:get(request_id, R)))),
            ok = gen_server:stop(Pid),
            {ok, Pid2} = damage_jabber_store:start_link(File, Key, Binding), unlink(Pid2),
            ?assertEqual(false, maps:get(chain_fresh, damage_jabber:account(O))),
            ?assertEqual(I, damage_jabber_registry:get_operation(O, maps:get(intent_id, I))),
            ok = gen_server:stop(Pid2)
        after
            case whereis(damage_jabber_store) of undefined -> ok; P -> catch gen_server:stop(P) end,
            case Previous of {ok, Config} -> application:set_env(damage, jabber_bridge, Config);
                             undefined -> application:unset_env(damage, jabber_bridge) end,
            file:delete(File), file:del_dir(Dir)
        end
    end}.
owner() -> <<"ak_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA">>.
desired() -> #{owner => owner(), localpart => <<"alice">>, revoked => false, owner_enabled => true,
               operator_blocked => false, capabilities => 7, auth_epoch => 1, revision => 1}.
