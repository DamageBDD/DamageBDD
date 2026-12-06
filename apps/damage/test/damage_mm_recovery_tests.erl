-module(damage_mm_recovery_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-define(SYM, <<"BTCUSDT">>).
-define(ID, <<"dmm2-19aa16-e2ec980774f34a2e9941">>).

recovery_test_() ->
    {foreach,fun setup/0,fun cleanup/1,[
      fun(F)->?_test(review_is_read_only(F)) end,
      fun(F)->?_test(commit_keeps_history_caps_and_pause(F)) end,
      fun(F)->?_test(changed_policy_rejected(F)) end,
      fun(F)->?_test(changed_journal_rejected(F)) end,
      fun(F)->?_test(known_order_id_rejected(F)) end,
      fun(F)->?_test(recorded_receipt_rejected(F)) end,
      fun(F)->?_test(recorded_fill_rejected(F)) end,
      fun(F)->?_test(new_intent_rejected(F)) end,
      fun(F)->?_test(account_change_rejected(F)) end,
      fun(F)->?_test(active_economic_candidate_rejected(F)) end,
      fun(F)->?_test(unrelated_manual_order_preserved(F)) end,
      fun(F)->?_test(missing_acknowledgement_rejected(F)) end,
      fun(F)->?_test(review_expiry_rejected(F)) end,
      fun(F)->?_test(edited_hold_rejected(F)) end,
      fun(F)->?_test(changed_counters_rejected(F)) end,
      fun(F)->?_test(volatile_lookup_time_is_not_identity(F)) end,
      fun(F)->?_test(hold_is_enforced_in_funding(F)) end,
      fun(F)->?_test(reappearance_blocks_without_cancellation(F)) end,
      fun(F)->?_test(quarantine_replay_is_idempotent(F)) end,
      fun(F)->?_test(paused_cycle_retains_unknown_warning(F)) end,
      fun(F)->?_test(enabled_cycle_above_target_places_nothing(F)) end,
      fun(F)->?_test(worker_serializes_recovery(F)) end
    ]}.

setup() ->
    {ok,_}=application:ensure_all_started(crypto),
    OldEnv=application:get_env(damage,mm_state_dir),
    Dir=filename:join("/tmp","mm-recovery-"++os:getpid()++"-"++
          integer_to_list(erlang:unique_integer([positive,monotonic]))),
    application:set_env(damage,mm_state_dir,Dir),
    {ok,_}=damage_mm_fake_exchange:start_link(),
    ok=damage_mm_fake_exchange:set(base_currency,<<"BTC">>),
    ok=damage_mm_fake_exchange:set(base,dec(<<"0.01">>)),
    ok=damage_mm_fake_exchange:set(quote,dec(<<"9.75">>)),
    ok=damage_mm_fake_exchange:set(market,market()),
    T=#{low_usdt=><<"3">>,target_usdt=><<"5">>,chunk_usdt=><<"1">>,
        reserve_btc=><<"0.0001">>,daily_btc_cap=><<"0.0001">>,lifetime_btc_cap=><<"0.001">>,
        max_daily_usdt=><<"10">>,cooldown_ms=>300000,refresh_ms=>30000,
        quote_lifetime_ms=>300000,max_spread_bps=>100,fee_buffer_bps=>20},
    C=(damage_mm_config:defaults())#{enabled=>false,expected_uid=><<"42">>,
        strategy=>replenish_usdt,treasury=>T,levels=>1,buy_budget_usdt=><<"0">>,
        sell_budget_base=><<"0.001">>,reserve_base=><<"0.0001">>,
        max_order_usdt=><<"1">>,max_daily_submitted_usdt=><<"10">>,
        refresh_ms=>30000,quote_lifetime_ms=>300000,max_spread_bps=>100},
    ok=damage_mm_config:save(?SYM,C), Path=damage_mm_disk:path(?SYM,journal),
    Now=erlang:system_time(millisecond),
    O=#{symbol=>?SYM,client_id=>?ID,side=><<"SELL">>,price=>dec(<<"64576.55">>),
        quantity=>dec(<<"0.000015">>),filled=>0,status=>unknown,phase=>cancel_pending,
        created_ms=>Now-7200000,last_lookup_ms=>Now,lookup_state=>not_found},
    J0=damage_mm_cycle:journal(Path,C),
    Ts=#{day=>maps:get(day,J0),refilling=>false,lifetime_btc=>dec(<<"0.00001506">>),
        daily_btc=>dec(<<"0.00001506">>),last_submit_ms=>Now-7200000},
    J=J0#{orders=>#{?ID=>O},submitted=>dec(<<"0.96864825">>),treasury_state=>Ts},
    ok=damage_mm_disk:write(Path,J),
    #{path=>Path,c=>C,j=>J,o=>O,now=>Now,old_env=>OldEnv,dir=>Dir}.
