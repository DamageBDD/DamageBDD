%% Apache-2.0. Local JSON fixtures only. No network access or exchange credentials.
-module(damage_mm_reference_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_reference,[read/1,validate/1]).
-import(damage_mm_math,[dec/1]).

fixture(F) ->
    Base=filename:join("/tmp","mm-reference-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(10)))),
    ok=file:make_dir(Base),
    try
        P=#{path=>filename:join(Base,"observations.json"),sources=>[<<"venue_a">>,<<"venue_b">>]},
        F(P,erlang:system_time(millisecond)-10000)
    after file:del_dir_r(Base) end.

row(S,T,Price,Qty) -> #{source=>S,ts_ms=>T,price=>Price,quantity=>Qty}.
three(S,T,P) -> [row(S,T+Dt,P,<<"200">>) || Dt<-[0,1000,2000]].
rows(T) -> three(<<"venue_a">>,T,<<"0.01">>)++three(<<"venue_b">>,T,<<"0.01">>).
save(P,Rows) -> raw(P,jsx:encode(#{symbol=><<"DAMAGEUSDT">>,observations=>Rows})).
raw(P,B) -> ok=file:write_file(maps:get(path,P),B).

median_vwap_twap_test()->fixture(fun(P,T)->
    %% A's median is 1. Its VWAP is 1.0025 and its time-weighted
    %% price from first to last is 0.9975 regardless of row order.
    A=[row(<<"venue_a">>,T,<<"0.99">>,<<"2">>),
       row(<<"venue_a">>,T+1000,<<"1">>,<<"2">>),
       row(<<"venue_a">>,T+4000,<<"1.01">>,<<"4">>)],
    B=three(<<"venue_b">>,T,<<"1.01">>),
    save(P,lists:reverse(A++B)),
    End=T+60000,
    ?assertMatch(#{price:=1005000000000000000,as_of_ms:=T,expires_at_ms:=End,
                   divergence_bps:=100,sources:=[#{count:=3,dispersion_bps:=100,
                   vwap:= <<"1.0025">>,twap:= <<"0.9975">>,median:= <<"1">>},_]},read(P)),
    ?assertEqual(read(P),read(P#{path=>list_to_binary(maps:get(path,P))}))
end).

balanced_sources_test()->fixture(fun(P,T)->
    %% A flood at venue_a has only one vote in the cross-source median.
    A=[row(<<"venue_a">>,T+Dt,<<"1">>,<<"1000">>)||Dt<-lists:seq(0,5000,250)],
    B=three(<<"venue_b">>,T,<<"1.01">>),
    C=three(<<"venue_c">>,T,<<"1.015">>),
    save(P,A++B++C),
    Report=read(P#{sources=>[<<"venue_c">>,<<"venue_b">>,<<"venue_a">>]}),
    ?assertEqual(dec(<<"1.01">>),maps:get(price,Report))
end).

reject_spoofed_sources_test()->fixture(fun(P,T)->
    A=three(<<"venue_a">>,T,<<"1">>),
    save(P,A),
    ?assertError(insufficient_reference_samples,read(P)),
    save(P,rows(T)++three(<<"unexpected">>,T,<<"0.01">>)),
    ?assertError(unknown_reference_source,read(P)),
    save(P,[hd(rows(T))|rows(T)]),
    ?assertError(duplicate_reference_timestamp,read(P)),
    save(P,A++three(<<"venue_b">>,T,<<"1.1">>)),
    ?assertError(reference_sources_diverge,read(P)),
    save(P,[row(<<"venue_a">>,T+3000,<<"10">>,<<"1">>)|rows(T)]),
    ?assertError(reference_price_outlier,read(P))
end).

expiry_test()->fixture(fun(P,T)->
    save(P,rows(T-100000)),
    ?assertError(stale_reference,read(P)),
    save(P,rows(T+20000)),
    ?assertError(future_reference,read(P)),
    [H|Rest]=rows(T),
    save(P,[H#{ts_ms=><<"1234">>}|Rest]),
    ?assertError(invalid_reference_timestamp,read(P)),
    save(P,[H#{ts_ms=>T-60000}|Rest]),
    ?assertError(stale_reference,read(P)),
    save(P,[X#{ts_ms=>T+(maps:get(ts_ms,X)-T) div 10}||X<-rows(T)]),
    ?assertError(reference_span_too_short,read(P))
end).

amount_test()->fixture(fun(P,T)->
    [H|Rest]=rows(T),
    save(P,[H#{quantity=><<"99.999999999999999999">>}|Rest]),
    ?assertError(reference_notional_too_small,read(P)),
    save(P,[H#{quantity=><<"100">>}|Rest]),
    ?assertEqual(dec(<<"0.01">>),maps:get(price,read(P))),
    ?assertError(reference_notional_too_small,read(P#{min_notional_usdt=>2})),
    lists:foreach(fun(Bad)->
        save(P,[maps:merge(H,Bad)|Rest]),
        ?assertError(invalid_reference_decimal,read(P))
    end,[#{price=>0.01},#{price=>1},#{price=><<"0">>},#{quantity=><<"0">>},#{quantity=>null}])
end).

bad_config_test()->fixture(fun(P,_)->
    lists:foreach(fun(Bad)->
        ?assertError(invalid_reference_config,validate(maps:merge(P,Bad)))
    end,[#{sources=>[<<"one">>]},#{sources=>[<<"one">>,<<"one">>]},
         #{sources=>[<<"One">>,<<"one">>]},#{sources=>[<<>>,<<"two">>]},
         #{path=><<"https://bad.example/prices">>},#{path=>"/tmp/ab\000cd"},
         #{max_age_ms=>4999},#{max_age_ms=>120001},#{max_age_ms=>5000.0},
         #{min_notional_usdt=>0},#{max_divergence_bps=>501},#{max_dispersion_bps=>0},
         #{max_divergence_bp=>10}])
end).

file_validation_test()->fixture(fun(P,T)->
    ?assertError(reference_file_unavailable,read(P)),
    raw(P,binary:copy(<<"x">>,262145)),
    ?assertError(reference_file_too_large,read(P)),
    raw(P,<<"{private data must never appear in the failure}">>),
    ?assertError(invalid_reference_observations,read(P)),
    raw(P,jsx:encode(#{symbol=><<"BTCUSDT">>,observations=>rows(T)})),
    ?assertError(reference_symbol_mismatch,read(P)),
    save(P,rows(T)),
    Link=maps:get(path,P)++".link",
    ok=file:make_symlink(maps:get(path,P),Link),
    ?assertError(reference_file_unavailable,read(P#{path=>Link})),
    {ok,Good}=file:read_file(maps:get(path,P)),
    lists:foreach(fun({Key,Duplicate})->
        Modified=binary:replace(Good,Key,Duplicate),
        ?assertNotEqual(Good,Modified),
        raw(P,Modified),
        ?assertError(invalid_reference_observations,read(P))
    end,[{<<"\"symbol\":">>,<<"\"symbol\":\"BTCUSDT\",\"symbol\":">>},
         {<<"\"price\":">>,<<"\"price\":\"100\",\"price\":">>}]),
    save(P,lists:duplicate(513,hd(rows(T)))),
    ?assertError(invalid_reference_observations,read(P))
end).

public_trades_test() ->
    Now=erlang:system_time(millisecond)-1000,
    Trades=[#{<<"symbol">>=><<"damageusdt">>,<<"tradeId">>=>N,
           <<"ts">>=>Now-N*1000,<<"price">>=><<"0.01">>,<<"volume">>=><<"100">>}
           ||N<-[1,2,3,72]],
    [First|Rest]=Trades,
    Window=fun damage_mm_reference:trade_window/1,
    ?assertMatch(#{returned:=4,recent:=3,qualifying:=3,status:=single_venue_sample,
                   mode:=diagnostic_only,statistics:=#{vwap:= <<"0.01">>,twap:= <<"0.01">>}},
                 Window(Trades)),
    ?assertMatch(#{status:=insufficient,qualifying:=2},Window([First#{<<"volume">>=><<"99">>}|Rest])),
    ?assertMatch(#{status:=insufficient,newest_age_ms:=undefined},Window([])),
    ?assertError(invalid_public_trades,Window([First#{<<"symbol">>=><<"BTCUSDT">>}])),
    ?assertError(invalid_public_trades,Window([First#{<<"ts">>=>Now+100000}])),
    ?assertError(duplicate_public_trade,Window([First#{<<"tradeId">>=><<"01">>}|Trades])).

print_row(Id,T,P,Q) ->
    #{symbol=><<"DAMAGEUSDT">>,tradeId=>Id,ts=>T,price=>P,volume=>Q}.

history_ties_test() ->
    T=erlang:system_time(millisecond)-10000,
    %% Same-ms VWAP is 2.5. Carry that for 1s and the next print at 4
    %% for 3s. The last timestamp has zero duration.
    Rows=[print_row(4,T+4000,<<"10">>,<<"1">>),
          print_row(2,T,<<"3">>,<<"3">>),print_row(3,T+1000,<<"4">>,<<"1">>),
          print_row(1,T,<<"1">>,<<"1">>)],
    R=damage_mm_reference:history(Rows,1,60000),
    ?assertMatch(#{mode:=diagnostic_only,returned:=4,qualifying:=4,status:=single_venue_sample,
        last_trade:=#{id:= <<"4">>,price:= <<"10">>,quantity:= <<"1">>,notional_usdt:= <<"10">>},
        statistics:=#{span_ms:=4000,min:= <<"1">>,max:= <<"10">>,median:= <<"3.5">>,
                      distinct_times:=3,vwap:= <<"4">>,twap:= <<"3.625">>}},R),
    Ties=damage_mm_reference:history([lists:nth(2,Rows),lists:nth(4,Rows)],<<"1">>,60000),
    ?assertMatch(#{status:=insufficient,last_trade:=#{id:= <<"2">>},
        statistics:=#{span_ms:=0,twap:=unavailable,vwap:= <<"2.5">>}},Ties).

history_filter_test() ->
    T=erlang:system_time(millisecond)-1000,
    Rows=[print_row(1,T-60000,<<"0.1">>,<<"1">>),print_row(2,T-500,<<"1">>,<<"1">>),
          print_row(3,T,<<"0.01">>,<<"99.999999999999999999">>)],
    ?assertMatch(#{returned:=3,stale:=1,subthreshold:=1,qualifying:=1,
        last_trade:=#{id:= <<"3">>},statistics:=#{median:= <<"1">>}},
        damage_mm_reference:history(Rows,<<"1">>,60000)),
    ?assertMatch(#{statistics:=unavailable,status:=insufficient,qualifying:=0},
        damage_mm_reference:history(Rows,2,90*86400000)),
    ?assertMatch(#{last_trade:=undefined,newest_age_ms:=undefined,statistics:=unavailable},
        damage_mm_reference:history([],0,60000)).

history_invalid_test() ->
    T=erlang:system_time(millisecond)-1000,
    R=print_row(1,T,<<"1">>,<<"1">>),
    F=fun(Rows)->damage_mm_reference:history(Rows,1,60000) end,
    ?assertError(duplicate_public_trade,F([R,R#{tradeId=><<"01">>,ts=>T-90000}])),
    [?assertError(invalid_public_trades,F([Bad]))||Bad<-
        [R#{tradeId=><<"+1">>},R#{price=>0.1},R#{ts=>T+100000},R#{time=>0},R#{volume=><<"0">>},
         R#{symbol=><<"BTCUSDT">>},R#{<<"symbol">>=><<"BTCUSDT">>},maps:remove(volume,R)]],
    ?assertError(invalid_public_trades,F(lists:duplicate(101,R))),
    ?assertError(invalid_history_config,damage_mm_reference:history([R],1,90*86400000+1)),
    ?assertError(invalid_history_config,damage_mm_reference:history([R],-1,1000)).
