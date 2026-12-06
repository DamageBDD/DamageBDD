%% Regression fixtures only: no real credentials, network requests or orders.
-module(damage_mm_small_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).

symbol() -> <<"DAMAGEUSDT">>.
market() -> (damage_mm_fake_exchange:fixture_market())#{
    fetched_mono=>erlang:monotonic_time(millisecond)}.
config() -> (damage_mm_config:defaults())#{
    enabled=>true,expected_uid=><<"42">>,max_spread_bps=>20000,
    reserve_usdt=><<"0.25">>,buy_budget_usdt=><<"2">>,sell_budget_base=><<"20">>,
    max_order_usdt=><<"1">>,min_notional_usdt=><<"0">>,levels=>2}.
snapshot(U,D) -> #{uid=><<"42">>,balances=>#{
    <<"USDT">>=>#{available=>dec(U),frozen=>0},
    <<"DAMAGE">>=>#{available=>dec(D),frozen=>0}}}.
plan(U,D,C) -> damage_mm_plan:quotes(symbol(),market(),snapshot(U,D),[],C).
side(S,P) -> [Q||Q<-maps:get(quotes,P),maps:get(side,Q)=:=S].

no_fixed_dollar_floor_test() ->
    C=damage_mm_config:defaults(),
    ?assertEqual(<<"0">>,maps:get(min_notional_usdt,C)),
    ?assertEqual(<<"0">>,maps:get(reserve_usdt,C)),
    ?assertMatch({ok,_},damage_mm_config:validate(#{max_order_usdt=><<"0.1">>})).

explicit_old_reserve_is_preserved_test() ->
    C=(config())#{reserve_usdt=><<"5">>,min_notional_usdt=><<"5">>,max_order_usdt=><<"10">>},
    P=plan(<<"2.55448927">>,10000,C),
    ?assertEqual([],side(<<"BUY">>,P)),
    ?assertEqual(<<"0">>,maps:get(budget_usdt,maps:get(buy,maps:get(funding,P)))),
    ?assert(lists:any(fun(#{side:=Side,reason:=Why})->
        Side=:= <<"BUY">> andalso Why=:=no_spendable_balance end,maps:get(skipped,P))).

screenshot_sized_wallet_test() ->
    %% Synthetic free-base assumption; screenshot totals do not prove free base.
    C=config(),P=plan(<<"2.55448927">>,<<"661139.78">>,C),
    Buys=side(<<"BUY">>,P),Sells=side(<<"SELL">>,P),
    ?assert(Buys=/=[]),?assert(Sells=/=[]),
    Fee=maps:get(fee,P),
    Debit=lists:sum([damage_mm_math:cost(maps:get(price,Q),maps:get(quantity,Q),Fee)||Q<-Buys]),
    ?assert(Debit=<dec(<<"2">>)),
    ?assert(Debit+dec(<<"0.25">>)=<dec(<<"2.55448927">>)),
    ?assert(lists:all(fun(Q)->damage_mm_math:mul(maps:get(price,Q),maps:get(quantity,Q))=<dec(1) end,
                     maps:get(quotes,P))),
    ?assert(lists:sum([maps:get(quantity,Q)||Q<-Sells])=<dec(20)).

sell_only_with_zero_usdt_test() ->
    P=plan(0,100,config()),
    ?assertEqual([],side(<<"BUY">>,P)),?assert(side(<<"SELL">>,P)=/=[]).

buy_only_with_zero_base_test() ->
    P=plan(<<"2.55448927">>,0,config()),
    ?assertEqual([],side(<<"SELL">>,P)),?assert(side(<<"BUY">>,P)=/=[]).

frozen_funds_are_not_spendable_test() ->
    Snap=#{uid=><<"42">>,balances=>#{
        <<"USDT">>=>#{available=>0,frozen=>dec(1000)},
        <<"DAMAGE">>=>#{available=>0,frozen=>dec(100000)}}},
    P=damage_mm_plan:quotes(symbol(),market(),Snap,[],config()),
    ?assertEqual([],maps:get(quotes,P)).

exchange_minimum_quantity_cannot_be_lowered_test() ->
    M=market(),R=maps:get(rules,M),
    Strict=M#{rules=>R#{min_qty=>dec(100)}},
    P=damage_mm_plan:quotes(symbol(),Strict,snapshot(<<"2.55">>,20),[],config()),
    ?assertEqual([],maps:get(quotes,P)),
    ?assert(lists:any(fun(X)->maps:get(reason,X)=:=below_minimum_quantity end,maps:get(skipped,P))).

exchange_limit_notional_cannot_be_lowered_test() ->
    M=market(),R=maps:get(rules,M),Strict=M#{rules=>R#{min_notional=>dec(5)}},
    P=damage_mm_plan:quotes(symbol(),Strict,snapshot(<<"2.55">>,1000),[],config()),
    ?assertEqual([],maps:get(quotes,P)),
    ?assert(lists:any(fun(X)->maps:get(reason,X)=:=below_minimum_notional end,maps:get(skipped,P))).

small_quantity_under_one_token_test() ->
    C=(config())#{reserve_usdt=><<"0">>,reference_price=><<"0.03">>,
                  sell_budget_base=><<"0.2">>,max_order_usdt=><<"0.01">>},
    M=market(),R=maps:get(rules,M),Tiny=M#{rules=>R#{min_qty=>dec(<<"0.01">>)}},
    P=damage_mm_plan:quotes(symbol(),Tiny,snapshot(<<"0.01">>,<<"0.2">>),[],C),
    ?assert(side(<<"BUY">>,P)=/=[]),?assert(side(<<"SELL">>,P)=/=[]),
    ?assert(lists:all(fun(Q)->maps:get(quantity,Q)<dec(1) end,maps:get(quotes,P))).

atto_rounding_reduces_quantity_instead_of_dropping_test() ->
    %% At atto scale, notional and fee must each be rounded upward independently.
    %% The old algebra could choose an unfunded quantity and discard the level.
    C=(config())#{reserve_usdt=><<"0">>,buy_budget_usdt=><<"0.000000000000000003">>,
        sell_budget_base=><<"0">>,reference_price=><<"0.5">>,max_order_usdt=><<"1">>,
        half_spread_bps=>1,levels=>1,fee_buffer_bps=>1},
    M=#{symbol=>symbol(),bid=>dec(<<"0.1">>),ask=>dec(<<"0.9">>),
        bids=>[{dec(<<"0.1">>),dec(1)}],asks=>[{dec(<<"0.9">>),dec(1)}],
        fetched_mono=>erlang:monotonic_time(millisecond),
        rules=>#{base=><<"DAMAGE">>,quote=><<"USDT">>,fee=>0,tick=>1,lot=>1,min_qty=>1,min_price=>1}},
    P=damage_mm_plan:quotes(symbol(),M,snapshot(<<"0.000000000000000003">>,0),[],C),
    [Buy]=side(<<"BUY">>,P),
    ?assert(damage_mm_math:cost(maps:get(price,Buy),maps:get(quantity,Buy),maps:get(fee,P))=<3).

adaptive_level_count_test() ->
    C=(config())#{levels=>8,reserve_usdt=><<"0">>,min_notional_usdt=><<"0.5">>},
    P=plan(<<"0.6">>,0,C),
    ?assertEqual(1,length(side(<<"BUY">>,P))).

small_balance_grid_test() ->
    C=(config())#{reserve_usdt=><<"0">>,levels=>4},
    lists:foreach(fun({U,D,Fee}) ->
        M=market(),R=maps:get(rules,M),X=M#{rules=>R#{fee=>dec(Fee)}},
        P=damage_mm_plan:quotes(symbol(),X,snapshot(U,D),[],C),
        F=maps:get(fee,P),Qs=maps:get(quotes,P),
        BuyCost=lists:sum([damage_mm_math:cost(maps:get(price,Q),maps:get(quantity,Q),F)
                           ||Q<-Qs,maps:get(side,Q)=:= <<"BUY">>]),
        SellCost=lists:sum([maps:get(quantity,Q)+damage_mm_math:mul(maps:get(quantity,Q),F)
                            ||Q<-Qs,maps:get(side,Q)=:= <<"SELL">>]),
        ?assert(BuyCost=<min(dec(U),dec(2))),?assert(SellCost=<dec(D)),
        ?assert(lists:all(fun(Q)->
            P0=maps:get(price,Q),Q0=maps:get(quantity,Q),
            P0 rem maps:get(tick,R)=:=0 andalso Q0 rem maps:get(lot,R)=:=0 andalso
            Q0>=maps:get(min_qty,R) andalso P0*Q0=<dec(1)*damage_mm_math:scale()
        end,Qs))
    end,[{U,D,F}||U<-[<<"0">>,<<"0.01">>,<<"0.1">>,<<"0.5">>,<<"1">>,<<"2.55448927">>],
                   D<-[0,1,20,100],F<-[<<"0">>,<<"0.001">>,<<"0.01">>]]).

rules_row() -> #{<<"symbolCode">>=>symbol(),<<"openTrade">>=>true,
    <<"tickSz">>=>5,<<"lotSz">>=>2,<<"minLmtPr">>=><<"0.00001">>,
    <<"minLmtSz">>=><<"0.01">>,<<"minMktVa">>=><<"5">>,<<"makerFee">>=><<"0.001">>,
    <<"tradeCurrencyCode">>=><<"damage">>,<<"quoteCurrencyCode">>=><<"usdt">>}.