cleanup(F) ->
    catch damage_mm_fake_exchange:stop(),
    file:del_dir_r(maps:get(dir,F)),
    case maps:get(old_env,F) of
        undefined->application:unset_env(damage,mm_state_dir);
        {ok,V}->application:set_env(damage,mm_state_dir,V)
    end.
market() ->
    #{symbol=>?SYM,bid=>dec(<<"64575">>),ask=>dec(<<"64576.55">>),
      bids=>[{dec(<<"64575">>),dec(1)}],asks=>[{dec(<<"64576.55">>),dec(1)}],
      fetched_mono=>erlang:monotonic_time(millisecond),
      rules=>#{base=><<"BTC">>,quote=><<"USDT">>,fee=>dec(<<"0.002">>),
        tick=>dec(<<"0.01">>),lot=>dec(<<"0.000001">>),min_qty=>dec(<<"0.000001">>),
        min_price=>dec(<<"0.01">>),min_notional=>0}}.
req(F)->#{client_id=>?ID,hold=>dec(<<"0.00002">>),reviewed_ms=>maps:get(now,F)}.
prep(Action,F,R)->damage_mm_recovery:prepare(Action,maps:get(c,F),
    damage_mm_fake_exchange,maps:get(path,F),R,erlang:system_time(millisecond)).
review(F)->{ok,R}=prep(review,F,req(F)),R.
approved(F)->R=review(F),(req(F))#{review_hash=>maps:get(review_hash,R),
    note=><<"Operator reviewed missing legacy submission; risk accepted.">>,
    accept_unknown_outcome=>true}.
plan(F)->{ok,P}=prep(quarantine,F,approved(F)),P.
commit(F,P)->damage_mm_recovery:commit(?SYM,maps:get(c,F),maps:get(path,F),P).
read(F)->damage_mm_cycle:journal(maps:get(path,F),maps:get(c,F)).
update_order(F,Patch)->
    O=maps:merge(maps:get(o,F),Patch),J=(maps:get(j,F))#{orders=>#{?ID=>O}},
    ok=damage_mm_disk:write(maps:get(path,F),J).

review_is_read_only(F)->
    Before=read(F), R=review(F), After=read(F),
    ?assertEqual(Before,After),?assertEqual([],damage_mm_fake_exchange:events()),
    ?assertEqual(true,maps:get(original_order_may_execute,R)),
    ?assertEqual(false,maps:get(new_trading_enabled,R)).
