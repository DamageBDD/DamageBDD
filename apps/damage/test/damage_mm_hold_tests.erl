%% Apache-2.0. A single approved hold against an isolated fake account.
-module(damage_mm_hold_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-define(A,damage_mm_fake_exchange).
-define(S,<<"DAMAGEUSDT">>).

limits() ->
    #{hold_seconds=>900,max_buy_price=><<"0.00429">>,min_sell_price=><<"0.04599">>}.

fixture(F) ->
    Suffix=binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12))),
    Dir=filename:join("/tmp","damage-mm-hold-"++Suffix),
    ok=file:make_dir(Dir),ok=file:change_mode(Dir,8#700),
    Old=application:get_env(damage,mm_state_dir),
    try
        ok=application:set_env(damage,mm_state_dir,Dir),
        {ok,C}=damage_mm_config:validate(#{expected_uid=><<"42">>,enabled=>false,
            max_spread_bps=>20000,max_order_usdt=>1,buy_budget_usdt=>2,sell_budget_base=>20}),
        ok=damage_mm_config:save(?S,C),
        {ok,_}=?A:start_link(),
        try
            M=?A:fixture_market(),B=dec("0.00428"),A=dec("0.046"),
            ok=?A:set(market,M#{bid=>B,ask=>A,bids=>[{B,dec(10000)}],asks=>[{A,dec(10000)}],
                                 rules=>(maps:get(rules,M))#{fee=>dec("0.002")}}),
            P=damage_mm_disk:path(?S,journal),
            F(C,P),
            ?assertEqual(C,damage_mm_config:load(?S)),
            ?assertEqual([],?A:active(none,?S)),
            ?assertEqual(#{},maps:get(orders,damage_mm_cycle:journal(P,C)))
        after ?A:stop() end
    after
        case Old of undefined->application:unset_env(damage,mm_state_dir);
                    {ok,V}->application:set_env(damage,mm_state_dir,V) end,
        file:del_dir_r(Dir)
    end.

prepare(C,P,L) -> damage_mm_trial:prepare(C,?A,P,L).
events(K) -> [I || {Kind,I}<-?A:events(),Kind=:=K].
decision(R) -> {confirm_live_hold,maps:get(confirmation,R)}.
execute(C,P,R,D,Guard) -> damage_mm_cycle:trial_execute(C,?A,P,R,D,Guard).

limits_test() -> fixture(fun(C,P) ->
    L=limits(),
    lists:foreach(fun(S) ->
        Options=L#{hold_seconds=>S},
        {ok,#{hold:=Options,lifetime_ms:=Ms,buy:=Buy,sell:=Sell}}=prepare(C,P,Options),
        ?assertEqual(S*1000,Ms),
        ?assertEqual(<<"0.00429">>,maps:get(price,Buy)),
        ?assertEqual(<<"0.04599">>,maps:get(price,Sell)),
        ?assert(dec(maps:get(maximum_value_usdt,Buy))=<dec(1)),
        ?assert(dec(maps:get(maximum_value_usdt,Sell))=<dec(1))
    end,[61,900,3600]),
    Invalid=[L#{hold_seconds=>S}||S<-[0,60,3601,900.0,<<"900">>]]++
            [L#{K=>V}||K<-[max_buy_price,min_sell_price],V<-[0,1,0.01,<<"0">>,<<"-1">>,<<"bad">>]]++
            [maps:remove(K,L)||K<-maps:keys(L)]++
            [L#{max_buy_price=><<"0.00428">>},L#{min_sell_price=><<"0.046">>},
             L#{extra=>true},#{},undefined],
    lists:foreach(fun(Options)->?assertMatch({error,_},prepare(C,P,Options)) end,Invalid),
    ?assertMatch({error,_},prepare(C#{quote_lifetime_ms=>899999},P,L)),
    ?assertEqual([],?A:events())
end).

confirmation_scope_test() -> fixture(fun(C,P) ->
    L=limits(),{ok,R}=prepare(C,P,L),{ok,T}=damage_mm_trial:prepare(C,?A,P),
    D=decision(R),H=maps:get(confirmation,R),
    Refuse=fun(Preview,Decision) ->
        Guard=fun()->case events(place) of []->ok;_->error(operator_stop) end end,
        ?assertMatch({error,_},execute(C,P,Preview,Decision,Guard)),
        ?assertEqual([],?A:events())
    end,
    Refuse(R,{confirm_live_pair,H}),Refuse(T,decision(T)),
    Refuse(R,{confirm_live_hold,binary:copy(<<"0">>,64)}),
    Refuse(R#{lifetime_ms=>901000},D),
    Refuse(R#{hold=>L#{hold_seconds=>901},lifetime_ms=>901000},D),
    Refuse(R#{hold=>L#{max_buy_price=><<"0.00430">>}},D),
    Refuse(maps:remove(hold,R),D)
end).

fill_during_hold_test() -> fixture(fun(C,P) ->
    {ok,R}=prepare(C,P,limits()),
    Guard=fun() ->
        case events(place) of
            [I,_] ->
                O=?A:order(none,I),
                ?A:inject(O#{status=><<"FILLED">>,filled=>maps:get(quantity,O),remaining=>0});
            _ -> ok
        end
    end,
    ?assertMatch({error,#{cleanup:=confirmed}},execute(C,P,R,decision(R),Guard)),
    [Buy,Sell]=events(place),?assertEqual([Sell],events(cancel)),
    ?assertMatch(#{status:= <<"FILLED">>},?A:order(none,Buy)),
    ?assertMatch(#{status:= <<"CANCELED">>},?A:order(none,Sell))
end).

await(_,0) -> error({hold_worker_timeout,?A:events()});
await(Check,N) ->
    case Check() of true -> ok; false -> timer:sleep(10),await(Check,N-1) end.

worker_holds_once_test_() -> {timeout,15,fun()->fixture(fun(C,P) ->
    {ok,W}=gen_server:start_link(damage_mm,{?S,[{adapter,?A}]},[]),
    try
        lists:foreach(fun(Round) ->
            await(fun()->case gen_server:call(W,status) of
                #{state:=paused,busy:=false,enabled:=false}->true; _->false end end,300),
            {ok,R}=prepare(C,P,limits()),
            Req={live_pair,R,decision(R)},
            ?assertMatch({ok,_},gen_server:call(W,Req)),
            await(fun()->case gen_server:call(W,live_status) of
                #{trial_running:=true,trial_open:=true,pair_verified_ms:=T} when is_integer(T)->true;
                _->false end end,300),
            ?assertMatch({error,_},gen_server:call(W,Req)),
            gen_server:cast(W,rebalance),
            ?assertEqual(2,length(?A:active(none,?S))),
            ok=gen_server:call(W,live_stop),
            await(fun()->case gen_server:call(W,live_status) of
                #{trial_running:=false,trial_open:=false,last_trial_result:={_,#{cleanup:=confirmed}}}->true;
                _->false end end,300),
            ?assertEqual(2*Round,length(events(place))),
            ?assertEqual(lists:sort(events(place)),lists:sort(events(cancel))),
            Before=?A:events(),
            ?assertMatch({error,_},execute(C,P,R,decision(R),fun()->self()!stop_pair,ok end)),
            ?assertEqual(Before,?A:events())
        end,[1,2])
    after gen_server:stop(W) end
end) end}.

legacy_receipt_depth_test() ->
    %% An existing journal has no new sample or expiry fields. Canceled
    %% quantities describe historical orders only, never current inventory.
    B=#{price=>dec("0.00429"),quantity=>dec("232.17"),filled=>0,side=><<"BUY">>,
        status=><<"CANCELED">>,remaining=>0},
    A=B#{price=>dec("0.04599"),quantity=>dec(20),side=><<"SELL">>},
    J=#{pair_verified_ms=>1797572153996,trial_orders=>#{<<"1">>=>B,<<"2">>=>A}},
    ?assertMatch(#{trial_open:=false,cancel_due_ms:=undefined,last_public_visible:=undefined,
        verified_mid_band:=#{center:= <<"0.02514">>,spread_bps_ceiling:=16588,
                             bid_usdt:= <<"0">>,ask_usdt:= <<"0">>}},damage_mm_trial:status(J)),
    ?assertMatch(#{verified_mid_band:=undefined},
                 damage_mm_trial:status(maps:remove(pair_verified_ms,J))),
    Narrow=J#{trial_orders=>#{<<"1">>=>B#{price=>dec("0.025")},
                              <<"2">>=>A#{price=>dec("0.0252")}}},
    ?assertMatch(#{verified_mid_band:=#{bid_usdt:= <<"5.80425">>,ask_usdt:= <<"0.504">>}},
                 damage_mm_trial:status(Narrow)).

worker_restart_hold_test_() -> {timeout,12,fun()->fixture(fun(C,P) ->
    {ok,R}=prepare(C,P,limits()),
    #{planned_mid_band:=Depth}=R,
    ?assertMatch(#{bid_usdt:= <<"0">>,ask_usdt:= <<"0">>},Depth),
    New=fun() ->
        {ok,X}=gen_server:start_link(damage_mm,{?S,[{adapter,?A}]},[]),
        await(fun()->case gen_server:call(X,status) of
            #{state:=paused,busy:=false}->true; _->false end end,300),X
    end,
    W=New(),
    try
        ?assertEqual({error,explicit_confirmation_required},
            gen_server:call(W,{live_pair,R,{confirm_live_pair,maps:get(confirmation,R)}})),
        ?assertMatch({ok,_},gen_server:call(W,{live_pair,R,decision(R)})),
        await(fun()->maps:get(trial_phase,gen_server:call(W,live_status))=:=monitoring end,300),
        #{trial_started_ms:=T,cancel_due_ms:=End,last_public_visible:=false,
          verified_mid_band:=Depth}=gen_server:call(W,live_status),
        ?assertEqual(900000,End-T),
        ?assertError(live_pair_cleanup_pending,damage_mm_funding:transition(?S,C,C#{enabled=>true}))
    after gen_server:stop(W) end,
    W2=New(),
    try
        ?assertMatch(#{trial_phase:=closed,trial_open:=false,verified_mid_band:=Depth},
                     gen_server:call(W2,live_status)),
        ?assertEqual(2,length(events(place))),
        ?assertEqual(lists:sort(events(place)),lists:sort(events(cancel)))
    after gen_server:stop(W2) end
end) end}.
