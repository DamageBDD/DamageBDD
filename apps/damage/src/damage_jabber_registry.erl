%% Durable owner-bound intents. Preparing/submitting never provisions an account.
-module(damage_jabber_registry).
-export([registration/3, intent/3, submit/2, get_operation/2, sync/1,
         fields/2, text/3, idempotency_key/1, owned/3, public_intent/1]).

fields(Map, Allowed) when is_map(Map) ->
    case maps:keys(Map) -- Allowed of [] -> ok; _ -> damage_jabber:fail(forbidden_field) end;
fields(_, _) -> damage_jabber:fail(bad_request).
text(Map, K, Max) ->
    case maps:get(K, Map, undefined) of
        V when is_binary(V), byte_size(V) > 0, byte_size(V) =< Max -> V;
        _ -> damage_jabber:fail(bad_request)
    end.
idempotency_key(K) when is_binary(K), byte_size(K) >= 8, byte_size(K) =< 128 -> K;
idempotency_key(_) -> damage_jabber:fail(idempotency_key_required).
owned(Owner, ID, Objects) ->
    case maps:find(ID, Objects) of
        {ok, #{owner := Owner} = Object} -> Object;
        _ -> damage_jabber:fail(not_found)
    end.

registration(Owner, Json, Key) ->
    fields(Json, [<<"localpart">>]),
    Name = damage_jabber:localpart(maps:get(<<"localpart">>, Json, undefined)),
    prepare(Owner, <<"register">>, "register", [binary_to_list(jsx:encode(Name))],
            #{localpart => Name}, Key).
intent(Owner, Json, Key) ->
    fields(Json, [<<"action">>, <<"expected_revision">>]),
    Action = text(Json, <<"action">>, 30),
    Revision = maps:get(<<"expected_revision">>, Json, undefined),
    case is_integer(Revision) andalso Revision > 0 of
        true -> ok; false -> damage_jabber:fail(bad_request)
    end,
    R = integer_to_list(Revision),
    {Function, Args} = case Action of
        <<"suspend">> -> {"set_owner_enabled", [R, "false"]};
        <<"resume">> -> {"set_owner_enabled", [R, "true"]};
        <<"revoke">> -> {"revoke", [R]};
        <<"rotate_credentials">> -> {"bump_auth_epoch", [R]};
        _ -> damage_jabber:fail(bad_request)
    end,
    prepare(Owner, Action, Function, Args, #{expected_revision => Revision}, Key).

prepare(Owner, Action, Function, Args, Extra, Key0) ->
    Key = idempotency_key(Key0),
    Hash = crypto:hash(sha256, term_to_binary({Action, Args})),
    ID = damage_jabber:id(),
    Expires = damage_jabber:now() + 600,
    Claim = damage_jabber:need(damage_jabber_store:update(fun(S) ->
        Index = maps:get(idempotency, S),
        Scope = {Owner, jabber_intent, Key},
        case maps:find(Scope, Index) of
            {ok, {Hash, Previous}} ->
                I = owned(Owner, Previous, maps:get(intents, S)),
                {{ok, {existing, I}}, S};
            {ok, _} -> damage_jabber:fail(idempotency_conflict);
            error ->
                true = map_size(Index) < damage_jabber:get(max_records, 10000),
                I = Extra#{id => ID, owner => Owner, action => Action,
                    status => <<"preparing">>, created_at => damage_jabber:now(), expires_at => Expires,
                    network_id => damage_jabber:get(network_id, <<>>),
                    contract_id => damage_jabber:get(registry_contract, <<>>)},
                {{ok, {new, I}}, S#{intents := (maps:get(intents, S))#{ID => I},
                                    idempotency := Index#{Scope => {Hash, ID}}}}
        end
    end)),
    case Claim of
        {existing, I} -> public_intent(I);
        {new, I} ->
            M = damage_jabber:get(chain_module, damage_jabber_chain),
            Result = damage_jabber:call(M, prepare, [Owner, Function, Args, Expires]),
            Next = case Result of
                {ok, Tx} when is_binary(Tx) -> I#{unsigned_tx => Tx, status := <<"signature_required">>};
                _ -> I#{status := <<"failed">>, error => <<"TRANSACTION_PREPARATION_FAILED">>}
            end,
            ok = damage_jabber:need(damage_jabber_store:update(fun(S) ->
                {ok, S#{intents := (maps:get(intents, S))#{ID => Next}}}
            end)),
            public_intent(Next)
    end.

public_intent(I) ->
    (maps:with([owner, action, network_id, contract_id, unsigned_tx, expires_at,
               status, error, tx_hash], I))#{intent_id => maps:get(id, I), effects => <<"not_applied">>}.

submit(Owner, Json) ->
    fields(Json, [<<"intent_id">>, <<"signed_tx">>]),
    ID = text(Json, <<"intent_id">>, 64),
    Signed = text(Json, <<"signed_tx">>, 65536),
    SignedHash = crypto:hash(sha256, Signed),
    I0 = damage_jabber:need(damage_jabber_store:read(fun(S) ->
        {ok, owned(Owner, ID, maps:get(intents, S))}
    end)),
    %% Verification MUST happen even for retries; never delegate to untrusted JSON.
    ok = damage_jabber:need(damage_jabber_chain:verify_signed(I0, Signed)),
    Claim = damage_jabber:need(damage_jabber_store:update(fun(S) ->
        I = owned(Owner, ID, maps:get(intents, S)),
        case maps:get(status, I) of
            <<"submitted">> ->
                case maps:get(signed_hash, I) =:= SignedHash of
                    true -> {{ok, {existing, I}}, S};
                    false -> damage_jabber:fail(idempotency_conflict)
                end;
            <<"signature_required">> ->
                case maps:get(expires_at, I) >= damage_jabber:now() of
                    true -> ok; false -> damage_jabber:fail(intent_expired)
                end,
                Next = I#{status := <<"broadcasting">>, signed_hash => SignedHash},
                {{ok, {new, Next}}, S#{intents := (maps:get(intents, S))#{ID := Next}}};
            _ -> damage_jabber:fail(operation_pending)
        end
    end)),
    case Claim of
        {existing, Previous} -> public_intent(Previous);
        {new, I} ->
            Result = damage_jabber_chain:submit(I, Signed),
            Next = case Result of
                {ok, Hash} -> I#{status := <<"submitted">>, tx_hash => Hash};
                {error, transaction_rejected} -> I#{status := <<"rejected">>};
                _ -> I#{status := <<"broadcast_unknown">>}
            end,
            ok = damage_jabber:need(damage_jabber_store:update(fun(S) ->
                {ok, S#{intents := (maps:get(intents, S))#{ID := Next}}}
            end)),
            damage_jabber_sync:wake(),
            public_intent(Next)
    end.
get_operation(Owner, ID) ->
    I = damage_jabber:need(damage_jabber_store:read(fun(S) ->
        {ok, owned(Owner, ID, maps:get(intents, S))}
    end)),
    public_intent(I).
sync(Owner) ->
    _ = damage_jabber:account(Owner),
    damage_jabber_sync:wake(),
    #{status => <<"pending">>, effects => <<"not_applied">>}.