commit_keeps_history_caps_and_pause(F)->
    P=plan(F),{ok,Info}=commit(F,P),J=read(F),Old=maps:get(j,F),
    ?assertEqual(2,maps:get(version,J)),?assertEqual(#{},maps:get(orders,J)),
    ?assertEqual(maps:get(submitted,Old),maps:get(submitted,J)),
    ?assertEqual(maps:get(treasury_state,Old),maps:get(treasury_state,J)),
    [E]=maps:values(maps:get(operator_quarantines,J)),
    ?assertEqual(maps:get(o,F),maps:get(original_intent,E)),
    ?assertEqual(unknown,maps:get(outcome,E)),
    ?assertEqual(false,maps:get(enabled,damage_mm_config:load(?SYM))),
    ?assertEqual(Old,damage_mm_disk:read(maps:get(backup_path,Info),#{})),
    ?assertEqual([],damage_mm_fake_exchange:events()).
changed_policy_rejected(F)->
    P=plan(F),C=(maps:get(c,F))#{enabled=>true},ok=damage_mm_config:save(?SYM,C),
    Result=commit(F,P),?assertEqual({error,recovery_policy_changed},Result).
changed_journal_rejected(F)->
    P=plan(F),update_order(F,#{last_lookup_ms=>maps:get(now,F)+1}),
    Result=commit(F,P),?assertEqual({error,recovery_journal_changed},Result).
known_order_id_rejected(F)->
    update_order(F,#{order_id=><<"123456">>}),
    R=prep(review,F,req(F)),?assertEqual({error,recovery_known_order_id},R).
recorded_receipt_rejected(F)->
    update_order(F,#{submission=>#{outcome=>unknown,reason=>timeout}}),
    R=prep(review,F,req(F)),?assertEqual({error,recovery_has_submission_receipt},R).
recorded_fill_rejected(F)->
    update_order(F,#{filled=>dec(<<"0.000001">>)}),
    R=prep(review,F,req(F)),?assertEqual({error,recovery_has_recorded_fills},R).
new_intent_rejected(F)->
    update_order(F,#{created_ms=>maps:get(now,F)-1000}),
    R=prep(review,F,req(F)),?assertEqual({error,recovery_intent_too_recent},R).
account_change_rejected(F)->
    ok=damage_mm_fake_exchange:set(uid,<<"999">>),
    R=prep(review,F,req(F)),?assertEqual({error,exchange_account_identity_changed},R).
active_economic_candidate_rejected(F)->
    O=(maps:get(o,F))#{client_id=><<"0">>,order_id=><<"123">>,status=><<"SUBMITTED">>,
                     remaining=>dec(<<"0.000015">>)},
    ok=damage_mm_fake_exchange:inject(O),
    R=prep(review,F,req(F)),?assertEqual({error,recovery_exchange_candidate_exists},R).
unrelated_manual_order_preserved(F)->
    O=(maps:get(o,F))#{client_id=><<"manual">>,order_id=><<"555">>,status=><<"SUBMITTED">>,
        price=>dec(75000),quantity=>dec(<<"0.00325">>),remaining=>dec(<<"0.00325">>)},
    ok=damage_mm_fake_exchange:inject(O),P=plan(F),{ok,_}=commit(F,P),
    Result=damage_mm_fake_exchange:order(fixture_credentials,<<"manual">>),
    ?assertEqual(O,Result),?assertEqual([],damage_mm_fake_exchange:events()).
missing_acknowledgement_rejected(F)->
    Rq=maps:remove(accept_unknown_outcome,approved(F)),
    R=prep(quarantine,F,Rq),?assertEqual({error,explicit_unknown_outcome_acceptance_required},R).
review_expiry_rejected(F)->
    R=prep(review,F,(req(F))#{reviewed_ms=>maps:get(now,F)-600001}),
    ?assertEqual({error,recovery_review_expired},R).
edited_hold_rejected(F)->
    Rq=(approved(F))#{hold=>dec(<<"0.00003">>)},
    R=prep(quarantine,F,Rq),?assertEqual({error,recovery_review_changed},R).
changed_counters_rejected(F)->
    Rq=approved(F),J=(maps:get(j,F))#{submitted=>dec(2)},
    ok=damage_mm_disk:write(maps:get(path,F),J),
    R=prep(quarantine,F,Rq),?assertEqual({error,recovery_review_changed},R).
volatile_lookup_time_is_not_identity(F)->
    Rq=approved(F),update_order(F,#{last_lookup_ms=>maps:get(now,F)+1}),
    Result=prep(quarantine,F,Rq),?assertMatch({ok,#{kind:=commit}},Result).
hold_is_enforced_in_funding(F)->
    {ok,_}=commit(F,plan(F)),J=read(F),Snap=damage_mm_fake_exchange:snapshot(fixture_credentials),
    Held=damage_mm_funding:context(maps:get(c,F),Snap,J),
    BB=maps:get(<<"BTC">>,maps:get(balances,Held)),
    ?assertEqual(dec(<<"0.00998">>),maps:get(available,BB)),
    Tiny=Snap#{balances=>#{<<"BTC">>=>#{available=>dec(<<"0.00001">>),frozen=>0}}},
    Empty=damage_mm_recovery:reserve(Tiny,J),
    ?assertEqual(0,maps:get(available,maps:get(<<"BTC">>,maps:get(balances,Empty)))).
reappearance_blocks_without_cancellation(F)->
    {ok,_}=commit(F,plan(F)),J=read(F),
    O=(maps:get(o,F))#{status=><<"FILLED">>,filled=>dec(<<"0.000015">>),remaining=>0},
    ok=damage_mm_fake_exchange:inject(O),
    ?assertError(recovery_order_reappeared,
        damage_mm_recovery:guard(damage_mm_fake_exchange,fixture_credentials,J,[])),
    ?assertEqual([],damage_mm_fake_exchange:events()).
quarantine_replay_is_idempotent(F)->
    Rq=approved(F),{ok,P}=prep(quarantine,F,Rq),{ok,_}=commit(F,P),Before=read(F),
    {ok,Again}=prep(quarantine,F,Rq),{ok,_}=commit(F,Again),
    ?assertEqual(Before,read(F)).
paused_cycle_retains_unknown_warning(F)->
    {ok,_}=commit(F,plan(F)),
    Result=damage_mm_cycle:run(?SYM,maps:get(c,F),damage_mm_fake_exchange,
                             maps:get(path,F),fun()->error(no_placement) end),
    ?assertMatch({ok,#{state:=paused,quarantined_order_count:=1}},Result).
enabled_cycle_above_target_places_nothing(F)->
    {ok,_}=commit(F,plan(F)),C=(maps:get(c,F))#{enabled=>true},
    Result=damage_mm_cycle:run(?SYM,C,damage_mm_fake_exchange,maps:get(path,F),fun()->ok end),
    ?assertMatch({ok,#{state:=treasury_ready,active_orders:=0,quarantined_order_count:=1}},Result),
    ?assertEqual([],damage_mm_fake_exchange:events()).
worker_serializes_recovery(F)->
    {ok,P}=gen_server:start_link(damage_mm,{?SYM,[{config,maps:get(c,F)},
                      {adapter,damage_mm_fake_exchange}]},[]),
    try
        wait_idle(P,100),
        {ok,R}=gen_server:call(P,{operator_recovery,review,req(F)},5000),
        Rq=(req(F))#{review_hash=>maps:get(review_hash,R),accept_unknown_outcome=>true,
                    note=><<"Offline operator test accepts the unknown outcome.">>},
        {ok,_}=gen_server:call(P,{operator_recovery,quarantine,Rq},5000),
        Status=gen_server:call(P,status),
        ?assertMatch(#{state:=paused,enabled:=false,busy:=false,quarantined_order_count:=1},Status),
        ?assertEqual(2,maps:get(version,read(F)))
    after gen_server:stop(P) end.
wait_idle(_,0)->error(test_worker_did_not_become_idle);
wait_idle(P,N)->
    case gen_server:call(P,status) of
        #{busy:=false,state:=blocked}->ok;
        _->timer:sleep(10),wait_idle(P,N-1)
    end.
