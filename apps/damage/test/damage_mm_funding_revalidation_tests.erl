%% Offline: no secrets, network, wallet operations or production journals.
-module(damage_mm_funding_revalidation_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,mul/2,scale/0]).
%% The test module wraps the existing fake and changes one read at preflight.
-export([credentials/0,snapshot/1,market/2,active/2,order/2,place/2,cancel/2]).
-define(S, <<"BTCUSDT">>).

policy() -> #{low_usdt=><<"3">>,target_usdt=><<"5">>,chunk_usdt=><<"1">>,
    reserve_btc=><<"0.0001">>,daily_btc_cap=><<"0.0001">>,lifetime_btc_cap=><<"0.001">>,
    max_daily_usdt=><<"10">>,cooldown_ms=>300000,refresh_ms=>30000,
    quote_lifetime_ms=>300000,max_spread_bps=>100,fee_buffer_bps=>20}.
config() -> (damage_mm_config:defaults())#{enabled=>true,expected_uid=><<"42">>,
    strategy=>replenish_usdt,treasury=>policy(),levels=>1,buy_budget_usdt=><<"0">>,
    sell_budget_base=><<"0.001">>,reserve_base=><<"0.0001">>,max_order_usdt=><<"1">>,
    max_daily_submitted_usdt=><<"10">>,refresh_ms=>30000,quote_lifetime_ms=>300000,
    max_spread_bps=>100}.
book(Bid,Ask) -> #{symbol=>?S,bid=>dec(Bid),ask=>dec(Ask),
    bids=>[{dec(Bid),dec(2)}],asks=>[{dec(Ask),dec(2)}],
    fetched_mono=>erlang:monotonic_time(millisecond),
    rules=>#{base=><<"BTC">>,quote=><<"USDT">>,fee=>dec(<<"0.002">>),
      tick=>dec(<<"0.01">>),lot=>dec(<<"0.000001">>),min_qty=>dec(<<"0.000001">>),
      min_price=>dec(<<"0.01">>),min_notional=>0}}.
book() -> book(99999,100000).
snap(U,B) -> #{uid=><<"42">>,balances=>#{
    <<"USDT">>=>#{available=>dec(U),frozen=>0},
    <<"BTC">>=>#{available=>dec(B),frozen=>0}}}.
snap() -> snap(<<"2.55">>,<<"0.01">>).
journal() -> #{orders=>#{}}.
quote(M) ->
    [Q]=maps:get(quotes,damage_mm_funding:quotes(?S,M,
        damage_mm_funding:context(config(),snap(),journal()),[],config())), Q.
select(Q,M) -> damage_mm_funding:revalidate_submission(Q,config(),journal(),snap(),M,[]).

%% This strict guard is intentionally retained. Feeding it the old quote
%% reproduces the original failure; the production caller must refresh first.
legacy_exact_price_race_reproduced_test() ->
    Q=quote(book()), M=book(99999,<<"100000.01">>),
    ?assertError(treasury_plan_changed,
        damage_mm_funding:before_submit(Q,config(),journal(),snap(),M)).
final_snapshot_quote_passes_strict_guard_test() ->
    Old=quote(book()), M=book(99999,<<"100000.01">>),
    {submit,Q,Plan}=select(Old,M),
    ?assertEqual(dec(<<"100000.01">>),maps:get(price,Q)),
    ?assert(maps:get(quantity,Q)<maps:get(quantity,Old)),
    ?assertEqual([Q],maps:get(quotes,Plan)),
    ?assertEqual(ok,damage_mm_funding:before_submit(Q,config(),journal(),snap(),M)),
    ?assertEqual(ok,damage_mm_plan:affordable(Q,M,snap(),{[],config()})).
price_drop_never_increases_selected_btc_test() ->
    Old=quote(book(99999,<<"100000.01">>)),
    {submit,Q,_}=select(Old,book()),
    ?assertEqual(maps:get(quantity,Old),maps:get(quantity,Q)).
wrong_side_rejected_test() ->
    Q=(quote(book()))#{side=><<"BUY">>},
    ?assertError(invalid_treasury_quote,select(Q,book())).
wrong_symbol_rejected_test() ->
    Q=(quote(book()))#{symbol=><<"DAMAGEUSDT">>},
    ?assertError(invalid_treasury_quote,select(Q,book())).
price_drift_limit_preserved_test() ->
    Q=quote(book()),
    ?assertError(treasury_price_drift_limit,select(Q,book(100999,101000))).
stale_book_rejected_test() ->
    M=(book())#{fetched_mono=>erlang:monotonic_time(millisecond)-70000},
    ?assertError(stale_market,select(quote(book()),M)).
existing_intent_rejected_test() ->
    Q=quote(book()), J=#{orders=>#{<<"pending">>=>Q}},
    ?assertError(treasury_order_already_pending,
        damage_mm_funding:revalidate_submission(Q,config(),J,snap(),book(),[])).