metadata_does_not_apply_market_minimum_to_limit_test() ->
    R=damage_mm_coinstore:decode_rules([rules_row()],symbol()),
    ?assertEqual(0,maps:get(min_notional,R)),
    ?assertEqual(false,maps:get(limit_notional_reported,R)).

optional_limit_minimum_is_preserved_test() ->
    R=damage_mm_coinstore:decode_rules([(rules_row())#{<<"minLmtVa">>=><<"0.75">>}],symbol()),
    ?assertEqual(dec(<<"0.75">>),maps:get(min_notional,R)),
    ?assertEqual(true,maps:get(limit_notional_reported,R)).

metadata_missing_field_is_precise_test() ->
    ?assertError({invalid_market_metadata,tickSz,missing,missing},
        damage_mm_coinstore:decode_rules([maps:remove(<<"tickSz">>,rules_row())],symbol())).

metadata_case_and_boolean_encoding_test() ->
    R=(rules_row())#{<<"symbolCode">>=><<"damageusdt">>,<<"openTrade">>=><<"true">>},
    ?assertEqual(dec(<<"0.00001">>),maps:get(tick,damage_mm_coinstore:decode_rules([R],symbol()))),
    ?assertError(symbol_not_trading,
        damage_mm_coinstore:decode_rules([R#{<<"openTrade">>=>0}],symbol())).

metadata_ambiguous_symbol_fails_closed_test() ->
    ?assertError({invalid_market_metadata,symbolCode,duplicate_symbol,list},
        damage_mm_coinstore:decode_rules([rules_row(),rules_row()],symbol())).

metadata_unrecognized_precision_fails_closed_test() ->
    ?assertError({invalid_market_metadata,tickSz,unsupported_precision,binary},
        damage_mm_coinstore:decode_rules([(rules_row())#{<<"tickSz">>=><<"0.00001">>}],symbol())).

stage_error_does_not_leak_secrets_test() ->
    Secret = <<"private-value-never-print">>,
    E=try damage_mm_coinstore:checked(market,fun()->error({badmatch,#{api_secret=>Secret}}) end)
      catch _:Why -> damage_mm_coinstore:safe_error(Why) end,
    ?assertMatch({mm_stage,market,{unexpected_exception,#{class:=error,reason:=badmatch}}},E),
    ?assertEqual(nomatch,binary:match(term_to_binary(E),Secret)).

innermost_stage_is_preserved_test() ->
    E=try damage_mm_coinstore:checked(market,fun()->
        damage_mm_coinstore:checked(symbol_metadata_decode,fun()->
            damage_mm_coinstore:decode_rules([],symbol()) end) end)
      catch _:Why -> damage_mm_coinstore:safe_error(Why) end,
    ?assertMatch({mm_stage,symbol_metadata_decode,
        {invalid_market_metadata,symbolCode,no_matching_symbol,missing}},E).

small_live_cycle_test_() ->
    {timeout,15,fun() ->
        {ok,_}=application:ensure_all_started(crypto),
        {ok,_}=damage_mm_fake_exchange:start_link(),
        P=filename:join("/tmp","damage-mm-small-"++integer_to_list(erlang:unique_integer([positive]))),
        try
            ok=damage_mm_fake_exchange:set(quote,dec(<<"2.55448927">>)),
            ok=damage_mm_fake_exchange:set(base,dec(100)),
            C=config(),
            {ok,#{state:=quoting,active_orders:=N}}=
                damage_mm_cycle:run(symbol(),C,damage_mm_fake_exchange,P,fun()->ok end),
            ?assert(N>0),
            Before=damage_mm_fake_exchange:events(),
            {ok,#{state:=quoting}}=
                damage_mm_cycle:run(symbol(),C,damage_mm_fake_exchange,P,fun()->ok end),
            ?assertEqual(Before,damage_mm_fake_exchange:events())
        after damage_mm_fake_exchange:stop(),file:delete(P) end
    end}.

no_funds_is_not_an_exception_test_() ->
    {timeout,15,fun() ->
        {ok,_}=application:ensure_all_started(crypto),
        {ok,_}=damage_mm_fake_exchange:start_link(),
        P=filename:join("/tmp","damage-mm-empty-"++integer_to_list(erlang:unique_integer([positive]))),
        try
            ok=damage_mm_fake_exchange:set(quote,0),ok=damage_mm_fake_exchange:set(base,0),
            ?assertMatch({ok,#{state:=insufficient_funded_depth,active_orders:=0}},
                damage_mm_cycle:run(symbol(),config(),damage_mm_fake_exchange,P,fun()->ok end)),
            ?assertEqual([],damage_mm_fake_exchange:events())
        after damage_mm_fake_exchange:stop(),file:delete(P) end
    end}.

preview_is_read_only_and_reports_funding_test_() ->
    {timeout,15,fun() ->
        {ok,_}=application:ensure_all_started(crypto),
        {ok,_}=damage_mm_fake_exchange:start_link(),
        Old=application:get_env(damage,mm_state_dir),
        Dir=filename:join("/tmp","damage-mm-preview-"++integer_to_list(erlang:unique_integer([positive]))),
        application:set_env(damage,mm_state_dir,Dir),
        try
            ok=damage_mm_fake_exchange:set(quote,dec(<<"2.55448927">>)),
            {ok,R}=damage_mm:preview_with(symbol(),config(),damage_mm_fake_exchange),
            ?assertEqual(preview_only,maps:get(mode,R)),
            ?assert(maps:is_key(funding,R)),?assert(maps:is_key(skipped,R)),
            ?assertEqual([],damage_mm_fake_exchange:events()),
            ok=damage_mm_fake_exchange:set(fail_snapshot,true),
            ?assertEqual({error,{mm_stage,balances,snapshot_unavailable}},
                damage_mm:preview_with(symbol(),config(),damage_mm_fake_exchange))
        after
            damage_mm_fake_exchange:stop(),file:del_dir_r(Dir),
            case Old of {ok,V}->application:set_env(damage,mm_state_dir,V);
                        undefined->application:unset_env(damage,mm_state_dir) end
        end
    end}.
