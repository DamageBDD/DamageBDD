-module(damage_nwc_registry_safety_tests).
-include_lib("eunit/include/eunit.hrl").
-define(S, damage_nwc_registry_safety).

lookup_label_formats_test_() ->
    Ct = ct(1),
    [?_assertEqual({ok, Ct}, ?S:decode_lookup(Reply, missing_message())) || Reply <- [
        #{"return_type" => "ok", "return_value" => Ct},
        #{<<"return_type">> => <<"ok">>, <<"return_value">> => Ct},
        #{return_type => ok, return_value => {address, <<1:256>>}},
        #{return_type => "ok", return_value => {contract, <<1:256>>}}
    ]].

decoded_dry_run_view_wins_over_original_rpc_bytes_test() ->
    Wire = #{<<"return_type">> => <<"ok">>, <<"return_value">> => <<"cb_wire">>,
             "return_type" => "ok"},
    ?assertEqual({ok, ct(2)}, ?S:decode_node_lookup(Wire#{"return_value" => {address, <<2:256>>}})),
    ?assertEqual({ok, ct(2)}, ?S:decode_contracts(
        Wire#{"return_value" => #{<<"nwc_ledger">> => {contract, <<2:256>>}}}, <<"nwc_ledger">>)),
    ?assertEqual(ok, ?S:check_ledger_admin(ak(1), Wire#{"return_value" => {address, <<1:256>>}})),
    ?assertEqual({error, ledger_admin_mismatch},
        ?S:check_ledger_admin(ak(1), Wire#{"return_value" => ak(2)})),
    ?assertEqual({error, ledger_admin_unavailable}, ?S:check_ledger_admin(ak(1), {error, timeout})).

exact_absence_test() ->
    ?assertEqual({error, absent}, ?S:decode_lookup(
        #{"return_type" => "revert", "return_value" => missing_message()}, missing_message())).

unknown_is_never_absent_test_() ->
    [?_assertNotEqual({error, absent}, ?S:decode_lookup(Reply, missing_message())) || Reply <- [
        notfound, {error, notfound}, {error, timeout},
        {error, {no_user_registry_reader_key, notfound}},
        #{status => 404}, #{status => 503},
        #{"return_type" => "error", "return_value" => missing_message()},
        #{"return_type" => "revert", "return_value" => <<"Unauthorized">>},
        #{"return_type" => "revert", "return_value" => <<"Contract not found">>},
        #{"return_type" => "ok"},
        #{"return_type" => "ok", "return_value" => <<"ct_invalid">>}
    ]].

sentinel_private_keys_rejected_test_() ->
    Owner = ak(1),
    [?_assertEqual({error, no_custodial_key}, ?S:validate_keypair(Owner,
        #{public_key => Owner, private_key => Secret})) || Secret <-
        [none, null, undefined, false, <<>>, [], #{}, {error, sealed}]].

wrong_identity_does_not_leak_private_key_test() ->
    Secret = <<"must-not-appear-in-error">>,
    ?assertEqual({error, identity_owner_mismatch}, ?S:validate_keypair(ak(1),
        #{public_key => ak(2), private_key => Secret})),
    ?assertEqual({error, identity_unavailable}, ?S:validate_keypair(ak(1),
        {bad_response, #{private_key => Secret}})).

explicit_custody_mode_test_() ->
    [?_assertEqual(user_signed, ?S:mode(M)) || M <-
        [undefined, user_signed, <<"user_signed">>, <<"typo">>, false]] ++
    [?_assertEqual(server_signed, ?S:mode(server_signed)),
     ?_assertEqual(server_signed, ?S:mode(<<"server_signed">>)),
     ?_assertEqual(operator_signed, ?S:mode(operator_signed))].

existing_mapping_does_not_create_test() ->
    with_state(#{mapping => ct(2)}, fun(Ref) ->
        ?assertEqual({ok, ct(2)}, run(Ref)),
        ?assertEqual(0, value(Ref, creates)),
        ?assertEqual(0, value(Ref, publishes)),
        ?assertEqual([], value(Ref, saves))
    end).

read_failure_does_not_create_or_journal_test() ->
    with_state(#{read_error => {error, timeout}}, fun(Ref) ->
        ?assertEqual({error, timeout}, run(Ref)),
        ?assertEqual(0, value(Ref, creates)),
        ?assertEqual([], value(Ref, saves))
    end).

new_initialization_records_before_side_effects_test() ->
    with_state(#{}, fun(Ref) ->
        ?assertEqual({ok, ct(1)}, run(Ref)),
        ?assertEqual(submitting, value(Ref, phase_at_create)),
        ?assertEqual(deployed, value(Ref, phase_at_publish)),
        ?assertEqual([submitting, deployed, published], value(Ref, saves)),
        ?assertEqual({ok, ct(1)}, run(Ref)),
        ?assertEqual(1, value(Ref, creates)),
        ?assertEqual(1, value(Ref, publishes))
    end).

journal_write_failure_prevents_deployment_test() ->
    with_state(#{save_failure => submitting}, fun(Ref) ->
        ?assertEqual({error, journal_failure}, run(Ref)),
        ?assertEqual(0, value(Ref, creates)),
        ?assertEqual(0, value(Ref, publishes))
    end).

candidate_journal_failure_prevents_publication_test() ->
    with_state(#{save_failure => deployed}, fun(Ref) ->
        ?assertEqual({error, journal_failure}, run(Ref)),
        ?assertEqual(1, value(Ref, creates)),
        ?assertEqual(0, value(Ref, publishes)),
        set(Ref, save_failure, none),
        ?assertMatch({error, {initialization_reconciliation_required, _}}, run(Ref)),
        ?assertEqual(1, value(Ref, creates))
    end).

ambiguous_deployment_never_redeploys_test() ->
    with_state(#{create_result => {error, timeout}}, fun(Ref) ->
        ?assertMatch({error, {deployment_result_unknown, _}}, run(Ref)),
        set(Ref, create_result, default),
        ?assertMatch({error, {initialization_reconciliation_required, _}}, run(Ref)),
        ?assertEqual(1, value(Ref, creates)),
        ?assertEqual(0, value(Ref, publishes))
    end).

saved_candidate_is_resumed_not_redeployed_test() ->
    Record = #{schema => 1, phase => deployed, candidate => ct(3)},
    with_state(#{journal => Record}, fun(Ref) ->
        ?assertEqual({ok, ct(3)}, run(Ref)),
        ?assertEqual(0, value(Ref, creates)),
        ?assertEqual(ct(3), value(Ref, published_candidate))
    end).

published_but_now_absent_blocks_reset_test() ->
    Record = #{schema => 1, phase => published, candidate => ct(3)},
    with_state(#{journal => Record}, fun(Ref) ->
        ?assertMatch({error, {initialization_reconciliation_required, _}}, run(Ref)),
        ?assertEqual(0, value(Ref, creates))
    end).

publication_failure_retains_candidate_test() ->
    with_state(#{publish_mode => fail}, fun(Ref) ->
        ?assertMatch({error, {registry_publication_pending, _, _}}, run(Ref)),
        set(Ref, publish_mode, normal),
        ?assertEqual({ok, ct(1)}, run(Ref)),
        ?assertEqual(1, value(Ref, creates)),
        ?assertEqual(2, value(Ref, publishes))
    end).

publication_readback_wins_over_lost_reply_test() ->
    with_state(#{publish_mode => lost_reply}, fun(Ref) ->
        ?assertEqual({ok, ct(1)}, run(Ref)),
        ?assertEqual(1, value(Ref, creates))
    end).

competing_pointer_is_not_overwritten_test() ->
    with_state(#{mapping_on_create => ct(4)}, fun(Ref) ->
        ?assertMatch({error, {registry_pointer_conflict, _}}, run(Ref)),
        ?assertEqual(ct(4), value(Ref, mapping)),
        ?assertEqual(0, value(Ref, publishes))
    end).

corrupt_journal_blocks_deployment_test() ->
    with_state(#{journal => #{unexpected => true}}, fun(Ref) ->
        ?assertMatch({error, {initialization_reconciliation_required, _}}, run(Ref)),
        ?assertEqual(0, value(Ref, creates))
    end).

exception_redaction_test() ->
    ?assertEqual({error, {operation_failed, error}},
        ?S:call(fun() -> error({secret, <<"not-for-logs">>}) end)).

same_resource_different_processes_are_exclusive_test() ->
    Resource = make_ref(),
    Parent = self(),
    {Pid, Monitor} = spawn_monitor(fun() ->
        ?S:with_lock(Resource, fun() ->
            Parent ! {locked, self()},
            receive release -> ok end
        end)
    end),
    receive {locked, Pid} -> ok after 1000 -> error(lock_not_acquired) end,
    try
        ?assertEqual(aborted, ?S:with_lock(Resource, fun() -> unexpected end)),
        ?assertEqual(independent, ?S:with_lock(make_ref(), fun() -> independent end))
    after
        Pid ! release
    end,
    receive {'DOWN', Monitor, process, Pid, normal} -> ok
    after 1000 -> error(lock_not_released) end,
    ?assertEqual(acquired, ?S:with_lock(Resource, fun() -> acquired end)).

%% In-memory adapter for deterministic state-machine tests. These tests do
%% NOT certify the production secrets store's crash durability or chain ABI.
with_state(Overrides, Test) ->
    Ref = make_ref(),
    put(Ref, maps:merge(#{mapping => absent, journal => absent, creates => 0,
        publishes => 0, saves => [], save_failure => none, create_result => default,
        publish_mode => normal, mapping_on_create => unchanged, read_error => none}, Overrides)),
    try Test(Ref) after erase(Ref) end.

run(Ref) ->
    Read = fun() ->
        case value(Ref, read_error) of
            none ->
                case value(Ref, mapping) of
                    absent -> {error, absent};
                    Ct -> {ok, Ct}
                end;
            Error -> Error
        end
    end,
    Load = fun() ->
        case value(Ref, journal) of
            absent -> absent;
            Record -> {ok, Record}
        end
    end,
    Save = fun(Record) ->
        Phase = maps:get(phase, Record),
        case value(Ref, save_failure) of
            Phase -> {error, journal_failure};
            _ ->
                set(Ref, journal, Record),
                set(Ref, saves, value(Ref, saves) ++ [Phase]),
                ok
        end
    end,
    Create = fun() ->
        set(Ref, creates, value(Ref, creates) + 1),
        set(Ref, phase_at_create, maps:get(phase, value(Ref, journal))),
        case value(Ref, mapping_on_create) of
            unchanged -> ok;
            OtherCt -> set(Ref, mapping, OtherCt)
        end,
        case value(Ref, create_result) of
            default -> {ok, ct(1)};
            Other -> Other
        end
    end,
    Publish = fun(Ct) ->
        set(Ref, publishes, value(Ref, publishes) + 1),
        set(Ref, phase_at_publish, maps:get(phase, value(Ref, journal))),
        set(Ref, published_candidate, Ct),
        case value(Ref, publish_mode) of
            fail -> {error, timeout};
            lost_reply -> set(Ref, mapping, Ct), {error, timeout};
            normal -> set(Ref, mapping, Ct), {ok, true}
        end
    end,
    ?S:initialize_transaction(test_journal, Read, Create, Publish, Load, Save).

value(Ref, Key) -> maps:get(Key, get(Ref)).
set(Ref, Key, Val) -> put(Ref, maps:put(Key, Val, get(Ref))), ok.
ct(N) -> aeser_api_encoder:encode(contract_pubkey, <<N:256>>).
ak(N) -> aeser_api_encoder:encode(account_pubkey, <<N:256>>).
missing_message() -> <<"Contract name not found">>.

%% Regressions for the actual source in latest-damage.tar.gz.
full_map_existing_binding_test_() ->
    Name = <<"nwc_ledger">>,
    [?_assertEqual({ok, ct(7)}, ?S:decode_contracts(Reply, Name)) || Reply <- [
        #{return_type => ok, return_value => #{Name => {address, <<7:256>>}}},
        #{<<"return_type">> => <<"ok">>, <<"return_value">> => #{Name => ct(7)}},
        #{"return_type" => "ok", "return_value" => #{"nwc_ledger" => ct(7)}}
    ]].

full_map_absence_requires_successful_map_test() ->
    ?assertEqual({error, absent}, ?S:decode_contracts(
        #{return_type => ok, return_value => #{}}, <<"nwc_ledger">>)),
    ?assertEqual({error, absent}, ?S:decode_contracts(
        #{return_type => ok, return_value => #{<<"other">> => ct(8)}}, <<"nwc_ledger">>)).

ambiguous_contract_not_found_never_initializes_test_() ->
    [?_assertNotEqual({error, absent}, ?S:decode_contracts(Reply, <<"nwc_ledger">>)) || Reply <- [
        #{return_type => revert, return_value => <<"Contract not found">>},
        #{return_type => revert, return_value => <<"Contract name not found">>},
        #{return_type => error, return_value => <<"Contract not found">>},
        {error, <<"Contract not found">>}, {error, timeout},
        #{status => 404}, #{return_type => ok}, #{return_type => ok, return_value => []},
        #{return_type => ok, return_value => #{<<"other">> => undefined}},
        #{return_type => ok, return_value => #{<<"nwc_ledger">> => <<"ct_bad">>}}
    ]].

duplicate_normalized_names_rejected_test() ->
    ?assertEqual({error, invalid_registry_contracts}, ?S:decode_contracts(
        #{return_type => ok, return_value => #{"nwc_ledger" => ct(1), <<"nwc_ledger">> => ct(2)}},
        <<"nwc_ledger">>)).

current_and_legacy_node_absence_test_() ->
    [?_assertEqual({error, not_registered}, ?S:decode_node_lookup(
        #{return_type => revert, return_value => Msg})) || Msg <- [
        <<"ACCOUNT_NOT_REGISTERED">>, "ACCOUNT_NOT_REGISTERED",
        <<"Account not registered">>, <<"Account not registered.">>
    ]].

node_unavailable_never_absent_test_() ->
    [?_assertNotEqual({error, not_registered}, ?S:decode_node_lookup(Reply)) || Reply <- [
        {error, notfound}, {error, timeout},
        #{return_type => error, return_value => <<"ACCOUNT_NOT_REGISTERED">>},
        #{return_type => revert, return_value => <<"ACCOUNT_NOT_REGISTERED: unavailable">>},
        #{return_type => revert, return_value => <<"Contract not found">>}
    ]].

node_success_and_deployment_shapes_test() ->
    ?assertEqual({ok, ct(1)}, ?S:decode_node_lookup(
        #{return_type => ok, return_value => {address, <<1:256>>}})),
    ?assertEqual({ok, ct(1)}, ?S:deployment_contract_id(
        #{return_type => ok, contract_id => ct(1)})),
    ?assertEqual({ok, ct(1)}, ?S:deployment_contract_id(
        #{"return_type" => "ok", "contract_id" => ct(1)})),
    ?assertEqual({error, deployment_unconfirmed}, ?S:deployment_contract_id(
        #{return_type => revert, contract_id => ct(1)})),
    ?assertEqual({error, deployment_unconfirmed}, ?S:deployment_contract_id(
        #{contract_id => ct(1)})).

only_confirmed_absence_enters_setup_test_() ->
    [?_assertNot(?S:confirmed_missing(Reason)) || Reason <- [
        notfound, timeout, {no_user_registry_reader_key, notfound},
        {registry_read_failed, registry_read_unavailable},
        {node_registry_read_failed, registry_contract_reverted}
    ]] ++ [?_assert(?S:confirmed_missing(account_registry_absent)),
           ?_assert(?S:confirmed_missing({ledger_absent, ct(1)}))].

raw_empty_journal_lookup_is_absence_test() ->
    ?assertEqual(absent, ?S:load_journal_with(test_key, fun() -> [] end,
        fun() -> error(decrypt_must_not_be_called) end)).

journal_storage_failure_never_becomes_absence_test_() ->
    [?_assertEqual({error, initialization_journal_unavailable},
        ?S:load_journal_with(test_key, fun() -> Reply end, fun() -> error end)) || Reply <- [
        error, notfound, {error, notfound}, {error, locked}, {error, io_error},
        [{wrong_key, encrypted}], [{test_key, encrypted}, {test_key, encrypted}]
    ]].

existing_undecodable_journal_blocks_test_() ->
    [?_assertEqual({error, initialization_journal_unavailable},
        ?S:load_journal_with(test_key, fun() -> [{test_key, encrypted}] end,
            fun() -> Reply end)) || Reply <- [error, {error, sealed}, notfound]].

existing_valid_and_corrupt_journal_test() ->
    Record = #{schema => 1, phase => submitting},
    Raw = fun() -> [{test_key, encrypted}] end,
    ?assertEqual({ok, Record}, ?S:load_journal_with(test_key, Raw,
        fun() -> {ok, term_to_binary(Record)} end)),
    ?assertEqual({error, invalid_initialization_journal}, ?S:load_journal_with(test_key, Raw,
        fun() -> {ok, <<"corrupt">>} end)),
    ?assertEqual({error, invalid_initialization_journal}, ?S:load_journal_with(test_key, Raw,
        fun() -> {ok, term_to_binary(#{schema => 99})} end)).

journal_sync_precedes_readback_test() ->
    Ref = make_ref(),
    put(Ref, []),
    Record = #{schema => 1, phase => submitting},
    try
        %% Keep assertions outside callbacks and the outer assertion macro:
        %% nested assertEqual expansions can capture the outer expected value.
        Result = ?S:save_journal_with(Record,
            fun(R) -> mark(Ref, {write, R}), ok end,
            fun() -> mark(Ref, sync), ok end,
            fun() -> mark(Ref, readback), {ok, Record} end),
        ?assertEqual(ok, Result),
        ?assertEqual([{write, Record}, sync, readback], get(Ref))
    after erase(Ref) end.

journal_sync_failure_stops_before_readback_test() ->
    Ref = make_ref(),
    put(Ref, []),
    try
        ?assertEqual({error, initialization_journal_sync_failed},
            ?S:save_journal_with(#{schema => 1, phase => submitting},
                fun(_) -> mark(Ref, write), ok end,
                fun() -> mark(Ref, sync), {error, enospc} end,
                fun() -> mark(Ref, readback), absent end)),
        ?assertEqual([write, sync], get(Ref))
    after erase(Ref) end.

journal_write_failure_skips_sync_test() ->
    Ref = make_ref(),
    put(Ref, []),
    try
        ?assertEqual({error, initialization_journal_write_failed},
            ?S:save_journal_with(#{schema => 1, phase => submitting},
                fun(_) -> mark(Ref, write), {error, enospc} end,
                fun() -> mark(Ref, sync), ok end,
                fun() -> mark(Ref, readback), absent end)),
        ?assertEqual([write], get(Ref))
    after erase(Ref) end.

resumed_candidate_must_be_durable_before_publication_test() ->
    with_state(#{journal => #{schema => 1, phase => deployed, candidate => ct(3)},
                 save_failure => deployed}, fun(Ref) ->
        ?assertEqual({error, journal_failure}, run(Ref)),
        ?assertEqual(0, value(Ref, publishes)),
        ?assertEqual(0, value(Ref, creates)),
        set(Ref, save_failure, none),
        ?assertEqual({ok, ct(3)}, run(Ref)),
        ?assertEqual([deployed, published], value(Ref, saves)),
        ?assertEqual(0, value(Ref, creates))
    end).

mark(Ref, Event) -> put(Ref, get(Ref) ++ [Event]), ok.
