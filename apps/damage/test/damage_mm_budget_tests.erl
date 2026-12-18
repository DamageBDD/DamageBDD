%% Offline conservation tests. No exchange credentials, network or shared journal.
-module(damage_mm_budget_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-define(B,damage_mm_budget).
-define(A,damage_mm_fake_exchange).
-define(S,<<"DAMAGEUSDT">>).

buy(Amount) -> #{symbol=>?S,side=><<"BUY">>,price=>dec(1),quantity=>dec(Amount)}.

exact_cap_and_rounding_test() ->
    J=#{submitted=>0},
    %% A fee of one atto-DAMAGE converts to two atto-USDT on the SELL.
    Q=(buy(1))#{price=>dec(2),quantity=>1}, Fee=dec("0.004"),
    ?assertEqual(7,?B:charge([Q,Q#{side=><<"SELL">>}],Fee)),
    ?assertEqual(ok,?B:check(J,[buy(200)],0)),
    Full=?B:record(J,buy(200),0),
    ?assertMatch(#{remaining_usdt:= <<"0">>,used_usdt:= <<"200">>},?B:report(Full)),
    ?assertError(budget_exhausted,?B:check(Full,[Q],0)),
    ?assertError(budget_exhausted,?B:record(Full,Q,Fee)),
    ?assertError(budget_exhausted,?B:check(J,[buy(200)],Fee)),
    ?assertError(invalid_budget_order,?B:check(J,[Q#{side=><<"UNKNOWN">>}],Fee)),
    ?assertError(invalid_gross_budget,?B:check(#{submitted=>-1},[Q],Fee)),
    ?assertError(invalid_gross_budget,?B:check(Full#{submitted=>dec(201)},[Q],Fee)).

legacy_rollover_test() ->
    J=#{day=>0,submitted=>dec("3.8316186")},
    Report=?B:report(J),
    ?assertMatch(#{legacy_principal_usdt:= <<"3.8316186">>,
                   legacy_fee_reserve_usdt:= <<"0.0153264744">>,
                   used_usdt:= <<"3.8469450744">>,remaining_usdt:= <<"196.1530549256">>},Report),
    Rolled=damage_mm_cycle:roll_day(J),
    ?assertEqual(0,maps:get(submitted,Rolled)),
    ?assertEqual(Report,?B:report(Rolled)),
    ?assertEqual(Report,?B:report(damage_mm_cycle:roll_day(Rolled#{day=>0}))),
    ?assertError(budget_exhausted,?B:check(Rolled,[buy(197)],0)).

fixture(F) ->
    Dir=filename:join("/tmp","budget-mm-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Dir), Old=application:get_env(damage,mm_state_dir),
    {ok,_}=?A:start_link(),
    try
        ok=application:set_env(damage,mm_state_dir,Dir),
        B=dec("0.00428"),A=dec("0.046"),M=?A:fixture_market(),
        ?A:set(market,M#{bid=>B,ask=>A,bids=>[{B,dec(500)}],asks=>[{A,dec(500)}],
                         rules=>(maps:get(rules,M))#{fee=>dec("0.002")}}),
        ?A:set(base,dec("773798.4")),?A:set(quote,dec("21.54102177240268")),
        {ok,C}=damage_mm_config:validate(#{levels=>2,buy_budget_usdt=>2,max_order_usdt=>1,
            sell_budget_base=>20,reserve_usdt=><<"0.25">>,fee_buffer_bps=>20,
            max_spread_bps=>20000,expected_uid=><<"42">>}),
        F(C,damage_mm_disk:path(?S,journal))
    after
        ?A:stop(),file:del_dir_r(Dir),
        case Old of undefined->application:unset_env(damage,mm_state_dir);
                    {ok,V}->application:set_env(damage,mm_state_dir,V) end
    end.

journal(C,P) -> damage_mm_cycle:journal(P,C).
execute(C,P,Guard) ->
    {ok,#{confirmation:=H}=R}=damage_mm_trial:prepare(C,?A,P),
    damage_mm_cycle:trial_execute(C,?A,P,R,{confirm_live_pair,H},Guard).

batch_preflight_test() -> fixture(fun(C,P) ->
    %% First BUY fits, but neither the pair nor the complete ladder fits.
    J=?B:record(journal(C,P),buy("198.9"),0),
    ok=damage_mm_disk:write(P,J),
    ?assertEqual({error,budget_exhausted},damage_mm_trial:prepare(C,?A,P)),
    ?assertMatch({error,#{reason:=budget_exhausted,gross_budget:=#{remaining_usdt:= <<"1.1">>}}},
        damage_mm_cycle:run(?S,C#{enabled=>true},?A,P,fun()->ok end)),
    ?assertEqual([],?A:events()),
    ?assertEqual(?B:report(J),?B:report(journal(C,P)))
end).

btc_worker_is_separate_test() -> fixture(fun(C,_) ->
    Btc= <<"BTCUSDT">>, P=damage_mm_disk:path(Btc,journal),
    M=?A:market(fake,?S),
    ?A:set(base_currency,<<"BTC">>),
    ?A:set(market,M#{symbol=>Btc,rules=>(maps:get(rules,M))#{base=><<"BTC">>}}),
    J=journal(C,P),
    ok=damage_mm_disk:write(P,J#{submitted=>dec(250)}),
    {ok,#{active_orders:=N}=Info}=damage_mm_cycle:run(Btc,C#{enabled=>true},?A,P,fun()->ok end),
    ?assert(N>0),?assertNot(maps:is_key(gross_budget,Info)),
    ?assert(maps:get(submitted,journal(C,P))>dec(250))
end).

rollback_before_post_test() -> fixture(fun(C,P) ->
    Guard=fun()->
        J=journal(C,P),
        case map_size(maps:get(orders,J)) of
            0 -> ok;
            1 -> self()!{before_post,?A:events(),?B:report(J)},error(operator_stop)
        end
    end,
    ?assertMatch({error,#{reason:=operator_stop,cleanup:=confirmed}},execute(C,P,Guard)),
    receive {before_post,[],#{used_usdt:= <<"0.9999933372">>}} -> ok
    after 0 -> error(missing_durable_charge) end,
    ?assertEqual([],?A:events()),
    J=journal(C,P),?assertEqual(0,maps:get(submitted,J)),
    ?assertMatch(#{used_usdt:= <<"0">>},?B:report(J))
end).

no_refund_after_post_test() ->
    lists:foreach(fun(Mode)->fixture(fun(C,P)->
        ok=?A:set(mode,Mode),
        ?assertMatch({error,_},execute(C,P,fun()->ok end)),
        ?assertEqual(1,length([X||{place,X}<-?A:events()])),
        J=journal(C,P),
        ?assertMatch(#{used_usdt:= <<"0.9999933372">>},?B:report(J)),
        _=damage_mm_cycle:run(?S,C,?A,P,fun()->ok end),
        ?assertEqual(?B:report(J),?B:report(journal(C,P)))
    end) end,[reject,invisible_timeout,accept_timeout]).

completed_pair_persists_test() -> fixture(fun(C,P) ->
    Guard=fun()->case length(?A:events())>=2 of true->error(operator_stop); false->ok end end,
    ?assertMatch({error,#{reason:=operator_stop,cleanup:=confirmed}},execute(C,P,Guard)),
    J=journal(C,P),
    ?assertEqual(dec("1.9158093"),maps:get(submitted,J)),
    ?assertMatch(#{used_usdt:= <<"1.9234725372">>},?B:report(J)),
    ok=damage_mm_disk:write(P,J#{day=>0}),
    ?assertMatch({ok,#{gross_budget:=#{used_usdt:= <<"1.9234725372">>}}},
                 damage_mm_trial:prepare(C,?A,P)),
    ok=?A:set(events,[]),
    ?assertMatch({error,#{reason:=operator_stop,cleanup:=confirmed}},execute(C,P,Guard)),
    Latest=journal(C,P),
    ?assertEqual(dec("1.9158093"),maps:get(submitted,Latest)),
    ?assertMatch(#{used_usdt:= <<"3.8469450744">>},?B:report(Latest))
end).
