-module(damage_mm_allocation_tests).
-include_lib("eunit/include/eunit.hrl").
-define(F,damage_mm_allocation_fake).

request()->#{amount=>{sats,10000},reserve_sats=>10000,max_fee_sats=>2000,
             max_fee_bps=>2000,request_id=><<"allocation-test-1">>}.
setup()->
    {ok,_}=application:ensure_all_started(crypto),?F:reset(),
    Prev=application:get_env(damage,mm_state_dir),
    Dir=filename:join("/tmp","dmm-allocate-"++integer_to_list(erlang:unique_integer([positive]))),
    application:set_env(damage,mm_state_dir,Dir),
    ok=damage_mm_config:save(<<"DAMAGEUSDT">>,(damage_mm_config:defaults())#{expected_uid=><<"123">>}),
    {Dir,Prev}.
cleanup({Dir,Prev})->
    ets:delete(?F),file:del_dir_r(Dir),
    case Prev of {ok,V}->application:set_env(damage,mm_state_dir,V);_->application:unset_env(damage,mm_state_dir) end.
run(P)->damage_mm_topup:allocate_with(P,?F,?F).
prepared()->run((request())#{mode=>prepare}).

allocation_test_()->{foreach,fun setup/0,fun cleanup/1,[
    fun({Dir,_})->?_test(begin
        P=run(request()),?assertEqual(preview_only,maps:get(mode,P)),
        ?assertEqual(10000,maps:get(amount_sats,P)),?assertEqual(0,?F:get(prepares)),
        ?assertEqual(0,?F:get(posts)),?assertNot(filelib:is_dir(filename:join(Dir,"node-btc-topups")))
    end) end,
    fun(_)->?_test(begin
        P=prepared(),?assertEqual(prepared,maps:get(state,P)),?assertEqual(250,maps:get(fee_sats,P)),
        ?assertEqual(1,?F:get(prepares)),?assertEqual(0,?F:get(posts)),
        ?assertEqual(<<"fixture-address">>,maps:get(address,P)),?assertNot(maps:is_key(unsigned_tx,P))
    end) end,
    fun(_)->?_test(begin
        P=run((request())#{mode=>send}),?assertEqual(awaiting_exchange_deposit,maps:get(state,P)),
        Q=run((request())#{mode=>send}),?assertEqual(maps:get(id,P),maps:get(id,Q)),
        ?assertEqual(1,?F:get(prepares)),?assertEqual(1,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepared(),Q=run((request())#{mode=>prepare}),?assertEqual(maps:get(id,P),maps:get(id,Q)),
        _=run((request())#{mode=>send}),?assertEqual(1,?F:get(prepares)),?assertEqual(1,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        _=prepared(),?assertError(allocation_request_id_conflict,
            run((request())#{mode=>send,amount=>{sats,11000}})),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        ?F:set(mode,send_timeout),?assertError(timeout,run((request())#{mode=>send})),
        P=run((request())#{mode=>send}),?assertEqual(broadcast_unknown,maps:get(state,P)),
        ?assertEqual(1,?F:get(posts)),?assertEqual(1,?F:get(prepares))
    end) end,
    fun(_)->?_test(begin
        ?F:set(mode,prepare_timeout),?assertError(timeout,run((request())#{mode=>send})),
        P=run((request())#{mode=>send}),?assertEqual(prepare_unknown,maps:get(state,P)),
        ?assertEqual(0,?F:get(posts)),?assertEqual(1,?F:get(prepares))
    end) end,
    fun(_)->?_test(begin
        ?F:set(fee,1200),
        P=(request())#{mode=>send,max_fee_sats=>1000},
        ?assertError(wallet_fee_cap_exceeded,run(P)),
        Q=run(P),?assertEqual(prepared_unverified,maps:get(state,Q)),
        ?assertEqual(1200,maps:get(fee_sats,Q)),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=(request())#{mode=>prepare,amount=>{percent,25}},Q=run(P),
        ?assertEqual(12000,maps:get(amount_sats,Q)),
        R=run(P),?assertEqual(maps:get(amount_sats,Q),maps:get(amount_sats,R)),?assertEqual(1,?F:get(prepares))
    end) end,
    fun(_)->?_test(begin
        ?F:set(uid,<<"wrong">>),?assertError(topup_requires_matching_pinned_exchange_account,run(request())),
        ?assertEqual(0,?F:get(prepares))
    end) end,
    fun(_)->?_test(begin
        _=prepared(),?F:set(uid,<<"wrong">>),
        ?assertError(topup_requires_matching_pinned_exchange_account,run((request())#{mode=>send})),
        ?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        _=prepared(),?F:set(address,<<"changed">>),
        ?assertError(deposit_address_changed,run((request())#{mode=>send})),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        _=prepared(),?F:set(node_id,<<"changed">>),
        ?assertError(node_wallet_identity_changed,run((request())#{mode=>send})),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        _=prepared(),?assertError(unresolved_node_topup,
            run((request())#{mode=>send,request_id=><<"second-request">>})),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=run((request())#{mode=>send}),
        ?F:set(deposits,[#{txId=>maps:get(txid,P),id=>42,symbol=><<"BTC">>,chainName=><<"BTC">>,
            amount=><<"0.0001">>,status=>1,internalType=>0,lockAccount=>false}]),
        _=damage_mm_topup:refresh_with(maps:get(id,P),?F,?F),
        R=run((request())#{mode=>send}),?assertEqual(credited,maps:get(state,R)),?assertEqual(1,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        P=prepared(),_=damage_mm_topup:discard_with(maps:get(id,P),?F,?F),
        R=run((request())#{mode=>send}),?assertEqual(discarded,maps:get(state,R)),?assertEqual(0,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        ?F:set(mode,fail_second_snapshot),P=(request())#{mode=>send},
        ?assertError(exchange_transport_error,run(P)),?assertEqual(0,?F:get(prepares)),
        ?F:set(mode,normal),R=run(P),?assertEqual(awaiting_exchange_deposit,maps:get(state,R)),
        ?assertEqual(1,?F:get(prepares)),?assertEqual(1,?F:get(posts))
    end) end,
    fun(_)->?_test(begin
        ?F:set(outputs,[]),?assertError(insufficient_allocation_capacity,run(request())),
        ?assertEqual(0,?F:get(prepares))
    end) end
]}.

unit_test_()->[
    ?_assertEqual({sats,250000},maps:get(amount,damage_mm_allocation:options(#{amount=>{btc,<<"0.0025">>}}))),
    ?_assertEqual({sats,1},maps:get(amount,damage_mm_allocation:options(#{amount=>{btc,<<"0.00000001">>}}))),
    ?_assertError(btc_amount_has_sub_satoshi_precision,damage_mm_allocation:options(#{amount=>{btc,<<"0.000000001">>}})),
    ?_assertError(invalid_allocation_amount,damage_mm_allocation:options(#{amount=>{btc,0.0025}})),
    ?_assertError(invalid_allocation_amount,damage_mm_allocation:options(#{amount=>{sats,-1}})),
    ?_assertError(invalid_allocation_percentage,damage_mm_allocation:options(#{amount=>{percent,101}})),
    ?_assertError(invalid_allocation_percentage,damage_mm_allocation:options(#{amount=>{percent,0}})),
    ?_assertError(allocation_request_id_required,damage_mm_allocation:options(#{amount=>{sats,1000},mode=>send})),
    ?_assertError(allocation_request_id_required,damage_mm_allocation:options(#{amount=>{sats,1000},mode=>send,request_id=><<"../a">>})),
    ?_assertError(invalid_allocation_option,damage_mm_allocation:options(#{amount=>{sats,1000},address=><<"other">>})),
    ?_assertError(invalid_allocation_limit,damage_mm_allocation:options(#{amount=>{sats,1000},max_fee_bps=>0})),
    ?_assertError(invalid_allocation_feerate,damage_mm_allocation:options(#{amount=>{sats,1000},feerate=><<"urgent">>}))
].

fee_limit_test()->
    W=#{network=><<"bitcoin">>,outputs=>[#{outpoint=><<"u">>,sats=>1000000,
        reserved=>false,native_segwit=>true,confirmations=>6}]},
    P=damage_mm_allocation:options(#{amount=>{sats,250000},reserve_sats=>0,max_fee_sats=>10000,max_fee_bps=>40}),
    R=damage_mm_allocation:size(P,W),?assertEqual(1000,maps:get(max_fee_sats,R)).
reserve_not_change_test()->
    U=#{outpoint=><<"u">>,sats=>1000000,reserved=>false,native_segwit=>true,confirmations=>6},
    C=damage_mm_allocation:capacity([U],100000,1),?assertEqual(0,maps:get(input_capacity_sats,C)).
exact_units_share_hash_test()->
    {ok,_}=application:ensure_all_started(crypto),
    A=damage_mm_allocation:options(#{amount=>{btc,<<"0.0025">>}}),
    B=damage_mm_allocation:options(#{amount=>{sats,250000}}),
    ?assertEqual(damage_mm_allocation:request_hash(A),damage_mm_allocation:request_hash(B)).
