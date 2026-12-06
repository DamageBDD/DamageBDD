-module(damage_mm_topup_tests).
-include_lib("eunit/include/eunit.hrl").
-define(F,damage_mm_topup_fake).

request()->#{amount_sats=>10000,max_fee_sats=>2000,reserve_sats=>10000,
             expected_address=><<"fixture-address">>}.
setup()->
    {ok,_}=application:ensure_all_started(crypto),?F:reset(),
    Prev=application:get_env(damage,mm_state_dir),
    Dir=filename:join("/tmp","dmm-topup-test-"++integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(damage,mm_state_dir,Dir),
    ok=damage_mm_config:save(<<"DAMAGEUSDT">>,(damage_mm_config:defaults())#{expected_uid=><<"123">>}),
    {Dir,Prev}.
cleanup({Dir,Prev})->
    ets:delete(damage_mm_topup_fake),
    file:del_dir_r(Dir),case Prev of {ok,V}->application:set_env(damage,mm_state_dir,V);_->application:unset_env(damage,mm_state_dir) end.
prepare()->damage_mm_topup:prepare_with(request(),?F,?F).
confirm(P)->damage_mm_topup:confirm_with(maps:get(id,P),maps:get(approval_hash,P),?F,?F).
read_status(P)->{ok,S}=damage_mm_topup:status(maps:get(id,P)),S.

topup_test_()->{foreach,fun setup/0,fun cleanup/1,[
    fun(_)->?_test(begin
        P=prepare(),?assertEqual(prepared,maps:get(state,P)),?assertEqual(1200,maps:get(fee_sats,P)),
        ?assertEqual(0,?F:get(posts)),?assertNot(maps:is_key(unsigned_tx,P))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),R=confirm(P),?assertEqual(awaiting_exchange_deposit,maps:get(state,R)),
        ?assertEqual(1,?F:get(posts)),
        ?assertError(topup_not_ready_or_already_attempted,confirm(P)),?assertEqual(1,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),?F:set(mode,send_timeout),?assertError(timeout,confirm(P)),
        ?assertEqual(broadcast_unknown,maps:get(state,read_status(P))),
        ?assertError(topup_not_ready_or_already_attempted,confirm(P)),?assertEqual(1,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        ?F:set(mode,prepare_timeout),?assertError(timeout,prepare()),
        ?assertError(unresolved_node_topup,prepare()),?assertEqual(1,?F:get(prepares)),
        ?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),?assertError(exact_topup_approval_required,
            damage_mm_topup:confirm_with(maps:get(id,P),<<"wrong">>,?F,?F)),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),?F:set(uid,<<"other-account">>),
        ?assertError(topup_requires_matching_pinned_exchange_account,confirm(P)),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),?F:set(node_id,<<"other-wallet">>),
        ?assertError(node_wallet_identity_changed,confirm(P)),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),[U,V]=?F:get(outputs),?F:set(outputs,[U#{reserved=>false},V]),
        ?assertError(prepared_inputs_no_longer_reserved,confirm(P)),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),[U,V]=?F:get(outputs),?F:set(outputs,[U,V#{reserved=>true}]),
        ?assertError(node_wallet_reserve_changed,confirm(P)),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),D=damage_mm_topup:discard_with(maps:get(id,P),?F,?F),
        ?assertEqual(discarded,maps:get(state,D)),?assertEqual(0,?F:get(posts)),
        ?assertError(topup_not_ready_or_already_attempted,confirm(P))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),_=confirm(P),
        ?assertError(topup_cannot_discard_after_broadcast_attempt,
            damage_mm_topup:discard_with(maps:get(id,P),?F,?F))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),_=confirm(P),
        R=damage_mm_topup:refresh_with(maps:get(id,P),?F,?F),
        ?assertEqual(awaiting_exchange_deposit,maps:get(state,R)),?assertEqual(1,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepare(),_=confirm(P),?F:set(deposits,[deposit(P)]),
        R=damage_mm_topup:refresh_with(maps:get(id,P),?F,?F),
        ?assertEqual(credited,maps:get(state,R)),?assertEqual(1,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        ?assertError(deposit_address_changed,
            damage_mm_topup:prepare_with((request())#{expected_address=><<"wrong">>},?F,?F)),
        ?assertEqual(0,?F:get(prepares))
    end) end,
    fun(_)->?_test(begin
        ?assertError(below_exchange_deposit_minimum,
            damage_mm_topup:prepare_with((request())#{amount_sats=>9999},?F,?F)),?assertEqual(0,?F:get(prepares))
    end) end,
    fun(_)->?_test(begin
        ?assertError(wallet_fee_cap_exceeded,
            damage_mm_topup:prepare_with((request())#{max_fee_sats=>1000},?F,?F)),
        {ok,R}=damage_mm_topup:status(),?assertEqual(prepared_unverified,maps:get(state,R)),?assertEqual(0,?F:get(posts))
    end) end
]}.
deposit(P)->#{txId=>maps:get(txid,P),id=>42,symbol=><<"btc">>,chainName=><<"btc">>,
    amount=><<"0.0001">>,status=>1,internalType=>0,lockAccount=>false}.

transaction_exact_amount_test()->
    ?F:reset(),{Hex,Id}=?F:fixture(),Tx=damage_mm_topup_tx:decode(Hex),
    ?assertEqual(Id,maps:get(txid,Tx)),[U|_]=?F:get(outputs),
    V=damage_mm_topup_tx:verify(Tx,[U],?F:address(none),10000),
    ?assertEqual(1200,maps:get(fee_sats,V)),
    ?assertException(error,_,damage_mm_topup_tx:verify(Tx,[U],?F:address(none),10001)),
    ?assertException(error,_,damage_mm_topup_tx:verify(Tx,[],?F:address(none),10000)).
unsupported_witness_unsigned_encoding_test()->
    ?assertException(error,_,damage_mm_topup_tx:decode(<<"02000000000100">>)).
wrong_deposit_or_locked_test()->
    P=#{txid=>binary:copy(<<"a">>,64),deposit_vout=>0,amount_sats=>10000},D=deposit(P),
    ?assertEqual(pending,damage_mm_topup:verified_deposit(P,[D#{lockAccount=>true}])),
    ?assertEqual(pending,damage_mm_topup:verified_deposit(P,[D#{status=>0}])),
    ?assertError(deposit_amount_mismatch,damage_mm_topup:verified_deposit(P,[D#{amount=><<"0.00009">>}])),
    ?assertError(deposit_identity_mismatch,damage_mm_topup:verified_deposit(P,[D#{chainName=><<"BSC">>}])).
no_channel_balance_counted_test()->
    ?assertError(insufficient_confirmed_native_segwit_funds,
        damage_mm_topup:select_inputs([],10000,1000,1)).
reserve_is_untouched_inputs_test()->
    ?F:reset(),
    ?assertError(insufficient_untouched_node_wallet_reserve,
        damage_mm_topup:select_inputs(?F:get(outputs),12000,60000,1)).