reached_target_is_no_submit_test() ->
    {defer,P}=damage_mm_funding:revalidate_submission(quote(book()),config(),
        journal(),snap(5,<<"0.01">>),book(),[]),
    ?assertEqual([],maps:get(quotes,P)),
    ?assertEqual(treasury_ready,damage_mm_funding:result_state(config(),P,0)).
frozen_usdt_counts_toward_target_test() ->
    S=snap(1,<<"0.01">>), B=maps:get(balances,S),
    S1=S#{balances=>B#{<<"USDT">>=>#{available=>dec(1),frozen=>dec(4)}}},
    {defer,P}=damage_mm_funding:revalidate_submission(quote(book()),config(),journal(),S1,book(),[]),
    ?assertEqual(treasury_ready,damage_mm_funding:result_state(config(),P,0)).
reserve_exhausted_is_waiting_test() ->
    {defer,P}=damage_mm_funding:revalidate_submission(quote(book()),config(),
        journal(),snap(0,<<"0.0001">>),book(),[]),
    ?assertEqual(refill_waiting,damage_mm_funding:result_state(config(),P,0)),
    ?assertEqual(exchange_btc_reserve_reached,maps:get(reason,maps:get(funding,P))).
quarantine_hold_not_released_test() ->
    J=#{orders=>#{},operator_quarantines=>#{<<"old">>=>#{hold=>dec(<<"0.00002">>)}}},
    {submit,Q,P}=damage_mm_funding:revalidate_submission(quote(book()),config(),
        J,snap(0,<<"0.0001232">>),book(),[]),
    Fee=maps:get(fee,P),Qty=maps:get(quantity,Q),
    ?assert(Qty+mul(Qty,Fee)=<dec(<<"0.0000032">>)),
    ?assertEqual(<<"0.00002">>,maps:get(operator_quarantine_hold_btc,maps:get(funding,P))).
min_notional_still_enforced_test() ->
    C=(config())#{min_notional_usdt=><<"1">>}, Q=quote(book()),
    M=book(99999,<<"100000.01">>),
    {defer,P}=damage_mm_funding:revalidate_submission(Q,C,journal(),snap(),M,[]),
    ?assertEqual([],maps:get(quotes,P)),
    ?assertEqual(below_minimum_notional,maps:get(reason,maps:get(funding,P))).
new_lot_size_is_respected_test() ->
    Q=quote(book()), M=book(),R=maps:get(rules,M),
    M1=M#{rules=>R#{lot=>dec(<<"0.000003">>)}},
    {submit,Final,_}=select(Q,M1),
    ?assertEqual(0,maps:get(quantity,Final) rem dec(<<"0.000003">>)).
