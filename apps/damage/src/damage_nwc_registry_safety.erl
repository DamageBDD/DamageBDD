%% Fail-closed NWC registry reads and create-once orchestration.
%% No private key is fetched for a read. No existing pointer is replaced.
-module(damage_nwc_registry_safety).
-license("Apache-2.0").
-ifdef(TEST).
-export([initialize_transaction/6, with_lock/2,
         load_journal_with/3, save_journal_with/4]).
-endif.
-export([read_contract/3, decode_contracts/2, decode_node_lookup/1,
         decode_lookup/2, deployment_contract_id/1, confirmed_missing/1,
         contract_id/1, check_ledger_admin/2, keypair/1,
         validate_keypair/2, initialize_once/4, journal/1, call/1, mode/1]).

%% The private_key field is a compatibility placeholder for the supplied
%% damage_ae:contract_call_dry/5, which does not use it or sign a transaction.
%% Never pass this map to contract_call/5 or another signing API.
-spec read_contract(binary(), binary(), binary()) -> {ok, binary()} | {error, term()}.
read_contract(Owner, Registry, Name) ->
    case {account_id(Owner), contract_id(Registry)} of
        {{ok, Owner1}, {ok, Registry1}} ->
            Reply = call(fun() ->
                damage_ae:contract_call_dry(
                    #{public_key => Owner1, private_key => undefined},
                    binary_to_list(Registry1),
                    damage_ae:contract_path(damage, "contracts/account_registry.aes"),
                    "get_all_contracts", [])
            end),
            decode_contracts(Reply, Name);
        _ -> {error, invalid_registry_identity}
    end.

