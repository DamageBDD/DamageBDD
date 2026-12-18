%% Offline fixture. No API keys, orders or inference.
-module(damage_mm_strategy_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-define(S,<<"DAMAGEUSDT">>).
-define(A,damage_mm_fake_exchange).

fixture(F) ->
    Root=filename:join("/tmp","strategy-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Root),
    Old=[{K,application:get_env(damage,K)}||K<-[mm_state_dir,mm_advisor,billing_sats_per_damage]],
    {ok,_}=?A:start_link(),
    try
        ok=application:set_env(damage,mm_state_dir,Root),
        ok=application:set_env(damage,mm_advisor,off),
        ok=application:unset_env(damage,billing_sats_per_damage),
        ok=damage_mm_config:save(?S,#{levels=>2,buy_budget_usdt=>2,max_order_usdt=>1,
            sell_budget_base=>20,reserve_usdt=><<"0.25">>,fee_buffer_bps=>20,
            max_spread_bps=>20000,expected_uid=><<"42">>}),
        Path=damage_mm_disk:path(?S,journal),
        File=filename:join(Root,"reference.json"),
        ?A:set(base,dec("773798.4")), ?A:set(quote,dec("21.54102177240268")),
        book("0.00428","0.046"),
        Before=file:read_file(damage_mm_disk:path(?S,config)),
        F(Path,File),
        ?assertEqual(Before,file:read_file(damage_mm_disk:path(?S,config))),
        ?assertEqual([],?A:events())
    after
        ?A:stop(),file:del_dir_r(Root),
        [case V of undefined -> application:unset_env(damage,K);
               {ok,Prev} -> application:set_env(damage,K,Prev) end || {K,V}<-Old]
    end.

book(Bid,Ask) ->
    M=?A:fixture_market(), B=dec(Bid), A=dec(Ask),
    ?A:set(market,M#{bid=>B,ask=>A,bids=>[{B,dec("464.28")}],asks=>[{A,dec("4449.71")}],
                    rules=>(maps:get(rules,M))#{fee=>dec("0.002")}}).

profile(File,Age) ->
    Now=erlang:system_time(millisecond)-Age,
    Sources=[<<"one">>,<<"two">>],
    Rows=[#{source=>Src,quantity=><<"500">>,ts_ms=>Now-Dt-Offset,price=><<"0.00428">>}
          ||{Src,Offset}<-lists:zip(Sources,[0,137]),Dt<-[3000,2000,1000]],
    ok=file:write_file(File,jsx:encode(#{symbol=>?S,observations=>Rows})),
    {ok,P}=damage_mm:native_profile(File,Sources,<<"0.004">>,<<"0.0046">>), P.

read(P) -> damage_mm:optimize_with(P,?A).

wide_book_and_trial_spend_test() -> fixture(fun(Path,_) ->
    C=damage_mm_config:load(?S),
    J=damage_mm_cycle:journal(Path,C),
    Buy=#{status=><<"CANCELED">>,side=><<"BUY">>,price=>dec("0.00429"),quantity=>dec("232.17")},
    Sell=#{status=><<"CANCELED">>,side=><<"SELL">>,price=>dec("0.04599"),quantity=>dec(20)},
    ok=damage_mm_disk:write(Path,J#{submitted=>dec("3.8316186"),
        trial_open=>false,trial_orders=>#{<<"a">>=>Buy,<<"b">>=>Sell},
        pair_verified_ms=>1797572806207,last_public_visible=>true}),
    Before=file:read_file(Path),
    {ok,R}=read(#{}),
    ?assertMatch(#{mode:=read_only,enabled:=false,
      public_mid_band:=#{spread_bps_ceiling:=16596,bid_usdt:= <<"0">>,ask_usdt:= <<"0">>},
      gross_budget:=#{remaining_usdt:= <<"196.1530549256">>},
      last_trial:=#{depth:=#{spread_bps_ceiling:=16588,bid_usdt:= <<"0">>,ask_usdt:= <<"0">>},
                    filled_damage:= <<"0">>,last_public_visible:=true},
      limits:=#{ask_upper_usdt:= <<"0.9384">>},
      starter_limits:=#{daily_remaining_usdt:= <<"0.1683814">>},
      next_utc_day:=#{mode:=capacity_only,reset_at_utc:=_,
        gross_remaining_usdt:= <<"196.1530549256">>,
        evaluated_policy:=#{necessary_condition_failures:=[sell_budget_base]},
        starter:=#{daily_remaining_usdt:= <<"4">>,necessary_condition_failures:=[]}},
      brief:=#{wide_book:=true,inventory_heavy:=true,independent_feed:=false},
      search:=#{status:=blocked,best:=none,evaluated:=0}},R),
    Reset=maps:get(reset_at_utc,maps:get(next_utc_day,R)),
    ?assertMatch(<<_:10/binary,"T00:00:00Z">>,Reset),
    #{issues:=Issues,daily_limited:=false}=maps:get(brief,R),
    ?assert(lists:member(starter_daily_limit,Issues)),
    ?assert(lists:member(sell_budget_base,Issues)),
    ?assertNot(lists:member(daily_submission_limit,maps:get(blockers,R))),
    ?assert(lists:member(public_spread_limit,maps:get(blockers,R))),
    ?assert(lists:member(independent_reference_required,maps:get(blockers,R))),
    ?assertMatch(#{source:=deterministic,reason:=disabled},damage_mm:advise(R)),
    ?assertMatch(#{reason:=invalid_local_config},damage_mm:advise(R,#{model=><<"bad">>})),
    ?assertEqual({ok,off},application:get_env(damage,mm_advisor)),
    ?assertEqual({error,changed_report},damage_mm:advise(R#{blockers=>[]},#{})),
    ?assertEqual({error,changed_report},damage_mm:advise(R#{blockers=>[]})),
    ?assertEqual({ok,R},read(#{})),
    ?assertEqual(Before,file:read_file(Path))
end).

activation_policy_test() ->
    Paused=damage_mm_config:defaults(),
    Unsafe=Paused#{enabled=>true,max_spread_bps=>20000},
    ?assertEqual(ok,damage_mm_risk:activation(?S,Paused)),
    ?assertEqual(ok,damage_mm_risk:activation(<<"BTCUSDT">>,Unsafe)),
    ?assertError(depth_policy_off,damage_mm_risk:activation(?S,Unsafe)),
    WithDepth=Unsafe#{depth_policy=>#{target_usdt=>1}},
    ?assertError(wide_midpoint_allowed,damage_mm_risk:activation(?S,WithDepth)),
    ?assertEqual(ok,damage_mm_risk:activation(?S,WithDepth#{max_spread_bps=>500})).

eligible_profile_test() -> fixture(fun(Path,File) ->
    book("0.00420","0.00436"),
    P=profile(File,0),
    ok=application:set_env(damage,billing_sats_per_damage,1),
    {ok,#{blockers:=[],search:=#{evaluated:=50,qualified:=N,status:=review_only,
        best:=#{tuning:=T,depth:=Depth,paired_depth_usdt:=DepthMin,orders:=Orders,
                stress:=#{shock_bps:=2000}}},
        brief:=#{target_met:=true,independent_feed:=true,billing_isolated:=true}}}=read(P),
    ?assert(N>0),?assertEqual(4,length(Orders)),
    ?assert(dec(DepthMin)>=dec("1.95")),
    ?assert(maps:get(spread_bps_ceiling,Depth)=<150),
    {ok,C}=damage_mm_config:validate(maps:merge(damage_mm_config:load(?S),maps:merge(P,T))),
    Preview=damage_mm_cycle:depth_preview(?S,C,?A:market(fake,?S),?A:snapshot(fake),[],
                                        damage_mm_cycle:journal(Path,C)),
    ?assertMatch(#{planned:=Depth,depth_check:=ok},Preview),
    ?assertNot(filelib:is_file(Path))
end).

reject_stale_or_missing_reference_test() -> fixture(fun(Path,File) ->
    book("0.00420","0.00436"),
    P=profile(File,70000),
    ?assertMatch({ok,#{search:=#{best:=none,reason:=stale_reference},
                      blockers:=[independent_reference_invalid]}},read(P)),
    ok=file:delete(File),
    ?assertMatch({ok,#{search:=#{best:=none,reason:=reference_file_unavailable}}},read(P)),
    ?assertNot(filelib:is_file(Path))
end).

budget_and_account_veto_test() -> fixture(fun(Path,File) ->
    book("0.00420","0.00436"), P=profile(File,0),
    C=damage_mm_config:load(?S), J=damage_mm_cycle:journal(Path,C),
    ok=damage_mm_disk:write(Path,J#{submitted=>dec("3.8316186")}),
    {ok,#{blockers:=B,search:=#{best:=none}}}=read(P),
    ?assert(lists:member(daily_submission_limit,B)),
    ok=damage_mm_disk:write(Path,J#{day=>0,submitted=>dec(198)}),
    {ok,#{blockers:=B2,next_utc_day:=#{starter:=#{necessary_condition_failures:=Next}}}}=read(P),
    ?assert(lists:member(gross_budget,Next)),
    ?assert(lists:member(budget_exhausted,B2)),
    ok=damage_mm_disk:write(Path,J#{trial_open=>true}),
    ?assertMatch({ok,#{blockers:=[cleanup_pending]}},read(P)),
    ok=damage_mm_disk:write(Path,J#{uid=><<"other">>}),
    ?assertMatch({error,exchange_account_identity_changed},read(P)),
    ?assertMatch({error,_},read(P#{enabled=>true}))
end).

coarse_tick_and_fee_floor_test() -> fixture(fun(Path,File) ->
    book("0.00420","0.00436"), P=profile(File,0),
    ?assertMatch({ok,#{blockers:=[unsafe_spread_guard],search:=#{best:=none}}},
        read(P#{max_spread_bps=>501})),
    ?assertMatch({ok,#{search:=#{best:=none,status:=no_match,qualified:=0}}},
        read(P#{half_spread_bps=>74})),
    ?assertMatch({ok,#{search:=#{status:=no_match,best:=none}}},
        read(P#{fee_buffer_bps=>70})),
    ?assertNot(filelib:is_file(Path))
end).
