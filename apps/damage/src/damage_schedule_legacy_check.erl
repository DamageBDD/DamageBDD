%% Chain evidence for operator recovery. Use the dry-only path, which has
%% no fallback to a signed contract call.
-module(damage_schedule_legacy_check).
-export([absent_in_vaults/3]).

absent_in_vaults(Owner, Id, [Current | _] = Vaults)
        when is_binary(Owner), is_binary(Id), is_binary(Current) ->
    try damage_schedule_v2_contract:contract_address() of
        {ok, Current} -> check_vaults(Owner, Id, Vaults);
        {ok, _} -> {error, vault_changed};
        _ -> {error, vault_unavailable}
    catch
        _:_ -> {error, vault_unavailable}
    end;
absent_in_vaults(_, _, _) -> {error, invalid_recovery_identity}.

check_vaults(_, _, []) -> ok;
check_vaults(Owner, Id, [Vault | Rest]) ->
    case read_schedule(Owner, Id, Vault) of
        ok -> check_vaults(Owner, Id, Rest);
        {error, Why} -> {error, {Why, Vault}}
    end.

read_schedule(Owner, Id, Vault) ->
    try
        Source = damage_schedule_v2_contract:contract_source(),
        Result = damage_ae:contract_call_dry(
            #{public_key => Owner, private_key => undefined}, Vault, Source,
            "get_schedule", [binary_to_list(Id)]),
        case Result of
            #{"return_type" := "ok", "return_value" := {variant, [0,1], 0, {}}} ->
                ok;
            #{"return_type" := "ok", "return_value" := {variant, [0,1], 1, {_}}} ->
                {error, schedule_exists_on_chain};
            _ ->
                {error, vault_read_inconclusive}
        end
    catch
        _:_ -> {error, vault_read_inconclusive}
    end.
