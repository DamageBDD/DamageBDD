-module(damage_mm_allocation_balance_tests).
-include_lib("eunit/include/eunit.hrl").
output(Id,N,C,R,Native)->#{outpoint=>Id,sats=>N,confirmations=>C,reserved=>R,native_segwit=>Native}.
wallet(Os)->#{network=><<"bitcoin">>,height=>100,outputs=>Os,
              lightning=>#{state=>reported,local_msat=><<"9000000000">>,local_sats=><<"9000000">>,
                           channel_count=>2,connected_channels=>1,allocation_eligible=>false}}.
sample()->wallet([output(<<"a:0">>,500000,5,false,true),
                  output(<<"b:0">>,100000,10,false,true),
                  output(<<"c:0">>,25000,5,true,true),
                  output(<<"d:0">>,50000,0,false,true)]).

balance_partition_test()->
    R=damage_mm_allocation_balance:summarize(sample(),#{}),
    O=maps:get(onchain,R),C=maps:get(capacity,R),
    ?assertEqual(<<"675000">>,maps:get(total_sats,O)),
    ?assertEqual(<<"600000">>,maps:get(confirmed_unreserved_sats,O)),
    ?assertEqual(<<"25000">>,maps:get(confirmed_reserved_sats,O)),
    ?assertEqual(<<"50000">>,maps:get(pending_sats,O)),
    ?assertEqual(<<"500000">>,maps:get(input_capacity_sats,C)),
    ?assertEqual(<<"499000">>,maps:get(percentage_base_sats,C)),
    ?assertEqual(<<"100000">>,maps:get(retained_confirmed_sats,C)).

one_large_output_is_not_spendable_reserve_test()->
    R=damage_mm_allocation_balance:summarize(wallet([output(<<"a:0">>,500000,1,false,true)]),#{}),
    ?assertEqual(<<"500000">>,maps:get(confirmed_unreserved_sats,maps:get(onchain,R))),
    C=maps:get(capacity,R),?assertEqual(<<"0">>,maps:get(input_capacity_sats,C)),
    ?assertEqual(reserve_or_output_layout,maps:get(reason,C)).

zero_is_real_when_wallet_is_empty_test()->
    R=damage_mm_allocation_balance:summarize(wallet([]),#{}),
    ?assertEqual(<<"0">>,maps:get(total_sats,maps:get(onchain,R))),
    ?assertEqual(no_confirmed_unreserved_outputs,maps:get(reason,maps:get(capacity,R))).

channels_never_increase_capacity_test()->
    R=damage_mm_allocation_balance:summarize(sample(),#{}),
    ?assertEqual(false,maps:get(allocation_eligible,maps:get(lightning,R))),
    ?assertEqual(true,maps:get(excluded_channel_funds,maps:get(capacity,R))),
    ?assertEqual(<<"500000">>,maps:get(input_capacity_sats,maps:get(capacity,R))).

missing_channel_data_is_unknown_test()->
    R=damage_mm_allocation_balance:summarize(maps:remove(lightning,sample()),#{}),
    ?assertEqual(#{state=>unavailable,allocation_eligible=>false},maps:get(lightning,R)).

no_utxos_or_node_id_returned_test()->
    W=(sample())#{node_id=><<"private-node-metadata">>},
    R=damage_mm_allocation_balance:summarize(W,#{}),
    ?assertNot(maps:is_key(outputs,R)),?assertNot(maps:is_key(node_id,R)),
    ?assertEqual(nomatch,binary:match(term_to_binary(R),<<"private-node-metadata">>)),
    ?assertEqual(nomatch,binary:match(term_to_binary(R),<<"a:0">>)).

reserved_pending_not_double_counted_test()->
    R=damage_mm_allocation_balance:summarize(wallet([output(<<"a:0">>,50000,0,true,true)]),#{}),
    O=maps:get(onchain,R),?assertEqual(<<"50000">>,maps:get(total_sats,O)),
    ?assertEqual(<<"0">>,maps:get(confirmed_reserved_sats,O)),
    ?assertEqual(<<"50000">>,maps:get(pending_sats,O)).

spent_outputs_excluded_test()->
    O=(output(<<"a:0">>,999999,100,false,true))#{status=><<"spent">>},
    R=damage_mm_allocation_balance:summarize(wallet([O]),#{}),
    ?assertEqual(<<"0">>,maps:get(total_sats,maps:get(onchain,R))).

confirmation_and_script_constraints_test()->
    W=wallet([output(<<"a:0">>,500000,1,false,true),output(<<"b:0">>,100000,5,false,false)]),
    R=damage_mm_allocation_balance:summarize(W,#{minconf=>2,reserve_sats=>0}),
    ?assertEqual(<<"100000">>,maps:get(confirmed_unreserved_sats,maps:get(onchain,R))),
    ?assertEqual(<<"0">>,maps:get(input_capacity_sats,maps:get(capacity,R))).

fee_allowance_cannot_create_negative_capacity_test()->
    R=damage_mm_allocation_balance:summarize(wallet([output(<<"a:0">>,500,5,false,true)]),#{reserve_sats=>0}),
    C=maps:get(capacity,R),?assertEqual(<<"0">>,maps:get(percentage_base_sats,C)),
    ?assertEqual(fee_allowance_exceeds_capacity,maps:get(reason,C)).

stale_error_keeps_original_observation_test()->
    S=#{wallet=>sample(),observed_ms=>123456,observed_mono=>erlang:monotonic_time(millisecond),
        last_error=>node_balance_timeout,task=>undefined},
    R=damage_mm_allocation_balance:public(S,#{}),
    ?assertEqual(stale,maps:get(state,R)),?assertEqual(false,maps:get(allocation_eligible,R)),
    ?assertEqual(123456,maps:get(observed_ms,R)),
    ?assertEqual(<<"675000">>,maps:get(total_sats,maps:get(onchain,R))).

stale_age_disables_capacity_test()->
    S=#{wallet=>sample(),observed_ms=>123456,observed_mono=>erlang:monotonic_time(millisecond)-61000,
        last_error=>none,task=>undefined},
    ?assertEqual(stale,maps:get(state,damage_mm_allocation_balance:public(S,#{}))).

fresh_snapshot_test()->
    S=#{wallet=>sample(),observed_ms=>123456,observed_mono=>erlang:monotonic_time(millisecond),
        last_error=>none,task=>undefined},
    R=damage_mm_allocation_balance:public(S,#{}),
    ?assertEqual(ready,maps:get(state,R)),?assertEqual(true,maps:get(allocation_eligible,R)).

unavailable_is_not_zero_test()->
    R=damage_mm_allocation_balance:public(#{wallet=>undefined,last_error=>node_balance_timeout},#{}),
    ?assertEqual(unavailable,maps:get(state,R)),?assertNot(maps:is_key(onchain,R)).

limits_test_()->[
    ?_assertError(invalid_balance_option,damage_mm_allocation_balance:limits(#{amount=>1})),
    ?_assertError(invalid_balance_limit,damage_mm_allocation_balance:limits(#{reserve_sats=>-1})),
    ?_assertError(invalid_balance_limit,damage_mm_allocation_balance:limits(#{minconf=>0})),
    ?_assertError(invalid_balance_limit,damage_mm_allocation_balance:limits(#{max_fee_sats=>0})),
    ?_assertError(invalid_balance_limit,damage_mm_allocation_balance:limits(#{reserve_sats=>1.0})),
    ?_assertError(invalid_node_wallet_snapshot,damage_mm_allocation_balance:summarize(#{network=><<"testnet">>,outputs=>[]},#{})),
    ?_assertError(invalid_wallet_amount,damage_mm_allocation_balance:summarize(wallet([output(<<"a">>,-1,1,false,true)]),#{})),
    ?_assertError(invalid_wallet_reservation,damage_mm_allocation_balance:summarize(wallet([output(<<"a">>,1,1,undefined,true)]),#{}))
].

http_balance_request_is_strict_test_()->[
    ?_assertEqual(#{reserve_sats=>100000,max_fee_sats=>1000,minconf=>1},
        damage_mm_allocation_http:decode_action(balance,#{})),
    ?_assertError(unknown_request_field,damage_mm_allocation_http:decode_action(balance,#{<<"mode">>=><<"send">>})),
    ?_assertError(unknown_request_field,damage_mm_allocation_http:decode_action(balance,#{<<"wallet">>=><<"other">>})),
    ?_assertError(integer_required,damage_mm_allocation_http:decode_action(balance,#{<<"minconf">>=>1.0}))
].

lightning_normalization_test()->
    R=damage_mm_topup_wallet:lightning_summary([
        #{our_amount_msat=>1001500,connected=>true},
        #{<<"our_amount_msat">>=><<"2500msat">>,<<"connected">>=>false}]),
    ?assertEqual(<<"1004000">>,maps:get(local_msat,R)),
    ?assertEqual(<<"1004">>,maps:get(local_sats,R)),
    ?assertEqual(2,maps:get(channel_count,R)),
    ?assertEqual(1,maps:get(connected_channels,R)),
    ?assertEqual(false,maps:get(allocation_eligible,R)).

lightning_missing_and_malformed_test_()->[
    ?_assertEqual(unavailable,maps:get(state,damage_mm_topup_wallet:lightning_summary(undefined))),
    ?_assertEqual(unavailable,maps:get(state,damage_mm_topup_wallet:lightning_summary([#{}]))),
    ?_assertEqual(unavailable,maps:get(state,damage_mm_topup_wallet:lightning_summary([#{our_amount_msat=>-1}]))),
    ?_assertEqual(<<"0">>,maps:get(local_sats,damage_mm_topup_wallet:lightning_summary([])))
].
