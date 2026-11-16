-module(damage_mm_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,fmt/1]).

fixed_point_test()->
    ?assertEqual(<<"0.064">>,fmt(dec(<<"0.064000">>))),
    ?assertEqual(dec(1),damage_mm_math:step(0)),
    ?assertEqual(dec(<<"0.00001">>),damage_mm_math:step(5)),
    ?assertEqual(dec(<<"0.01">>),damage_mm_math:step(2)),
    ?assertError(invalid_decimal,dec(0.064)),
    ?assertError(invalid_decimal,dec(<<"1junk">>)),
    ?assertException(error,_,dec(<<"0.0000000000000000001">>)).

config_limits_test()->
    ?assertMatch({ok,_},damage_mm_config:validate(#{})),
    ?assertMatch({error,_},damage_mm_config:validate(#{enabled=>true})),
    ?assertMatch({error,_},damage_mm_config:validate(#{levels=>100})),
    ?assertMatch({error,_},damage_mm_config:validate(#{api_secret=><<"never-store">>})),
    ?assertMatch({error,_},damage_mm_config:validate(#{max_order_usdt=><<"0">>})).

placement_error_classification_test()->
    ?assertMatch({unknown,_},damage_mm_coinstore:placement_error(<<"3111">>)),
    ?assertMatch({unknown,_},damage_mm_coinstore:placement_error(<<"102150808">>)),
    ?assertMatch({unknown,_},damage_mm_coinstore:placement_error(<<"internal-error">>)),
    ?assertMatch({rejected,_},damage_mm_coinstore:placement_error(<<"3113">>)).

precision_metadata_test()->
    R=#{<<"symbolCode">>=><<"DAMAGEUSDT">>,<<"openTrade">>=>true,
        <<"tickSz">>=>5,<<"lotSz">>=>2,<<"minLmtPr">>=><<"0.001">>,
        <<"minLmtSz">>=><<"10">>,<<"makerFee">>=><<"0.001">>,
        <<"tradeCurrencyCode">>=><<"damage">>,<<"quoteCurrencyCode">>=><<"usdt">>},
    Rules=damage_mm_coinstore:decode_rules([R],<<"DAMAGEUSDT">>),
    ?assertEqual(dec(<<"0.00001">>),maps:get(tick,Rules)),
    ?assertEqual(dec(<<"0.01">>),maps:get(lot,Rules)),
    ?assertNotEqual(maps:get(tick,Rules),maps:get(min_price,Rules)).

wide_spread_is_opt_in_test()->
    M=market(), C=damage_mm_config:defaults(),
    ?assertError(spread_requires_explicit_reference,damage_mm_plan:reference(M,[],C)),
    ?assertEqual(dec(<<"0.032695">>),damage_mm_plan:reference(M,[],C#{max_spread_bps=>20000})).

inside_spread_and_funding_test()->
    C=config(), M=market(), Snap=snapshot(),
    P=damage_mm_plan:quotes(<<"DAMAGEUSDT">>,M,Snap,[],C),
    Qs=maps:get(quotes,P),
    Buys=[Q||Q<-Qs,maps:get(side,Q)=:= <<"BUY">>],
    Sells=[Q||Q<-Qs,maps:get(side,Q)=:= <<"SELL">>],
    ?assert(Buys=/=[] andalso Sells=/=[]),
    ?assert(lists:all(fun(Q)->maps:get(price,Q)>maps:get(bid,M) end,Buys)),
    ?assert(lists:all(fun(Q)->maps:get(price,Q)<maps:get(ask,M) end,Sells)),
    ?assert(lists:max([maps:get(price,Q)||Q<-Buys])<lists:min([maps:get(price,Q)||Q<-Sells])),
    Fee=maps:get(fee,P),
    ?assert(lists:sum([damage_mm_math:cost(maps:get(price,Q),maps:get(quantity,Q),Fee)||Q<-Buys])
            =<dec(maps:get(buy_budget_usdt,C))),
    ?assert(lists:sum([maps:get(quantity,Q)||Q<-Sells])=<dec(maps:get(sell_budget_base,C))).

empty_wallet_test()->
    S=(snapshot())#{balances=>#{}},
    ?assertEqual([],maps:get(quotes,damage_mm_plan:quotes(<<"DAMAGEUSDT">>,market(),S,[],config()))).

own_quotes_do_not_steer_reference_test()->
    S = <<"DAMAGEUSDT">>, O=order(<<"BUY">>,<<"0.03">>,<<"10">>,damage_mm_plan:new_id(S)),
    M0=market(),M=M0#{bids=>[{dec(<<"0.03">>),dec(10)}|maps:get(bids,M0)],bid=>dec(<<"0.03">>)},
    ?assertEqual(dec(<<"0.032695">>),damage_mm_plan:reference(M,[O],config())).

stale_market_test()->
    M=(market())#{fetched_mono=>erlang:monotonic_time(millisecond)-60001},
    ?assertError(stale_market,damage_mm_plan:fresh(M,config())).

opposite_manual_order_guard_test()->
    Q=#{side=><<"BUY">>,price=>dec(<<"0.03">>),quantity=>dec(200)},
    Manual=order(<<"SELL">>,<<"0.02">>,<<"100">>,<<"manual">>),
    ?assertException(error,_,damage_mm_plan:affordable(Q,market(),snapshot(),{[Manual],config()})).

ownership_namespace_test()->
    O=order(<<"BUY">>,<<"0.01">>,<<"100">>,<<"manual">>),
    ?assertNot(damage_mm_plan:owns(O,<<"DAMAGEUSDT">>)),
    Id=damage_mm_plan:new_id(<<"DAMAGEUSDT">>),?assertEqual(32,byte_size(Id)),
    ?assert(damage_mm_plan:owns(O#{client_id=>Id},<<"DAMAGEUSDT">>)),
    ?assertNot(damage_mm_plan:owns(O#{client_id=>Id},<<"BTCUSDT">>)).

cycle_test_()->
    {foreach,fun setup/0,fun cleanup/1,[
        fun(P)->?_test(normal_cycle(P)) end,
        fun(P)->?_test(cancel_ack_is_not_confirmation(P)) end,
        fun(P)->?_test(invisible_submission_blocks_replacement(P)) end,
        fun(P)->?_test(accepted_timeout_recovers_without_duplicate(P)) end,
        fun(P)->?_test(manual_order_is_untouched(P)) end,
        fun(P)->?_test(pause_cancels_and_persists(P)) end,
        fun(P)->?_test(account_switch_blocks_all_writes(P)) end,
        fun(P)->?_test(rejection_not_reported_as_placed(P)) end,
        fun(P)->?_test(feed_error_pulls_owned_quotes(P)) end,
        fun(P)->?_test(submission_cap_survives_restart(P)) end,
        fun(P)->?_test(corrupt_journal_never_resets(P)) end
    ]}.
setup()->
    {ok,_}=application:ensure_all_started(crypto),
    Path=filename:join("/tmp","damage-mm-"++integer_to_list(erlang:unique_integer([positive]))++".journal"),
    {ok,_}=damage_mm_fake_exchange:start_link(),Path.
cleanup(P)->damage_mm_fake_exchange:stop(),file:delete(P),ok.
run(P,C)->damage_mm_cycle:run(<<"DAMAGEUSDT">>,C,damage_mm_fake_exchange,P,fun()->ok end).
normal_cycle(P)->
    {ok,#{active_orders:=N}}=run(P,config()),?assert(N>0),
    Before=posts(),{ok,_}=run(P,config()),?assertEqual(Before,posts()).
cancel_ack_is_not_confirmation(P)->
    {ok,_}=run(P,config()),N=posts(),
    ok=damage_mm_fake_exchange:set(cancel_mode,ack_only),
    New=(config())#{reference_price=><<"0.04">>},
    ?assertMatch({error,_},run(P,New)),?assertEqual(N,posts()),
    ?assertMatch({error,_},run(P,New)),?assertEqual(N,posts()).
invisible_submission_blocks_replacement(P)->
    ok=damage_mm_fake_exchange:set(mode,invisible_timeout),
    ?assertMatch({error,_},run(P,config())),?assertEqual(1,posts()),
    %% Fresh call simulates process restart: all execution state is read from disk.
    ?assertMatch({error,_},run(P,config())),?assertEqual(1,posts()).
accepted_timeout_recovers_without_duplicate(P)->
    ok=damage_mm_fake_exchange:set(mode,accept_timeout),
    ok=damage_mm_fake_exchange:set(cancel_mode,ack_only),
    ?assertMatch({error,_},run(P,config())),?assertEqual(1,posts()),
    ok=damage_mm_fake_exchange:set(mode,normal),
    ok=damage_mm_fake_exchange:set(cancel_mode,normal),
    ?assertMatch({ok,_},run(P,config())),
    Events=damage_mm_fake_exchange:events(),
    Ids=[Id||{place,Id}<-Events],?assertEqual(length(Ids),length(lists:usort(Ids))).
manual_order_is_untouched(P)->
    O=order(<<"BUY">>,<<"0.00001">>,<<"100">>,<<"manual-untouched">>),
    ok=damage_mm_fake_exchange:inject(O),
    {ok,_}=run(P,config()),{ok,_}=run(P,(config())#{enabled=>false}),
    ?assertNot(lists:member({cancel,<<"manual-untouched">>},damage_mm_fake_exchange:events())).
pause_cancels_and_persists(P)->
    {ok,_}=run(P,config()),N=posts(),Paused=(config())#{enabled=>false},
    ?assertMatch({ok,#{state:=paused}},run(P,Paused)),
    ?assertMatch({ok,#{state:=paused}},run(P,Paused)),?assertEqual(N,posts()),
    ?assertEqual(0,map_size(maps:get(orders,damage_mm_cycle:journal(P,Paused)))).
account_switch_blocks_all_writes(P)->
    {ok,_}=run(P,config()),E=damage_mm_fake_exchange:events(),
    ok=damage_mm_fake_exchange:set(uid,<<"999">>),
    ?assertMatch({error,#{reason:=exchange_account_identity_changed}},run(P,config())),
    ?assertEqual(E,damage_mm_fake_exchange:events()).
rejection_not_reported_as_placed(P)->
    ok=damage_mm_fake_exchange:set(mode,reject),
    ?assertMatch({error,#{reason:=order_rejected}},run(P,config())),
    ?assertEqual(0,map_size(maps:get(orders,damage_mm_cycle:journal(P,config())))).
feed_error_pulls_owned_quotes(P)->
    {ok,_}=run(P,config()),N=posts(),
    ok=damage_mm_fake_exchange:set(market,(damage_mm_fake_exchange:fixture_market())#{age=>60001}),
    ?assertMatch({error,#{reason:=stale_market,cleanup:=confirmed}},run(P,config())),
    ?assertEqual(N,posts()).
submission_cap_survives_restart(P)->
    C=(config())#{max_daily_submitted_usdt=><<"10">>},
    ?assertMatch({error,#{reason:=daily_submission_limit}},run(P,C)),?assertEqual(1,posts()),
    ?assertMatch({error,_},run(P,C)),?assertEqual(1,posts()).
corrupt_journal_never_resets(P)->
    ok=file:write_file(P,<<"not a journal">>),
    ?assertMatch({error,#{reason:=corrupt_market_maker_state}},run(P,config())),
    ?assertEqual(0,posts()).
posts()->length([ok||{place,_}<-damage_mm_fake_exchange:events()]).
market()->(damage_mm_fake_exchange:fixture_market())#{fetched_mono=>erlang:monotonic_time(millisecond)}.
snapshot()->#{uid=><<"42">>,balances=>#{<<"DAMAGE">>=>#{available=>dec(10000),frozen=>0},
                                     <<"USDT">>=>#{available=>dec(100),frozen=>0}}}.
config()->(damage_mm_config:defaults())#{enabled=>true,expected_uid=><<"42">>,max_spread_bps=>20000}.
order(Side,P,Q,Id)->#{client_id=>Id,order_id=>Id,symbol=><<"DAMAGEUSDT">>,side=>Side,
                     price=>dec(P),quantity=>dec(Q),remaining=>dec(Q),filled=>0,status=><<"SUBMITTED">>}.


supervisor_boot_integration_test()->
    Keep=#{id=>unrelated,start=>{unrelated,start_link,[]}},
    Old={damage_mm,{damage_mm,start,[]},permanent,5000,worker,[damage_mm]},
    Flags={one_for_one,8,20},
    {ok,{Flags,Children}}=damage_mm_sup:with_child({ok,{Flags,[Keep,Old]}}),
    ?assertEqual([Keep,damage_mm_sup:child_spec()],Children),
    ?assertEqual({ok,{Flags,Children}},damage_mm_sup:with_child({ok,{Flags,Children}})).

worker_lifecycle_test_()->
    {timeout,20,fun()->
        Path=setup(), Root=Path++"-root", OldEnv=application:get_env(damage,mm_state_dir),
        application:set_env(damage,mm_state_dir,Root),
        Sym = <<"DAMAGEUSDT">>, C=(config())#{refresh_ms=>2000},
        ok=damage_mm_config:save(Sym,C),
        M=damage_mm_fake_exchange:fixture_market(),
        ok=damage_mm_fake_exchange:set(market,M#{delay=>100}),
        %% Start the same callback module without a registry dependency.
        {ok,P}=gen_server:start_link(damage_mm,{Sym,[{config,C},{adapter,damage_mm_fake_exchange}]},[]),
        try
            ok=wait(fun()->maps:get(busy,gen_server:call(P,status)) end,100),
            Start=erlang:monotonic_time(millisecond),
            _=gen_server:call(P,status,500),
            ?assert(erlang:monotonic_time(millisecond)-Start<500),
            [gen_server:cast(P,rebalance)||_<-lists:seq(1,100)],
            ok=wait(fun()->not maps:get(busy,gen_server:call(P,status)) end,300),
            N=posts(),?assert(N>0),timer:sleep(100),?assertEqual(N,posts()),
            Paused=C#{enabled=>false},ok=damage_mm_config:save(Sym,Paused),
            ok=damage_mm:set_config(P,Paused),
            ok=wait(fun()->maps:get(state,gen_server:call(P,status))=:=paused end,300),
            ?assertEqual(N,posts()),
            ok=gen_server:stop(P),
            {ok,P2}=gen_server:start_link(damage_mm,{Sym,[{adapter,damage_mm_fake_exchange}]},[]),
            try
                ok=wait(fun()->maps:get(state,gen_server:call(P2,status))=:=paused end,100),
                ?assertEqual(N,posts())
            after gen_server:stop(P2) end
        after
            catch gen_server:stop(P),cleanup(Path),file:del_dir_r(Root),
            case OldEnv of {ok,V}->application:set_env(damage,mm_state_dir,V);
                           undefined->application:unset_env(damage,mm_state_dir) end
        end
    end}.
wait(_,0)->error(wait_timeout);
wait(F,N)->case F() of true->ok; false->timer:sleep(20),wait(F,N-1) end.

query_signature_test()->
    Expected = <<"a8520df0d928eda51af16170a9f07cf8a8ca2c3bc7e522e83544e1ee0bd6face">>,
    Actual=damage_mm_coinstore:sign(<<"test-only-secret">>,1700000000000,<<"symbol=DAMAGEUSDT">>),
    ?assertEqual(Expected,Actual),
    ?assertNotEqual(Actual,damage_mm_coinstore:sign(<<"test-only-secret">>,1700000000000,<<>>)).


funding_grid_test()->
    C=config(),
    lists:foreach(fun({U,D,Fee})->
        M0=market(),R=maps:get(rules,M0),M=M0#{rules=>R#{fee=>dec(Fee)}},
        Snap=#{uid=><<"42">>,balances=>#{
            <<"DAMAGE">>=>#{available=>dec(D),frozen=>0},
            <<"USDT">>=>#{available=>dec(U),frozen=>0}}},
        P=damage_mm_plan:quotes(<<"DAMAGEUSDT">>,M,Snap,[],C),
        ActualFee=maps:get(fee,P),Qs=maps:get(quotes,P),
        BC=lists:sum([damage_mm_math:cost(maps:get(price,Q),maps:get(quantity,Q),ActualFee)
                      ||Q<-Qs,maps:get(side,Q)=:= <<"BUY">>]),
        SC=lists:sum([maps:get(quantity,Q)+damage_mm_math:mul(maps:get(quantity,Q),ActualFee)
                      ||Q<-Qs,maps:get(side,Q)=:= <<"SELL">>]),
        ?assert(BC=<max(0,dec(U)-dec(maps:get(reserve_usdt,C)))),
        ?assert(SC=<max(0,dec(D)-dec(maps:get(reserve_base,C))))
    end,[{U,D,F}||U<-[0,1,5,25,100],D<-[0,1,100,10000],F<-[<<"0">>,<<"0.001">>,<<"0.02">>]]).
