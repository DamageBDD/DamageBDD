%% Apache-2.0. Synthetic executions, isolated state and fake Coinstore only.
-module(damage_mm_native_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,fmt/1,mul/2]).
-define(A,damage_mm_fake_exchange).
-define(S,<<"DAMAGEUSDT">>).
-define(SOURCES,[<<"test_one">>,<<"test_two">>]).

market(Bid,Ask) ->
    M=?A:fixture_market(),
    M#{bid=>dec(Bid),ask=>dec(Ask),bids=>[{dec(Bid),dec(10000)}],
       asks=>[{dec(Ask),dec(10000)}],rules=>(maps:get(rules,M))#{fee=>dec("0.002")}}.
write_feed(File,Price,Age) ->
    Now=erlang:system_time(millisecond)-Age,
    Rows=[#{source=>Src,quantity=><<"500">>,ts_ms=>Now-Dt,price=>Price}
          || Src<-?SOURCES,Dt<-[3000,2000,1000]],
    ok=file:write_file(File,jsx:encode(#{symbol=>?S,observations=>Rows})).
fixture(F) ->
    Dir=filename:join("/tmp","native-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Dir), Old=application:get_env(damage,mm_state_dir),
    {ok,_}=?A:start_link(),
    try
        ok=application:set_env(damage,mm_state_dir,Dir),
        File=filename:join(Dir,"executions.json"), write_feed(File,<<"0.00428">>,0),
        {ok,P}=damage_mm:native_profile(File,?SOURCES,<<"0.004">>,<<"0.0046">>),
        {ok,C}=damage_mm_config:validate(P#{enabled=>true,expected_uid=><<"42">>}),
        ?A:set(market,market("0.00420","0.00436")), ?A:set(base,dec("773798.4")),
        ?A:set(quote,dec("21.54102177240268")),
        F(damage_mm_disk:path(?S,journal),C,File)
    after
        ?A:stop(), file:del_dir_r(Dir),
        case Old of undefined -> application:unset_env(damage,mm_state_dir);
                    {ok,Value} -> application:set_env(damage,mm_state_dir,Value) end
    end.
cycle(P,C) -> cycle(P,C,fun()->ok end).
cycle(P,C,G) -> damage_mm_cycle:run(?S,C,?A,P,G).
journal(P,C) -> damage_mm_cycle:journal(P,C).
preview(P,C) ->
    damage_mm_cycle:depth_preview(?S,C,?A:market(none,?S),?A:snapshot(none),
                                 ?A:active(none,?S),journal(P,C)).
placements() -> [I||{place,I}<-?A:events()].
orders() -> ?A:active(none,?S).
foreign(Id) ->
    #{symbol=>?S,client_id=>Id,order_id=><<"7654">>,side=><<"BUY">>,filled=>0,
      price=>dec("0.00347"),quantity=>dec(1),remaining=>dec(1),status=><<"SUBMITTED">>}.

wide_clean_account_test() -> fixture(fun(P,C,F) ->
    ?A:set(market,market("0.00428","0.046")),
    ok=damage_mm_config:save(?S,#{levels=>2,fee_buffer_bps=>20,buy_budget_usdt=>2,
        max_order_usdt=>1,reserve_usdt=><<"0.25">>,sell_budget_base=>20,max_spread_bps=>20000}),
    ?assertMatch({ok,#{enabled:=false,account_order_count:=0,spread_guard_bps:=500,
        public_mid_band:=#{spread_bps_ceiling:=16596},
        blockers:=[public_spread_limit,independent_reference_required,depth_policy_off,capacity_shortfall],
        capacity:=#{minimum_available_usdt:= <<"202.054">>,
                    shortfall_usdt:= <<"180.51297822759732">>}}},damage_mm:native_check_with(201,?A)),
    ?assertMatch(#{blocked:=public_spread_limit},preview(P,C)),
    ?assertNot(filelib:is_file(P)),
    ?assertMatch({error,#{reason:=public_spread_limit,
        monitor:=#{latest_event:=#{reason:=public_spread_limit}}}},cycle(P,C)),
    ?A:set(market,market("0.00420","0.00436")), ok=file:delete(F),
    ?assertMatch(#{blocked:=reference_file_unavailable},preview(P,C)),
    ?assertMatch({error,reference_file_unavailable},damage_mm:reference_status(C)),
    ?assertEqual([],?A:events())
end).

validation_test() -> fixture(fun(_,C,F) ->
    ?assertMatch({error,_},damage_mm:native_profile(F,[<<"one">>],1,<<"1.2">>)),
    ?assertMatch({error,_},damage_mm:native_profile(F,?SOURCES,1,2)),
    ?assertMatch({error,_},damage_mm_config:validate(C#{depth_policy=>off})),
    ?assertMatch({error,_},damage_mm_config:validate(C#{max_spread_bps=>20000})),
    ?assertMatch({error,_},damage_mm_config:validate(C#{reference_price=>book_mid})),
    ?assertMatch({error,_},damage_mm_config:validate(C#{native_policy=>off})),
    ?assertMatch({error,_},damage_mm_config:validate(C#{refresh_ms=>60000})),
    ?assertMatch({ok,#{price:= <<"0.00428">>,divergence_bps:=0}},damage_mm:reference_status(C)),
    ok=damage_mm_config:save(?S,C),
    ?assertEqual(C,damage_mm_config:load(?S))
end).

successful_ladder_and_expiry_test() -> fixture(fun(P,C,F) ->
    ?assertMatch(#{mode:=read_only,depth_check:=ok,planned:=#{spread_bps_ceiling:=141},
                   inventory_sizing:=#{buy_cut_bps:=98},reference_data:=#{price:= <<"0.00428">>}},
                 preview(P,C)),
    ?assertNot(filelib:is_file(P)),?assertEqual([],?A:events()),
    ok=damage_mm_config:save(?S,C),
    ?assertMatch({ok,#{active_orders:=4,owned_depth:=#{spread_bps_ceiling:=141},
        monitor:=#{latest_event:=#{owned:=#{check:=ok}}},
        performance:=#{buy:=#{quantity_damage:= <<"0">>}}}},cycle(P,C)),
    ?assertEqual([<<"BUY">>,<<"SELL">>,<<"BUY">>,<<"SELL">>],
        [maps:get(side,?A:order(none,I))||I<-placements()]),
    ?assertMatch({ok,#{active_orders:=4}},cycle(P,C)),
    ?assertEqual(4,length(?A:events())),
    ?assertMatch({ok,#{mode:=journal_only,configured:=true,history:=[#{kind:=observation}|_]}},
                 damage_mm:native_report()),
    write_feed(F,<<"0.00428">>,62000),
    ?assertMatch({error,#{reason:=stale_reference,cleanup:=confirmed,
             monitor:=#{latest_event:=#{kind:=stale}}}},cycle(P,C)),
    ?assertEqual([],orders()), ?assertEqual(4,length(placements())),
    write_feed(F,<<"0.00428">>,0),
    ?assertMatch({error,#{reason:=daily_submission_limit}},cycle(P,C)),
    ?assertEqual(4,length(placements()))
end).

daily_debit_and_rollover_test() -> fixture(fun(P,C,_) ->
    N=maps:get(native_policy,C), R=maps:get(risk,N),
    Buy=C#{native_policy=>N#{risk=>R#{daily_buy_usdt=><<"1.96">>}}},
    Sell=C#{native_policy=>N#{risk=>R#{daily_sell_base=>1}}},
    ?assertMatch(#{blocked:=daily_buy_limit},preview(P,Buy)),
    ?assertMatch({error,#{reason:=daily_buy_limit}},cycle(P,Buy)),
    ?assertMatch({error,#{reason:=daily_sell_limit}},cycle(P,Sell)),
    ?assertEqual([],?A:events()),
    ?A:set(mode,reject),
    ?assertMatch({error,#{reason:=order_rejected}},cycle(P,C)),
    J=journal(P,C), ?assert(maps:get(native_buy_debit,J)>0),
    ?assertMatch(#{blocked:=daily_buy_limit},preview(P,C)),
    Yesterday=J#{day=>maps:get(day,J)-1,native_sell_debit=>dec(500)},
    ok=damage_mm_disk:write(P,Yesterday),
    ?assertMatch(#{depth_check:=ok,native_limits:=#{buy_left_usdt:= <<"2">>,
                                                    sell_left_base:= <<"500">>}},preview(P,C)),
    ?assertEqual(Yesterday,journal(P,C)),
    ?A:set(mode,normal),?assertMatch({ok,#{active_orders:=4}},cycle(P,C)),
    ?assert(maps:get(native_sell_debit,journal(P,C))<dec(500))
end).

foreign_prefix_stays_untouched_test() -> fixture(fun(P,C,_) ->
    Other=foreign(damage_mm_plan:new_id(?S)), ?A:inject(Other),
    ?assertMatch(#{blocked:=external_account_order},preview(P,C)),
    ?assertMatch({error,#{reason:=external_account_order}},cycle(P,C)),
    ?assertEqual([],?A:events()), ?assertEqual([Other],orders())
end).

mid_batch_external_order_test() -> fixture(fun(P,C,_) ->
    Other=foreign(<<"manual">>),
    Guard=fun()->case placements() of [_]->?A:inject(Other); _->ok end end,
    ?assertMatch({error,#{reason:=external_account_order,cleanup:=confirmed}},cycle(P,C,Guard)),
    ?assertEqual(1,length(placements())), ?assertEqual([Other],orders())
end).

mid_batch_rules_change_test() -> fixture(fun(P,C,_) ->
    M=market("0.00420","0.00436"),
    Guard=fun()->case placements() of
        [_]->?A:set(market,M#{rules=>(maps:get(rules,M))#{fee=>dec("0.003")}});
        _->ok end end,
    ?assertMatch({error,#{reason:=market_rules_changed,cleanup:=confirmed}},cycle(P,C,Guard)),
    ?assertEqual(1,length(placements())), ?assertEqual([],orders())
end).

stale_after_durable_intent_test() -> fixture(fun(P,C,F) ->
    Guard=fun() ->
        case maps:values(maps:get(orders,journal(P,C))) of
            [#{phase:=place_pending}] -> write_feed(F,<<"0.00428">>,65000);
            _ -> ok
        end
    end,
    ?assertMatch({error,#{reason:=stale_reference,cleanup:=confirmed}},cycle(P,C,Guard)),
    ?assertMatch(#{submitted:=0,orders:=Os} when map_size(Os)=:=0,journal(P,C)),
    ?assertEqual([],?A:events())
end).

price_limits_test() -> fixture(fun(P,C,F) ->
    write_feed(F,<<"0.005">>,0),?assertMatch(#{blocked:=reference_outside_price_bounds},preview(P,C)),
    write_feed(F,<<"0.0044">>,0),?assertMatch(#{blocked:=reference_outside_external_book},preview(P,C)),
    write_feed(F,<<"0.00428">>,50000),?assertMatch(#{blocked:=reference_expiring},preview(P,C)),
    write_feed(F,<<"0.00428">>,0),?assertMatch(#{blocked:=quote_outside_risk_limits},
                                              preview(P,C#{level_step_bps=>200})),
    ?assertEqual([],?A:events())
end).

fill_accounting_before_terminal_removal_test() -> fixture(fun(P,C,_) ->
    ?assertMatch({ok,#{active_orders:=4}},cycle(P,C)),
    [Id|_]=placements(), O=?A:order(none,Id), Q=maps:get(quantity,O), Price=maps:get(price,O),
    ?A:inject(O#{status=><<"PARTIAL_FILLED">>,filled=>dec(1),remaining=>Q-dec(1),
                 cum_amount=>Price}),
    ?assertMatch({ok,#{performance:=#{buy:=#{quantity_damage:= <<"1">>}}}},cycle(P,C)),
    ?assertMatch({ok,#{performance:=#{buy:=#{quantity_damage:= <<"1">>}}}},cycle(P,C)),
    N=mul(Price,Q),
    ?A:inject(O#{status=><<"FILLED">>,filled=>Q,remaining=>0,cum_amount=>N}),
    {error,#{performance:=#{buy:=Totals},cleanup:=confirmed}}=cycle(P,C),
    ?assertEqual(fmt(Q),maps:get(quantity_damage,Totals)),
    ?assertEqual(fmt(N),maps:get(gross_usdt,Totals)),
    ?assertEqual([],orders()), ?assertEqual(4,length(placements()))
end).

cum_amount_test() ->
    Row=#{ordStatus=><<"FILLED">>,clOrdId=><<"abc">>,ordId=><<"321">>,symbol=>?S,
          side=><<"BUY">>,ordPrice=><<"0.5">>,ordQty=>2,leavesQty=>0,cumQty=>2},
    ?assertMatch(#{cum_amount:=unavailable},damage_mm_coinstore:decode_order(Row)),
    ?assertMatch(#{cum_amount:=unavailable},damage_mm_coinstore:decode_order(Row#{cumAmt=>null})),
    ?assertMatch(#{cum_amount:=1000000000000000000},
                 damage_mm_coinstore:decode_order(Row#{cumAmt=><<"1">>})).

activation_preflight_test() -> fixture(fun(P,C,F) ->
    Activate=fun() -> damage_mm:native_activation(?S,C,?A,none,?A:snapshot(none)) end,
    ?assertEqual(ok,Activate()),
    ?A:set(market,market("0.00428","0.046")),
    ?assertError(public_spread_limit,Activate()),
    ?A:set(market,market("0.00420","0.00436")),
    write_feed(F,<<"0.00428">>,61000),
    ?assertError(stale_reference,Activate()),
    ?A:inject(foreign(<<"manual">>)),
    ?assertError(external_account_order,Activate()),
    ?assertEqual([],?A:events()),?assertNot(filelib:is_file(P)),
    ?assertNot(filelib:is_file(damage_mm_disk:path(?S,config)))
end).

unknown_retains_debit_test() -> fixture(fun(P,C,_) ->
    ?A:set(mode,invisible_timeout),
    ?assertMatch({error,#{reason:=order_outcome_unknown,cleanup:=pending}},cycle(P,C)),
    J=journal(P,C), ?assert(maps:get(native_buy_debit,J)>0),
    ?assertMatch({error,#{reason:=awaiting_terminal_order_confirmation}},cycle(P,C)),
    ?assertEqual(1,length(placements())),
    ?assertEqual(maps:get(native_buy_debit,J),maps:get(native_buy_debit,journal(P,C)))
end).

ttl_blocks_second_ladder_test() -> fixture(fun(P,C,_) ->
    ?assertMatch({ok,#{active_orders:=4}},cycle(P,C)),
    J=journal(P,C),
    ok=damage_mm_disk:write(P,J#{last_quote_ms=>maps:get(last_quote_ms,J)-61000}),
    ?assertMatch({error,#{reason:=daily_submission_limit,cleanup:=confirmed}},cycle(P,C)),
    ?assertEqual([],orders()),?assertEqual(4,length(placements()))
end).

mid_batch_fill_test() -> fixture(fun(P,C,_) ->
    Guard=fun()->case placements() of
        [Id] ->
            O=?A:order(none,Id),
            ?A:inject(O#{status=><<"PARTIAL_FILLED">>,filled=>dec(1),
                remaining=>maps:get(quantity,O)-dec(1),cum_amount=>maps:get(price,O)});
        _ -> ok end end,
    ?assertMatch({error,#{reason:=active_set_changed_during_placement,cleanup:=confirmed,
        performance:=#{buy:=#{quantity_damage:= <<"1">>}}}},cycle(P,C,Guard)),
    ?assertEqual([],orders()), ?assertEqual(1,length(placements()))
end).