non_treasury_unchanged_test() ->
    Q=#{side=><<"BUY">>,price=>123,quantity=>456},
    ?assertEqual({submit,Q,unchanged},damage_mm_funding:revalidate_submission(
        Q,damage_mm_config:defaults(),#{},#{},#{},[])).

limits_not_refunded_test_() ->
    [?_test(begin
        Q=quote(book()), C=config(), J0=damage_mm_funding:observe(C,snap(),journal()),
        T=maps:get(treasury_state,J0),
        J=case K of
            quote -> J0#{submitted=>dec(10)};
            daily -> J0#{treasury_state=>T#{daily_btc=>dec(<<"0.0001">>)}};
            lifetime -> J0#{treasury_state=>T#{lifetime_btc=>dec(<<"0.001">>)}};
            cooldown -> J0#{treasury_state=>T#{last_submit_ms=>erlang:system_time(millisecond)}}
        end,
        {defer,P}=damage_mm_funding:revalidate_submission(Q,C,J,snap(),book(),[]),
        ?assertEqual(Reason,maps:get(reason,maps:get(funding,P)))
    end) || {K,Reason}<-[{quote,daily_usdt_cap},{daily,daily_btc_cap},
                         {lifetime,lifetime_btc_cap},{cooldown,refill_cooldown}]].

cycle_test_() -> {foreach,fun setup/0,fun cleanup/1,[
    fun(F)->?_test(moving_book_posts_once(F)) end,
    fun(F)->?_test(old_crossing_quote_is_rebuilt(F)) end,
    fun(F)->?_test(target_met_during_reads_skips_post(F)) end,
    fun(F)->?_test(balance_reduction_resizes(F)) end,
    fun(F)->?_test(exhausted_balance_skips_post(F)) end,
    fun(F)->?_test(account_change_blocks(F)) end,
    fun(F)->?_test(large_market_move_blocks(F)) end,
    fun(F)->?_test(pause_during_final_reads_blocks(F)) end,
    fun(F)->?_test(unknown_post_not_retried(F)) end,
    fun(F)->?_test(manual_bid_still_blocks(F)) end,
    fun(F)->?_test(quarantined_journal_survives_requote(F)) end
]}.
setup() ->
    {ok,_}=application:ensure_all_started(crypto),
    {ok,_}=damage_mm_fake_exchange:start_link(),
    ok=damage_mm_fake_exchange:set(base_currency,<<"BTC">>),
    ok=damage_mm_fake_exchange:set(base,dec(<<"0.01">>)),
    ok=damage_mm_fake_exchange:set(quote,dec(<<"2.55">>)),
    ok=damage_mm_fake_exchange:set(market,book()),
    Dir=filename:join("/tmp","dmm-revalidation-"++os:getpid()++"-"++
                     integer_to_list(erlang:unique_integer([positive,monotonic]))),
    #{path=>filename:join(Dir,"BTCUSDT.journal"),dir=>Dir,c=>config()}.
cleanup(F) -> damage_mm_fake_exchange:stop(),file:del_dir_r(maps:get(dir,F)).
scenario(F,Mode) ->
    put({?MODULE,path},maps:get(path,F)),put({?MODULE,mode},Mode),
    put({?MODULE,market_count},0),put({?MODULE,snapshot_count},0),
    erase({?MODULE,at_post}),erase({?MODULE,deny}),ok.
run(F) -> damage_mm_cycle:run(?S,maps:get(c,F),?MODULE,maps:get(path,F),
    fun()->case get({?MODULE,deny}) of true->error(execution_paused_or_config_changed);_->ok end end).
read(F) -> damage_mm_cycle:journal(maps:get(path,F),maps:get(c,F)).
posts() -> [Id||{place,Id}<-damage_mm_fake_exchange:events()].
assert_not_sent(F) ->
    ?assertEqual([],posts()),J=read(F),
    ?assertEqual(#{},maps:get(orders,J)),?assertEqual(0,maps:get(submitted,J)).
moving_book_posts_once(F) ->
    scenario(F,tick),Result=run(F),
    ?assertMatch({ok,#{state:=refilling,active_orders:=1}},Result),
    ?assertEqual(1,length(posts())),
    #{intent:=Q,journal:=BeforePost}=get({?MODULE,at_post}),
    Id=maps:get(client_id,Q),
    ?assertEqual(Q,maps:get(Id,maps:get(orders,BeforePost))),
    ?assertEqual(dec(<<"100000.01">>),maps:get(price,Q)),
    ?assertEqual(dec(<<"0.000009">>),maps:get(quantity,Q)),
    ?assertEqual(mul(maps:get(price,Q),maps:get(quantity,Q)),maps:get(submitted,BeforePost)),
    {ok,Info}=Result,Funding=maps:get(funding,Info),
    ?assertEqual(true,maps:get(pre_submit_revalidated,Funding)),
    ?assertEqual(<<"0.000009">>,maps:get(planned_btc,Funding)),
    ?assertEqual(maps:get(reference,Info),damage_mm_math:fmt(maps:get(last_reference,read(F)))),
    Again=run(F),?assertMatch({ok,#{state:=refilling}},Again),
    ?assertEqual(1,length(posts())).
old_crossing_quote_is_rebuilt(F) ->
    scenario(F,cross),Result=run(F),
    ?assertMatch({ok,#{state:=refilling}},Result),
    #{intent:=Q}=get({?MODULE,at_post}),
    ?assert(maps:get(price,Q)>dec(<<"100000.01">>)).
target_met_during_reads_skips_post(F) ->
    scenario(F,target),Result=run(F),
    ?assertMatch({ok,#{state:=treasury_ready,active_orders:=0}},Result),
    assert_not_sent(F),?assertEqual(false,maps:get(refilling,maps:get(treasury_state,read(F)))).
balance_reduction_resizes(F) ->
    scenario(F,less_btc),Result=run(F),
    ?assertMatch({ok,#{state:=refilling}},Result),
    #{intent:=Q}=get({?MODULE,at_post}),
    ?assertEqual(dec(<<"0.000003">>),maps:get(quantity,Q)).
exhausted_balance_skips_post(F) ->
    scenario(F,no_btc),Result=run(F),
    ?assertMatch({ok,#{state:=refill_waiting,active_orders:=0}},Result),
    assert_not_sent(F).
account_change_blocks(F) ->
    scenario(F,wrong_uid),Result=run(F),
    ?assertMatch({error,#{reason:=exchange_account_identity_changed}},Result),assert_not_sent(F).
large_market_move_blocks(F) ->
    scenario(F,jump),Result=run(F),
    ?assertMatch({error,#{reason:=market_changed_during_placement}},Result),assert_not_sent(F).
pause_during_final_reads_blocks(F) ->
    scenario(F,pause),Result=run(F),
    ?assertMatch({error,#{reason:=execution_paused_or_config_changed}},Result),assert_not_sent(F).
unknown_post_not_retried(F) ->
    scenario(F,tick),ok=damage_mm_fake_exchange:set(mode,invisible_timeout),
    First=run(F),?assertMatch({error,#{reason:=order_outcome_unknown}},First),
    Second=run(F),?assertMatch({error,#{reason:=awaiting_terminal_order_confirmation}},Second),
    ?assertEqual(1,length(posts())),?assertEqual(1,map_size(maps:get(orders,read(F)))).
manual_bid_still_blocks(F) ->
    scenario(F,tick),
    Manual=#{symbol=>?S,client_id=><<"manual">>,order_id=><<"999">>,side=><<"BUY">>,
      price=>dec(100001),quantity=>dec(<<"0.00001">>),remaining=>dec(<<"0.00001">>),
      filled=>0,status=><<"SUBMITTED">>},
    ok=damage_mm_fake_exchange:inject(Manual),
    Result=run(F),?assertMatch({error,_},Result),assert_not_sent(F),
    ?assertEqual(Manual,damage_mm_fake_exchange:order(fixture_credentials,<<"manual">>)).
quarantined_journal_survives_requote(F) ->
    scenario(F,tick),J0=read(F),Now=erlang:system_time(millisecond),
    Id= <<"dmm2-19aa16-e2ec980774f34a2e9941">>,
    Old=#{symbol=>?S,client_id=>Id,side=><<"SELL">>,price=>dec(<<"64576.55">>),
          quantity=>dec(<<"0.000015">>),filled=>0,status=>unknown,created_ms=>Now-7200000},
    Entry=#{original_intent=>Old,hold=>dec(<<"0.00002">>),exchange_uid=><<"42">>,
            decision=>operator_accepted_unknown_outcome,outcome=>unknown,decided_ms=>Now},
    Risk=#{Id=>Entry},
    T=#{day=>maps:get(day,J0),refilling=>true,daily_btc=>dec(<<"0.00001506">>),
        lifetime_btc=>dec(<<"0.00001506">>),last_submit_ms=>Now-7200000},
    J=J0#{version=>2,operator_quarantines=>Risk,treasury_state=>T,
          submitted=>dec(<<"0.96864825">>)},
    ok=damage_mm_disk:write(maps:get(path,F),J),
    Result=run(F),?assertMatch({ok,#{state:=refilling,quarantined_order_count:=1,
                                  quarantined_btc_hold:= <<"0.00002">>}},Result),
    After=read(F),
    ?assertEqual(Risk,maps:get(operator_quarantines,After)),
    ?assert(maps:get(submitted,After)>maps:get(submitted,J)),
    ?assert(maps:get(lifetime_btc,maps:get(treasury_state,After))>maps:get(lifetime_btc,T)),
    ?assertEqual(1,length(posts())).

%% Do not put EUnit assertion macros in adapter callbacks: place/2 exceptions
%% are deliberately captured by production code as unknown submission results.
credentials() -> fixture_credentials.
snapshot(C) ->
    N=bump(snapshot_count),
    case {N,get({?MODULE,mode})} of
        {3,target} -> damage_mm_fake_exchange:set(quote,dec(5));
        {3,less_btc} -> damage_mm_fake_exchange:set(base,dec(<<"0.0001032">>));
        {3,no_btc} -> damage_mm_fake_exchange:set(base,dec(<<"0.0001">>));
        {3,wrong_uid} -> damage_mm_fake_exchange:set(uid,<<"different-account">>);
        _ -> ok
    end,
    damage_mm_fake_exchange:snapshot(C).
market(C,S) ->
    N=bump(market_count),
    case {N,get({?MODULE,mode})} of
        {3,tick} -> damage_mm_fake_exchange:set(market,book(99999,<<"100000.01">>));
        {3,cross} -> damage_mm_fake_exchange:set(market,book(<<"100000.01">>,<<"100000.02">>));
        {3,jump} -> damage_mm_fake_exchange:set(market,book(100999,101000));
        {3,pause} -> put({?MODULE,deny},true);
        _ -> ok
    end,
    damage_mm_fake_exchange:market(C,S).
active(C,S) -> damage_mm_fake_exchange:active(C,S).
order(C,I) -> damage_mm_fake_exchange:order(C,I).
place(C,O) ->
    J=damage_mm_disk:read(get({?MODULE,path}),#{}),
    put({?MODULE,at_post},#{intent=>O,journal=>J}),
    damage_mm_fake_exchange:place(C,O).
cancel(C,O) -> damage_mm_fake_exchange:cancel(C,O).
bump(Key) -> K={?MODULE,Key},N=case get(K) of undefined->1;V->V+1 end,put(K,N),N.
