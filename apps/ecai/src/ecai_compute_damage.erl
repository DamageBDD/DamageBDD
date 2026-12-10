%% DAMAGE admission payment through the existing staged PayingFor API.
%% Never use damage_ae:spend/2: that accumulator also contains unrelated BDD work.
-module(ecai_compute_damage).
-export([available/0, charge/4, validate_receipt/4]).

-define(DEFAULT_TOKEN, "ct_m3Cty31JxWHmJFMGuFCTpedDHuMLCit2Qup57qawmEWmcJnCk").

available() ->
    lists:all(fun({M, F, A}) ->
        case code:ensure_loaded(M) of
            {module, M} -> erlang:function_exported(M, F, A);
            _ -> false
        end
    end, [{damage_ae, contract_call_payfor_user_safe, 5},
          {identity_server, get_account, 1}, {secrets, node_keypair, 0},
          {damage_balance_cache, public_snapshot, 1}]).

charge(Owner, Units, ReceiptId, Fingerprint)
        when is_binary(Owner), is_integer(Units), Units > 0,
             is_binary(ReceiptId), is_binary(Fingerprint) ->
    %% Resolve all authority before crossing the mutation boundary. An account
    %% without its own signing key never falls back to the operator's key.
    case preflight(Owner, Units) of
        ok -> charge_ready(Owner, Units, ReceiptId, Fingerprint);
        Error -> Error
    end;
charge(_, _, _, _) -> {error, invalid_payment}.

preflight(Owner, Units) ->
    %% The legacy execution cache substitutes zero on some upstream failures.
    %% This public reader has an explicit unavailable/null contract. This is a
    %% user-facing preflight only: the atomic on-chain spend decides admission.
    try damage_balance_cache:public_snapshot(Owner) of
        #{damage_available := true, damage := Balance}
                when is_integer(Balance), Balance >= Units -> ok;
        #{damage_available := true, damage := Balance}
                when is_integer(Balance), Balance >= 0 -> {error, insufficient_damage};
        _ -> {error, damage_balance_unavailable}
    catch _:_ -> {error, damage_balance_unavailable} end.

charge_ready(Owner, Units, ReceiptId, Fingerprint) ->
    case prepare(Owner, Units, ReceiptId, Fingerprint) of
        {ok, KeyPair, Contract, Source, Args} ->
            Result = try damage_ae:contract_call_payfor_user_safe(
                KeyPair, binary_to_list(Contract), Source, "spend", Args)
            catch _:_ -> {uncertain, undefined, payment_outcome_unknown} end,
            case Result of
                {confirmed, TxHash, Call} ->
                    case validate_receipt(Owner, Contract, TxHash, Call) of
                        {ok, Proof} ->
                            %% The chain transfer is authoritative. Updating the
                            %% dashboard cache is best effort and is never a debit.
                            try damage_balance_cache:debit_damage(Owner, Units)
                            catch _:_ -> ok end,
                            {ok, Proof#{amount_units => Units}};
                        Other -> Other
                    end;
                {not_submitted, _} -> {error, payment_not_submitted};
                {uncertain, Hash, _} -> {uncertain, safe_hash(Hash)};
                _ -> {uncertain, undefined}
            end;
        Error -> Error
    end.

prepare(Owner, Units, ReceiptId, Fingerprint) ->
    try
        true = available(),
        #{public_key := Public, private_key := Private} = identity_server:get_account(Owner),
        Owner = bin(Public),
        true = (is_binary(Private) andalso byte_size(Private) > 0) orelse
               (is_list(Private) andalso Private =/= []),
        #{public_key := NodePublic} = secrets:node_keypair(),
        Node = bin(NodePublic),
        <<"ak_", _/binary>> = Node,
        %% The staged PayingFor API explicitly rejects a signer equal to payer.
        true = Node =/= Owner,
        Contract = bin(application:get_env(damage, damage_token_contract, ?DEFAULT_TOKEN)),
        <<"ct_", _/binary>> = Contract,
        Source = damage_ae:contract_path(damage, "contracts/token.aes"),
        Args = [binary_to_list(Node), integer_to_list(Units),
            binary:encode_hex(Fingerprint), ReceiptId],
        {ok, #{public_key => Owner, private_key => Private}, Contract, Source, Args}
    catch _:_ -> {error, damage_payment_unavailable} end.

%% 'confirmed' from the staged API includes mined reverts. Only a successful
%% mined call for this exact account and contract authorizes compute dispatch.
validate_receipt(Owner, Contract, TxHash, Call) when is_map(Call) ->
    try
        Owner = bin(field(caller_id, Call)),
        Contract = bin(field(contract_id, Call)),
        H = field(height, Call), true = is_integer(H) andalso H > 0,
        N = field(caller_nonce, Call), true = is_integer(N) andalso N > 0,
        Hash = safe_hash(TxHash), true = is_binary(Hash),
        case bin(field(return_type, Call)) of
            <<"ok">> ->
                {} = field(return_value, Call),
                {ok, #{tx_hash => Hash, contract_id => Contract, caller_id => Owner,
                       height => H, caller_nonce => N, status => confirmed}};
            <<"revert">> -> {error, damage_payment_reverted};
            <<"error">> -> {error, damage_payment_rejected};
            _ -> {uncertain, Hash}
        end
    catch _:_ -> {uncertain, safe_hash(TxHash)} end;
validate_receipt(_, _, TxHash, _) -> {uncertain, safe_hash(TxHash)}.

field(Key, Map) ->
    %% Reject ambiguous aliases instead of accepting a conflicting receipt.
    [Value] = [maps:get(K, Map) || K <- [Key, atom_to_binary(Key, utf8), atom_to_list(Key)],
                                  maps:is_key(K, Map)],
    Value.
bin(B) when is_binary(B) -> B;
bin(L) when is_list(L) -> unicode:characters_to_binary(L);
bin(A) when is_atom(A) -> atom_to_binary(A, utf8).
safe_hash(<<"th_", Rest/binary>> = H) when byte_size(Rest) > 0, byte_size(Rest) =< 128 -> H;
safe_hash(H) when is_list(H) -> try safe_hash(bin(H)) catch _:_ -> undefined end;
safe_hash(_) -> undefined.