%% AccountRegistry.get_contract uses "Contract not found" for a missing NAME.
%% Never confuse that with a missing/dead registry. A successful full-map read
%% proves registry reachability AND absence without interpreting revert text.
-spec decode_contracts(term(), binary()) -> {ok, binary()} | {error, term()}.
decode_contracts(Reply, Name) when is_map(Reply), is_binary(Name) ->
    case {return_type(field(return_type, Reply)), field(return_value, Reply)} of
        {<<"ok">>, Contracts} when is_map(Contracts) ->
            case normalize_contracts(maps:to_list(Contracts), #{}) of
                {ok, Normalized} ->
                    case maps:find(Name, Normalized) of
                        {ok, Ct} -> {ok, Ct};
                        error -> {error, absent}
                    end;
                Error -> Error
            end;
        _ -> {error, registry_read_unavailable}
    end;
decode_contracts(_, _) -> {error, registry_read_unavailable}.

normalize_contracts([], Acc) -> {ok, Acc};
normalize_contracts([{Name0, Value} | Rest], Acc) ->
    case {text(Name0), contract_id(Value)} of
        {Name, {ok, Ct}} when is_binary(Name) ->
            case maps:is_key(Name, Acc) of
                false -> normalize_contracts(Rest, Acc#{Name => Ct});
                true -> {error, invalid_registry_contracts}
            end;
        _ -> {error, invalid_registry_contracts}
    end.

%% Current NodeRegistry v3 plus the exact legacy messages supported before
%% this patch. No substring matching and no transport/identity error aliases.
decode_node_lookup(Reply) ->
    Messages = [<<"ACCOUNT_NOT_REGISTERED">>, <<"Account not registered">>,
                <<"Account not registered.">>],
    case lists:any(fun(Msg) -> decode_lookup(Reply, Msg) =:= {error, absent} end, Messages) of
        true -> {error, not_registered};
        false -> decode_lookup(Reply, <<"ACCOUNT_NOT_REGISTERED">>)
    end.

deployment_contract_id(Reply) when is_map(Reply) ->
    case return_type(field(return_type, Reply)) of
        <<"ok">> -> contract_id(field(contract_id, Reply));
        _ -> {error, deployment_unconfirmed}
    end;
deployment_contract_id(_) -> {error, deployment_unconfirmed}.

confirmed_missing(account_registry_absent) -> true;
confirmed_missing({ledger_absent, _RegistryCt}) -> true;
confirmed_missing(_) -> false.

%% NodeRegistry lookup only: an exact decoded application-level missing-account
%% revert establishes absence. AccountRegistry names use decode_contracts/2.
%% A node 404,
%% identity notfound, timeout, revert for another reason, or malformed reply
%% must NEVER authorize initialization.
-spec decode_lookup(term(), binary()) -> {ok, binary()} | {error, term()}.
decode_lookup(Reply, MissingMessage) when is_map(Reply) ->
    Type = return_type(field(return_type, Reply)),
    Value = field(return_value, Reply),
    case Type of
        <<"ok">> -> contract_id(Value);
        <<"revert">> ->
            case text(Value) of
                MissingMessage -> {error, absent};
                _ -> {error, registry_contract_reverted}
            end;
        _ -> {error, registry_read_unavailable}
    end;
decode_lookup(_, _) -> {error, registry_read_unavailable}.

-spec contract_id(term()) -> {ok, binary()} | {error, invalid_contract_id}.
contract_id({address, Raw}) when is_binary(Raw), byte_size(Raw) =:= 32 ->
    encode_contract(Raw);
contract_id({contract, Raw}) when is_binary(Raw), byte_size(Raw) =:= 32 ->
    encode_contract(Raw);
contract_id(Value) ->
    case api_id(contract_pubkey, Value) of
        {ok, Ct} -> {ok, Ct};
        _ -> {error, invalid_contract_id}
    end.

encode_contract(Raw) ->
    try {ok, aeser_api_encoder:encode(contract_pubkey, Raw)}
    catch _:_ -> {error, invalid_contract_id} end.

%% The live ledger, not the configured owner or an operator grant, identifies
%% the signer authorized for register(). Only compare public addresses.
check_ledger_admin(Signer, Reply) when is_map(Reply) ->
    case {return_type(field(return_type, Reply)), account_id(Signer)} of
        {<<"ok">>, {ok, Expected}} ->
            case account_id(field(return_value, Reply)) of
                {ok, Expected} -> ok;
                {ok, _Other} -> {error, ledger_admin_mismatch};
                _ -> {error, ledger_admin_unavailable}
            end;
        _ -> {error, ledger_admin_unavailable}
    end;
check_ledger_admin(_, _) -> {error, ledger_admin_unavailable}.

account_id({address, Raw}) when is_binary(Raw), byte_size(Raw) =:= 32 ->
    {ok, aeser_api_encoder:encode(account_pubkey, Raw)};
account_id(Value) -> api_id(account_pubkey, Value).
api_id(Type, Value) ->
    try
        Bin = text(Value),
        {Type, Raw} = aeser_api_encoder:decode(Bin),
        32 = byte_size(Raw),
        Bin = aeser_api_encoder:encode(Type, Raw),
        {ok, Bin}
    catch _:_ -> {error, invalid_id} end.

-spec keypair(binary()) -> {ok, map()} | {error, term()}.
keypair(Owner) ->
    %% Do not include the identity reply or stacktrace in errors: they may
    %% contain a private key, decrypted account record, or passwords.
    case account_id(Owner) of
        {ok, Owner} ->
            validate_keypair(Owner, call(fun() -> identity_server:get_account(Owner) end));
        _ -> {error, invalid_owner}
    end.

-spec validate_keypair(binary(), term()) -> {ok, map()} | {error, term()}.
validate_keypair(Owner, #{public_key := Pub, private_key := Priv}) ->
    case {text(Pub) =:= Owner, private_key_present(Priv)} of
        {true, true} -> {ok, #{public_key => Owner, private_key => Priv}};
        {false, _} -> {error, identity_owner_mismatch};
        _ -> {error, no_custodial_key}
    end;
validate_keypair(_, notfound) -> {error, no_custodial_key};
validate_keypair(_, {error, notfound}) -> {error, no_custodial_key};
validate_keypair(_, {error, not_found}) -> {error, no_custodial_key};
validate_keypair(_, _) -> {error, identity_unavailable}.

private_key_present(B) when is_binary(B) -> byte_size(B) > 0;
private_key_present(L) when is_list(L), L =/= [] ->
    lists:all(fun(C) -> is_integer(C) andalso C >= 0 andalso C =< 255 end, L);
private_key_present(_) -> false.

%% Presence is not cryptographic verification of the secret/public-key pair.
%% Actual signing and consensus verification remain with the existing signer.
mode(server_signed) -> server_signed;
mode(<<"server_signed">>) -> server_signed;
mode(operator_signed) -> operator_signed;
mode(<<"operator_signed">>) -> operator_signed;
mode(_) -> user_signed.

%% Read is authoritative and uncached; Create returns {ok, Ct}; Publish is
%% CREATE-ONLY and returns any result. Read-back, not Publish's return value,
%% decides whether the pointer was installed. The journal stores no keys.
%%
%% save_journal/2 calls secrets:sync/0 before reporting success. Read-back is
%% an additional integrity check, not a replacement for that durability barrier.
%% A single configured writer is required. This is NOT a quorum/fencing lock.
-spec initialize_once(term(), function(), function(), function()) ->
    {ok, binary()} | {error, term()}.
initialize_once(Key, Read, Create, Publish) ->
    case call(Read) of
        {ok, Ct} -> contract_id(Ct);
        {error, absent} ->
            case writer_scope() of
                {ok, Scope} ->
                    case with_lock({Scope, Key},
                        fun() -> initialize_locked(Scope, Key, Read, Create, Publish) end) of
                        aborted -> {error, initialization_busy};
                        Result -> Result
                    end;
                Error -> Error
            end;
        {error, _} = Error -> Error;
        _ -> {error, registry_read_unavailable}
    end.

with_lock(Resource, Fun) ->
    global:trans({{?MODULE, Resource}, self()}, Fun, [node()], 0).

initialize_locked(Scope, Key, Read, Create, Publish) ->
    StoreKey = journal_key(Scope, Key),
    initialize_transaction(StoreKey, Read, Create, Publish,
        fun() -> load_journal(StoreKey) end,
        fun(Record) -> save_journal(StoreKey, Record) end).

%% Separate the state machine from its journal adapter for deterministic tests.
initialize_transaction(StoreKey, Read, Create, Publish, Load, Save) ->
    %% Recheck under lock; absence observed before acquiring it is stale.
    case call(Read) of
        {ok, Ct} -> contract_id(Ct);
        {error, absent} ->
            case call(Load) of
                {ok, #{schema := 1, phase := deployed, candidate := Ct} = Record} ->
                    case contract_id(Ct) of
                        {ok, Ct} ->
                            %% A previous sync may have failed after the row became
                            %% visible. Re-establish durability before publishing.
                            case call(fun() -> Save(Record) end) of
                                ok -> publish(StoreKey, Ct, Read, Publish, Save);
                                Error -> Error
                            end;
                        Error -> Error
                    end;
                {ok, _} -> {error, {initialization_reconciliation_required, StoreKey}};
                absent ->
                    case call(fun() -> Save(#{schema => 1, phase => submitting}) end) of
                        ok -> create(StoreKey, Read, Create, Publish, Save);
                        Error -> Error
                    end;
                Error -> Error
            end;
        {error, _} = Error -> Error;
        _ -> {error, registry_read_unavailable}
    end.

create(StoreKey, Read, Create, Publish, Save) ->
    case call(Create) of
        {ok, Ct0} ->
            case contract_id(Ct0) of
                {ok, Ct} ->
                    case call(fun() -> Save(
                            #{schema => 1, phase => deployed, candidate => Ct}) end) of
                        ok -> publish(StoreKey, Ct, Read, Publish, Save);
                        Error -> Error
                    end;
                _ -> {error, {deployment_result_unknown, StoreKey}}
            end;
        _ ->
            %% The old API may have broadcast before losing its reply. Keep
            %% the submitting marker; NEVER retry Create with a fresh nonce.
            {error, {deployment_result_unknown, StoreKey}}
    end.

publish(StoreKey, Ct, Read, Publish, Save) ->
    %% Resume the recorded candidate, never deploy a second candidate.
    case call(Read) of
        {ok, Ct} -> finish(Ct, Save);
        {ok, _Different} -> {error, {registry_pointer_conflict, StoreKey}};
        {error, absent} ->
            _ = call(fun() -> Publish(Ct) end),
            case call(Read) of
                {ok, Ct} -> finish(Ct, Save);
                {ok, _Different} -> {error, {registry_pointer_conflict, StoreKey}};
                _ -> {error, {registry_publication_pending, StoreKey, Ct}}
            end;
        _ -> {error, {registry_read_unavailable, StoreKey}}
    end.

finish(Ct, Save) ->
    case call(fun() -> Save(#{schema => 1, phase => published, candidate => Ct}) end) of
        ok -> {ok, Ct};
        Error -> Error
    end.

writer_scope() ->
    case {application:get_env(damage, nwc_registry_writer_node),
          application:get_env(damage, nwc_registry_scope)} of
        {{ok, Writer}, {ok, {Network, NodeRegistry}}} when Writer =:= node(),
                is_binary(Network), byte_size(Network) > 0 ->
            case contract_id(NodeRegistry) of
                {ok, Ct} ->
                    Actual = call(fun() ->
                        {text(vanillae:network_id()),
                         text(damage_node_registry:contract_id())}
                    end),
                    case Actual of
                        {Network, Ct} -> {ok, {Network, Ct}};
                        _ -> {error, registry_scope_mismatch}
                    end;
                _ -> {error, invalid_registry_scope}
            end;
        {{ok, _}, _} -> {error, registry_writer_or_scope_unavailable};
        _ -> {error, registry_initialization_disabled}
    end.

%% Operator inspection only: no automatic reset of uncertain submissions.
journal(Key) ->
    case writer_scope() of
        {ok, Scope} -> load_journal(journal_key(Scope, Key));
        Error -> Error
    end.

journal_key(Scope, Key) ->
    Digest = binary:encode_hex(crypto:hash(sha256, term_to_binary({1, Scope, Key}))),
    binary_to_list(<<"nwc_registry_init_v1__", Digest/binary>>).

load_journal(Key) ->
    load_journal_with(Key,
        fun() -> secrets:retrieve_secret(Key) end,
        fun() -> secrets:retrieve_decrypt(Key) end).

load_journal_with(Key, RawRead, DecryptRead) ->
    %% retrieve_decrypt/1 returns the same atom 'error' for missing, sealed,
    %% corrupt and unavailable stores. Only a successful raw empty lookup is
    %% absence; all failures and undecodable existing rows block deployment.
    case call(RawRead) of
        [] -> absent;
        [{Key, _Encrypted}] ->
            case call(DecryptRead) of
                {ok, Bin} when is_binary(Bin) ->
                    try binary_to_term(Bin, [safe]) of
                        #{schema := 1} = Record -> {ok, Record};
                        _ -> {error, invalid_initialization_journal}
                    catch _:_ -> {error, invalid_initialization_journal} end;
                _ -> {error, initialization_journal_unavailable}
            end;
        _ -> {error, initialization_journal_unavailable}
    end.

save_journal(Key, Record) ->
    save_journal_with(Record,
        fun(R) -> secrets:encrypt_store(Key, term_to_binary(R)) end,
        fun() -> secrets:sync() end,
        fun() -> load_journal(Key) end).

save_journal_with(Record, Write, Sync, Read) ->
    case call(fun() -> Write(Record) end) of
        ok ->
            case call(Sync) of
                ok ->
                    case call(Read) of
                        {ok, Record} -> ok;
                        _ -> {error, initialization_journal_readback_failed}
                    end;
                _ -> {error, initialization_journal_sync_failed}
            end;
        _ -> {error, initialization_journal_write_failed}
    end.

call(Fun) ->
    try Fun() catch Class:_ -> {error, {operation_failed, Class}} end.

field(Key, Map) ->
    %% damage_ae adds decoded string-key fields alongside original RPC fields.
    maps:get(atom_to_list(Key), Map, maps:get(Key, Map,
        maps:get(atom_to_binary(Key, utf8), Map, undefined))).
text(B) when is_binary(B) -> B;
text(L) when is_list(L) ->
    try unicode:characters_to_binary(L) catch _:_ -> undefined end;
text(_) -> undefined.

return_type(ok) -> <<"ok">>;
return_type(revert) -> <<"revert">>;
return_type(Other) -> text(Other).
