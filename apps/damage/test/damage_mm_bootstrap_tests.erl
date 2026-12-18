%% Two-sided bootstrap diagnostics on a fake exchange without write endpoints.
-module(damage_mm_bootstrap_tests).
-include_lib("eunit/include/eunit.hrl").
-export([credentials/0,market/2,active/2,snapshot/1,public_trades/1]).
-import(damage_mm_math,[dec/1]).
-define(S,<<"DAMAGEUSDT">>).
-define(A,damage_mm_fake_exchange).
credentials() -> fake.
market(fake,?S) -> ?A:market(fake,?S).
active(fake,?S) -> ?A:active(fake,?S).
snapshot(fake) -> ?A:snapshot(fake).
public_trades(?S) ->
    Now=erlang:system_time(millisecond)-828070289,
    [#{symbol=>?S,tradeId=>N,ts=>Now-N*1000,price=>P,volume=>Q}||
     {N,P,Q}<-[{1,<<"0.00428">>,<<"1">>},{2,<<"0.04577">>,<<"49.88">>},
               {3,<<"0.04333">>,<<"25.43">>},{4,<<"0.044">>,<<"100">>}]].

fixture(F) ->
    Dir=filename:join("/tmp","boot-mm-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Dir), Old=application:get_env(damage,mm_state_dir),
    {ok,_}=?A:start_link(),
    try
        ok=application:set_env(damage,mm_state_dir,Dir),
        B=dec("0.00428"),A=dec("0.046"),M=?A:fixture_market(),
        ?A:set(market,M#{bid=>B,ask=>A,bids=>[{B,dec("464.28")}],asks=>[{A,dec("4449.71")}],
                    rules=>(maps:get(rules,M))#{fee=>dec("0.002")}}),
        ?A:set(base,dec("773798.4")),?A:set(quote,dec("21.54102177240268")),
        ok=damage_mm_config:save(?S,#{levels=>2,buy_budget_usdt=>2,max_order_usdt=>1,
             sell_budget_base=>20,reserve_usdt=><<"0.25">>,fee_buffer_bps=>20,
             max_spread_bps=>20000,expected_uid=><<"42">>}),
        Before=file:read_file(damage_mm_disk:path(?S,config)),
        F(),
        ?assertEqual(Before,file:read_file(damage_mm_disk:path(?S,config))),
        ?assertNot(filelib:is_file(damage_mm_disk:path(?S,journal))),
        ?assertEqual([],?A:events())
    after
        ?A:stop(),file:del_dir_r(Dir),
        case Old of undefined->application:unset_env(damage,mm_state_dir);
                    {ok,V}->application:set_env(damage,mm_state_dir,V) end
    end.

run(Opts) -> damage_mm:bootstrap_with(Opts,?MODULE).
input() ->
    Now=erlang:system_time(millisecond),
    #{source=><<"offline_test">>,price=><<"0.01">>,observed_ms=>Now-1000,expires_at_ms=>Now+120000}.

with_usage(Usage,F) ->
    Path=damage_mm_disk:path(?S,journal),
    J=damage_mm_cycle:journal(Path,damage_mm_config:load(?S)),
    ok=damage_mm_disk:write(Path,maps:merge(J,Usage)),
    Before=file:read_file(Path),
    try
        F(),
        ?assertEqual(Before,file:read_file(Path))
    after ok=file:delete(Path) end.

clean_account_test() -> fixture(fun()->
    ?assertMatch({ok,#{capacity:=#{status:=requires_price_checks,blockers:=[]}}},
                 damage_mm:native_check_with(<<"1.95">>,?MODULE)),
    ?assertMatch({ok,#{mode:=simulation_only,enabled:=false,
         screen_blockers:=[public_spread_limit,independent_reference_required,depth_policy_off],
         public_mid_band:=#{spread_bps_ceiling:=16596},
         history:=#{returned:=4,qualifying:=3,subthreshold:=1,
                    last_trade:=#{notional_usdt:= <<"0.00428">>},
                    statistics:=#{median:= <<"0.044">>}},
         saved_limits:=#{necessary_condition_failures:=[sell_budget_base],
           highest_in_band_price:= <<"0.04692">>,sell_budget_upper_usdt:= <<"0.9384">>,
           minimum_sell_budget_damage:= <<"41.57">>,minimum_available_usdt:= <<"2.2078">>},
         starter_limits:=#{necessary_condition_failures:=[],minimum_available_usdt:= <<"21.4578">>},
         simulation:=#{blocked:=explicit_reference_required}}},run(#{})),
    ?assertMatch({ok,#{history:=#{stale:=4,qualifying:=0},
                       simulation:=#{blocked:=explicit_reference_required}}},
                 run(#{history_days=>1}))
end).

same_day_trials_and_rollover_test() -> fixture(fun()->
    Usage=#{submitted=>dec("3.8316186")},
    with_usage(Usage,fun()->
        {ok,#{saved_limits:=#{daily_remaining_usdt:= <<"996.1683814">>,
                             two_sided_upper_per_side_usdt:= <<"0.9384">>},
              starter_limits:=#{daily_submitted_usdt:= <<"3.8316186">>,
                  daily_remaining_usdt:= <<"0.1683814">>,two_sided_upper_per_side_usdt:= <<"0.0841907">>,
                  necessary_condition_failures:=[max_daily_submitted_usdt]},
              simulation:=#{starter:=#{model_blockers:=[daily_submission_limit]}}}}=
            run(#{reference=>input()})
    end),
    with_usage(Usage#{day=>0,native_buy_debit=>dec(2),native_sell_debit=>dec(500)},fun()->
        ?assertMatch({ok,#{starter_limits:=#{daily_remaining_usdt:= <<"4">>,
                       daily_submitted_usdt:= <<"0">>,necessary_condition_failures:=[],
                       native_limits:=#{buy_left_usdt:= <<"2">>,sell_left_base:= <<"500">>}}}},
                     run(#{}))
    end)
end).

sell_debit_fee_and_lot_test() -> fixture(fun()->
    %% 41.57 DAMAGE principal requires at least 41.73628 with the fee buffer.
    with_usage(#{native_sell_debit=>dec("458.26373")},fun()->
        ?assertMatch({ok,#{starter_limits:=#{native_limits:=#{sell_left_base:= <<"41.73627">>},
                       sell_principal_upper_damage:= <<"41.56">>,
                       ask_upper_usdt:= <<"1.9499952">>,
                       two_sided_upper_per_side_usdt:= <<"1.9499952">>,
                       necessary_condition_failures:=[daily_sell_base]}}},run(#{}))
    end),
    with_usage(#{native_sell_debit=>dec("458.26372")},fun()->
        ?assertMatch({ok,#{starter_limits:=#{sell_principal_upper_damage:= <<"41.57">>,
                                             necessary_condition_failures:=[]}}},run(#{}))
    end),
    ?A:set(base,dec("41.73627")),
    ?assertMatch({ok,#{starter_limits:=#{sell_principal_upper_damage:= <<"41.56">>,
                                        necessary_condition_failures:=[available_base]}}},run(#{}))
end).

compare_limits_test() -> fixture(fun()->
    {ok,#{simulation:=#{source_status:=operator_supplied_unverified,
                         saved:=Saved,starter:=Starter},screen_blockers:=Blocks}}=run(#{reference=>input()}),
    ?assert(lists:member(public_spread_limit,Blocks)),
    ?assertMatch(#{depth_check:=insufficient_ask_depth,
                    proposed_depth:=#{ask_usdt:= <<"0.201">>}},Saved),
    ?assertMatch(#{depth_check:=ok,model_blockers:=[],levels:=[_,_,_,_],
                   inventory_sizing:=#{buy_cut_bps:=_},
                   stress:=#{shock_bps:=2000,all_buys:=#{vs_hold_usdt:= <<"-",_/binary>>},
                              all_sells:=#{vs_hold_usdt:= <<"-",_/binary>>}}},Starter),
    ?assertMatch({error,invalid_market_maker_config},damage_mm_config:validate(Starter)),
    ?assertMatch({error,invalid_market_maker_config},
                 damage_mm_config:validate(damage_mm_risk:starter_limits())),
    {ok,#{simulation:=#{starter:=#{model_blockers:=More}}}}=run(#{target_usdt=>201,reference=>input()}),
    ?assert(lists:member(insufficient_both_sides,More))
end).

time_and_range_test() -> fixture(fun()->
    Now=erlang:system_time(millisecond), In=input(),
    lists:foreach(fun({Input,Why})->
        ?assertMatch({ok,#{simulation:=#{blocked:=Why}}},run(#{reference=>Input}))
    end,[{In#{observed_ms=>Now-20000,expires_at_ms=>Now-5000},expired_reference},
         {In#{observed_ms=>Now+60000},future_reference},
         {In#{price=><<"0.003">>},reference_outside_book},
         {In#{price=><<"0.05">>},reference_outside_book}]),
    lists:foreach(fun(O)->?assertEqual({error,invalid_bootstrap_options},run(O)) end,
       [#{enabled=>true},#{reference=>book_mid},#{reference=>maps:remove(source,In)},
        #{reference=>In#{source=><<>>}},#{reference=>In#{expires_at_ms=>Now+3600001}},
        #{reference=>In#{price=>0.01}},#{history_days=>91},#{min_trade_usdt=>0},
        #{target_usdt=>0},#{shock_bps=>10001},#{reference=>In#{extra=>yes}}])
end).

active_and_uid_test() -> fixture(fun()->
    ?A:inject(#{symbol=>?S,side=><<"BUY">>,price=>dec("0.004"),remaining=>dec(1),
                status=><<"SUBMITTED">>,client_id=><<"external">>}),
    ?assertMatch({ok,#{simulation:=#{blocked:=account_not_clear},
                 screen_blockers:=[account_orders_present|_]}},run(#{reference=>input()})),
    ?A:set(uid,<<"bad">>),
    ?assertMatch({error,exchange_account_identity_changed},run(#{}))
end).

stale_market_and_inventory_test() -> fixture(fun()->
    ?A:set(base,0),
    ?assertMatch({ok,#{simulation:=#{starter:=#{blocked:=inventory_two_sided_unfunded}}}},
                 run(#{reference=>input()})),
    M=market(fake,?S), ?A:set(market,M#{age=>60001}),
    ?assertEqual({error,stale_market},run(#{}))
end).

no_automatic_activation_test() ->
    ?assertEqual({error,invalid_sample_count},damage_mm:bootstrap_watch(#{},0)),
    ?assertEqual({error,invalid_sample_count},damage_mm:bootstrap_watch(#{},361)),
    ?assertEqual({error,invalid_bootstrap_options},damage_mm:bootstrap_watch(#{enabled=>true},1)),
    ?assertEqual({error,invalid_bootstrap_options},damage_mm:bootstrap(#{reference=>independent})).

polling_is_read_only_test() -> fixture(fun()->
    Parent=self(),
    Show=fun(Sample)->Parent!{sample,self(),Sample} end,
    {ok,Pid}=damage_mm_bootstrap:watch_with(#{},2,fun run/1,Show),
    Mon=monitor(process,Pid),
    receive
        {sample,Pid,Data} ->
            ?assertMatch(#{mode:=simulation_only,history:=#{qualifying:=3},
                           simulation:=#{blocked:=explicit_reference_required}},Data)
    after 1000 -> error(no_sample)
    end,
    Pid!stop,
    receive {'DOWN',Mon,process,Pid,normal}->ok after 1000 -> error(did_not_stop) end,
    {ok,Failed}=damage_mm_bootstrap:watch_with(#{},2,fun(_)->{error,stale_market} end,Show),
    receive {sample,Failed,{error,stale_market}} -> ok after 1000 -> error(no_error) end,
    Monitor=monitor(process,Failed),
    receive {'DOWN',Monitor,process,Failed,R} when R=:=normal;R=:=noproc -> ok
    after 1000 -> error(retried_bad_snapshot) end
end).
