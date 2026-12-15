-module(damage_schedule_legacy_check_tests).
-include_lib("eunit/include/eunit.hrl").

only_successful_none_proves_absence_test() ->
    Owner = <<"ak_fixture">>, Id = <<"sv2_fixture">>, Vault = <<"ct_fixture">>,
    Modules = [damage_schedule_v2_contract, damage_ae],
    ok = meck:new(Modules, [non_strict, no_link]),
    try
        ok = meck:expect(damage_schedule_v2_contract, contract_address, fun() -> {ok, Vault} end),
        ok = meck:expect(damage_schedule_v2_contract, contract_source, fun() -> "vault.aes" end),
        Cases = [
            {#{"return_type" => "ok", "return_value" => {variant,[0,1],0,{}}}, ok},
            {#{"return_type" => "ok", "return_value" => {variant,[0,1],1,{record}}}, {error, {schedule_exists_on_chain, Vault}}},
            {#{"return_type" => "revert", "return_value" => {variant,[0,1],0,{}}}, {error, {vault_read_inconclusive, Vault}}},
            {#{"return_type" => "ok", "return_value" => undefined}, {error, {vault_read_inconclusive, Vault}}},
            {{error, timeout}, {error, {vault_read_inconclusive, Vault}}}
        ],
        lists:foreach(fun({Response, Expected}) ->
            ok = meck:expect(damage_ae, contract_call_dry, fun
                (#{public_key := Caller, private_key := undefined}, Contract, "vault.aes",
                 "get_schedule", ["sv2_fixture"]) when Caller =:= Owner, Contract =:= Vault ->
                    Response
            end),
            ?assertEqual(Expected, damage_schedule_legacy_check:absent_in_vaults(Owner, Id, [Vault]))
        end, Cases),
        ?assertEqual({error, vault_changed},
            damage_schedule_legacy_check:absent_in_vaults(Owner, Id, [<<"ct_other">>])),
        ?assertEqual(length(Cases), meck:num_calls(damage_ae, contract_call_dry, 5)),
        Old = <<"ct_historical">>,
        ok = meck:expect(damage_ae, contract_call_dry, fun(_, Contract, _, _, _) ->
            Value = case Contract of Vault -> {variant,[0,1],0,{}}; Old -> {variant,[0,1],1,{record}} end,
            #{"return_type" => "ok", "return_value" => Value}
        end),
        ?assertEqual({error, {schedule_exists_on_chain, Old}},
            damage_schedule_legacy_check:absent_in_vaults(Owner, Id, [Vault, Old]))
    after
        meck:unload(Modules)
    end.
