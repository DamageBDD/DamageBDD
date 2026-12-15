-module(ecai_inference_orphan_recovery_tests).
-include_lib("eunit/include/eunit.hrl").

%% Exercise the real serialized callbacks and durable store without a provider.
-record(state, {nodes=#{}, leases=#{}, seq=0, health_interval_ms=30000,
    health_timeout_ms=5000, failure_threshold=2, last_probe_at=undefined,
    receipt_tab=undefined, receipt_file=undefined, probe_timer=undefined,
    config_revision=0, receipt_counts=#{}, lease_started=#{}, probes=#{}, receipt_cursors=#{}}).
-define(TAB, ecai_orphan_recovery_test_dets).

id() -> binary:copy(<<"b">>, 64).
key() -> {inference_receipt, id()}.
call(Msg, State) -> call_as(self(), Msg, State).
call_as(Caller, Msg, State) ->
    ecai_ollama_pool:handle_call(Msg, {Caller, make_ref()}, State).
recover(Attempt) ->
    {approve_orphaned_inference_retry, id(), Attempt, accept_duplicate_inference_cost}.
approve(Attempt) ->
    {approve_inference_retry, id(), Attempt, accept_duplicate_inference_cost}.
claim(Token) -> {receipt_claim, id(), #{request_id => id(), receipt_token => Token}}.

with_store(Fun) ->
    Root = filename:join("/tmp", "ecai-orphan-recovery-" ++
                         integer_to_list(erlang:unique_integer([positive]))),
    File = filename:join(Root, "receipts.dets"),
    ok = filelib:ensure_dir(File),
    {ok, ?TAB} = dets:open_file(?TAB, [{file, File}, {type, set}]),
    try Fun(#state{receipt_tab = ?TAB, receipt_file = File,
                   nodes = #{<<"ollama_pro">> => #{enabled => false}}})
    after dets:close(?TAB), file:del_dir_r(Root) end.

seed(Status, Extra, State) ->
    Receipt = maps:merge(#{request_id => id(), status => Status,
        provider => ollama, role => audit, node_id => <<"ollama_pro">>,
        model => <<"fixture-model">>, created_at => <<"2026-12-10T13:13:00Z">>}, Extra),
    ok = dets:insert(?TAB, {key(), Receipt}),
    ok = dets:sync(?TAB),
    State#state{receipt_counts = #{Status => 1}}.

raw() ->
    [{_, Receipt}] = dets:lookup(?TAB, key()),
    Receipt.

dead_owner() ->
    {Pid, Ref} = spawn_monitor(fun() -> ok end),
    receive {'DOWN', Ref, process, Pid, normal} -> Pid
    after 5000 -> error(owner_did_not_exit) end.

mutations(Token) ->
    [{receipt_sent, id(), Token, #{}},
     {receipt_complete, id(), Token, <<"late output">>, #{}},
     {receipt_uncertain, id(), Token, timeout},
     {receipt_release, id(), Token}].

assert_stale_writes(Caller, Token, State) ->
    Before = raw(),
    lists:foreach(fun(Msg) ->
        ?assertEqual({reply, {error, stale_receipt_claim}, State},
                     call_as(Caller, Msg, State)),
        ?assertEqual(Before, raw())
    end, mutations(Token)).

legacy_sent_and_claimed_recover_once_with_history_test() ->
    with_store(fun(S0) ->
        lists:foreach(fun(Status) ->
            %% No attempt, owner or token: this is an on-disk legacy receipt.
            S1 = seed(Status, #{}, S0),
            {reply, {ok, #{status := retry_approved, attempt := 2,
                          retry_history := [History]}}, S2} = call(recover(1), S1),
            ?assertEqual(Status, maps:get(status, History)),
            ?assertEqual(1, maps:get(attempt, History)),
            ?assertEqual(orphaned_retry, maps:get(recovery_kind, History)),
            ?assertEqual(true, maps:get(duplicate_inference_cost_accepted, History)),
            ?assertEqual(#{retry_approved => 1}, S2#state.receipt_counts),
            Before = raw(),
            ?assertEqual({reply, {error, {receipt_not_orphan_candidate, retry_approved}}, S2},
                         call(recover(2), S2)),
            ?assertEqual(Before, raw())
        end, [sent, claimed])
    end).

recovery_requires_ack_and_current_attempt_test() ->
    with_store(fun(S0) ->
        S = seed(sent, #{attempt => 4}, S0),
        Before = raw(),
        ?assertEqual({reply, {error, duplicate_inference_cost_acknowledgement_required}, S},
            call({approve_orphaned_inference_retry, id(), 4, no}, S)),
        lists:foreach(fun(Attempt) ->
            ?assertEqual({reply, {error, invalid_expected_attempt}, S},
                         call(recover(Attempt), S))
        end, [0, -1, <<"4">>]),
        ?assertEqual({reply, {error, stale_receipt_attempt}, S}, call(recover(3), S)),
        ?assertEqual(Before, raw())
    end).

every_node_must_be_disabled_and_all_leases_drained_test() ->
    with_store(fun(S0) ->
        S = seed(sent, #{}, S0),
        Before = raw(),
        Enabled = S#state{nodes = (S#state.nodes)#{<<"other-provider">> => #{enabled => true}}},
        ?assertEqual({reply, {error, inference_admission_enabled}, Enabled},
                     call(recover(1), Enabled)),
        %% Missing enabled defaults to active; it must not pass admission.
        DefaultEnabled = S#state{nodes = #{<<"other-provider">> => #{}}},
        ?assertEqual({reply, {error, inference_admission_enabled}, DefaultEnabled},
                     call(recover(1), DefaultEnabled)),
        Busy = S#state{leases = #{make_ref() => {<<"other-provider">>, 1, make_ref()}}},
        ?assertEqual({reply, {error, {inference_not_drained, 1}}, Busy},
                     call(recover(1), Busy)),
        ?assertEqual(Before, raw())
    end).

live_owner_cannot_be_recovered_even_without_a_lease_test() ->
    with_store(fun(S0) ->
        S = seed(sent, #{receipt_owner => self(), receipt_token => make_ref()}, S0),
        Before = raw(),
        ?assertEqual({reply, {error, receipt_owner_alive}, S}, call(recover(1), S)),
        ?assertEqual(Before, raw())
    end).

dead_local_owner_can_be_recovered_and_claim_is_revoked_test() ->
    with_store(fun(S0) ->
        Owner = dead_owner(), Token = make_ref(),
        S1 = seed(sent, #{receipt_owner => Owner, receipt_token => Token}, S0),
        {reply, {ok, #{status := retry_approved, attempt := 2}}, S2} = call(recover(1), S1),
        ?assertEqual(false, maps:is_key(receipt_owner, raw())),
        ?assertEqual(false, maps:is_key(receipt_token, raw())),
        assert_stale_writes(Owner, Token, S2)
    end).

malformed_owner_fails_closed_test() ->
    with_store(fun(S0) ->
        lists:foreach(fun(Extra) ->
            S = seed(sent, Extra, S0),
            Before = raw(),
            ?assertEqual({reply, {error, invalid_receipt_owner}, S}, call(recover(1), S)),
            ?assertEqual(Before, raw())
        end, [#{receipt_owner => undefined}, #{receipt_owner => <<"not-a-pid">>},
              #{receipt_owner => #{}}, #{receipt_token => make_ref()}])
    end).

non_candidate_states_and_cached_completion_are_preserved_test() ->
    with_store(fun(S0) ->
        lists:foreach(fun(Status) ->
            S = seed(Status, #{value => <<"cached result">>}, S0),
            Before = raw(),
            ?assertEqual({reply, {error, {receipt_not_orphan_candidate, Status}}, S},
                         call(recover(1), S)),
            ?assertEqual(Before, raw())
        end, [uncertain, retry_approved, completed]),
        S = seed(completed, #{value => <<"cached result">>, client_meta => #{tokens => 7}}, S0),
        ?assertMatch({reply, {completed, <<"cached result">>, #{tokens := 7}}, S},
                     call(claim(make_ref()), S))
    end).

recovered_attempt_completes_without_losing_history_or_cache_test() ->
    with_store(fun(S0) ->
        S1 = seed(sent, #{attempt => 3}, S0),
        {reply, {ok, _}, S2} = call(recover(3), S1),
        Token = make_ref(),
        {reply, {ok, claimed}, S3} = call(claim(Token), S2),
        ?assertEqual(4, maps:get(attempt, raw())),
        {reply, ok, S4} = call({receipt_sent, id(), Token, #{}}, S3),
        {reply, ok, S5} = call({receipt_complete, id(), Token, <<"recovered result">>,
                               #{tokens => 9}}, S4),
        ?assertEqual(#{completed => 1}, S5#state.receipt_counts),
        ?assertMatch([#{status := sent, attempt := 3, recovery_kind := orphaned_retry}],
                     maps:get(retry_history, raw())),
        ?assertMatch({reply, {completed, <<"recovered result">>, #{tokens := 9}}, S5},
                     call(claim(make_ref()), S5))
    end).

uncertain_approval_revokes_old_token_through_new_completion_test() ->
    with_store(fun(S0) ->
        OldToken = make_ref(),
        S1 = seed(uncertain, #{receipt_owner => self(), receipt_token => OldToken}, S0),
        {reply, {ok, _}, S2} = call(approve(1), S1),
        ?assertEqual(false, maps:is_key(receipt_owner, raw())),
        ?assertEqual(false, maps:is_key(receipt_token, raw())),
        assert_stale_writes(self(), OldToken, S2),
        NewToken = make_ref(), OtherOwner = dead_owner(),
        {reply, {ok, claimed}, S3} = call(claim(NewToken), S2),
        assert_stale_writes(self(), OldToken, S3),
        assert_stale_writes(OtherOwner, NewToken, S3),
        {reply, ok, S4} = call({receipt_sent, id(), NewToken, #{}}, S3),
        assert_stale_writes(self(), OldToken, S4),
        assert_stale_writes(OtherOwner, NewToken, S4),
        {reply, ok, S5} = call({receipt_complete, id(), NewToken, <<"current result">>, #{}}, S4),
        assert_stale_writes(self(), OldToken, S5),
        assert_stale_writes(OtherOwner, NewToken, S5),
        Before = raw(),
        lists:foreach(fun(Msg) ->
            ?assertEqual({reply, {error, {invalid_receipt_transition, completed}}, S5},
                         call(Msg, S5)),
            ?assertEqual(Before, raw())
        end, mutations(NewToken)),
        ?assertMatch([#{recovery_kind := uncertain_retry}], maps:get(retry_history, raw()))
    end).

untagged_protocol_is_unsupported_without_mutation_test() ->
    with_store(fun(S0) ->
        S = seed(sent, #{}, S0), Before = raw(),
        lists:foreach(fun(Msg) ->
            ?assertEqual({reply, {error, unsupported_call}, S}, call(Msg, S)),
            ?assertEqual(Before, raw())
        end, [{receipt_claim, id(), #{}}, {receipt_sent, id(), #{}},
              {receipt_complete, id(), <<"late output">>, #{}},
              {receipt_uncertain, id(), timeout}, {receipt_release, id()}])
    end).

missing_receipt_mutations_never_create_a_record_test() ->
    with_store(fun(S) ->
        lists:foreach(fun(Msg) ->
            ?assertEqual({reply, {error, not_found}, S}, call(Msg, S)),
            ?assertEqual([], dets:lookup(?TAB, key()))
        end, [recover(1), approve(1) | mutations(make_ref())])
    end).

invalid_recovery_id_does_not_access_the_store_test() ->
    S = #state{receipt_tab = unopened_orphan_test_table},
    lists:foreach(fun(Id) ->
        ?assertEqual({reply, {error, invalid_receipt_id}, S}, call(
            {approve_orphaned_inference_retry, Id, 1, accept_duplicate_inference_cost}, S))
    end, [undefined, <<>>, <<"bad">>, binary:copy(<<"g">>, 64)]).

public_receipt_hides_owner_and_token_in_current_and_history_test() ->
    with_store(fun(S0) ->
        Token = make_ref(),
        Private = #{receipt_owner => self(), receipt_token => Token},
        S = seed(sent, Private#{retry_history => [Private#{status => uncertain, attempt => 1}]}, S0),
        {reply, {ok, Public}, S} = call({inference_receipt, id()}, S),
        [History] = maps:get(retry_history, Public),
        lists:foreach(fun(Entry) ->
            ?assertEqual(false, maps:is_key(receipt_owner, Entry)),
            ?assertEqual(false, maps:is_key(receipt_token, Entry))
        end, [Public, History]),
        ?assertEqual(self(), maps:get(receipt_owner, raw())),
        ?assertEqual(Token, maps:get(receipt_token, raw()))
    end).

claim_and_sent_metadata_cannot_substitute_another_owner_or_token_test() ->
    with_store(fun(S0) ->
        Token = make_ref(), OtherToken = make_ref(), OtherOwner = dead_owner(),
        Meta = #{request_id => id(), receipt_token => Token, receipt_owner => OtherOwner},
        {reply, {ok, claimed}, S1} = call({receipt_claim, id(), Meta}, S0),
        ?assertEqual(self(), maps:get(receipt_owner, raw())),
        {reply, ok, _S2} = call({receipt_sent, id(), Token,
            #{receipt_owner => OtherOwner, receipt_token => OtherToken}}, S1),
        ?assertEqual(self(), maps:get(receipt_owner, raw())),
        ?assertEqual(Token, maps:get(receipt_token, raw()))
    end).
