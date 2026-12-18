%% Apache-2.0. Real unregistered worker, isolated disk and fake exchange.
-module(damage_mm_trial_worker_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1]).
-define(A,damage_mm_fake_exchange).
-define(S,<<"DAMAGEUSDT">>).

market(Delay) ->
    M=?A:fixture_market(),B=dec("0.00428"),A=dec("0.046"),
    M#{bid=>B,ask=>A,bids=>[{B,dec(10000)}],asks=>[{A,dec(10000)}],
       rules=>(maps:get(rules,M))#{fee=>dec("0.002")},delay=>Delay}.

fixture(F) ->
    Dir=filename:join("/tmp","mm-trial-worker-"++
          binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Dir),ok=file:change_mode(Dir,8#700),
    Old=application:get_env(damage,mm_state_dir),
    try
        ok=application:set_env(damage,mm_state_dir,Dir),
        {ok,C}=damage_mm_config:validate(#{enabled=>false,expected_uid=><<"42">>,
            levels=>2,fee_buffer_bps=>20,max_spread_bps=>20000,max_order_usdt=><<"1">>,
            buy_budget_usdt=><<"2">>,sell_budget_base=><<"20">>,reserve_usdt=><<"0.25">>}),
        ok=damage_mm_config:save(?S,C),
        {ok,_}=?A:start_link(),
        try
            ok=?A:set(market,market(0)),ok=?A:set(base,dec("773798.4")),
            ok=?A:set(quote,dec("21.54102177240268")),
            Path=damage_mm_disk:path(?S,journal),
            {ok,#{confirmation:=H}=R}=damage_mm_trial:prepare(C,?A,Path),
            ?assertEqual([],?A:events()),
            F({live_pair,R,{confirm_live_pair,H}}),
            ?assertEqual(C,damage_mm_config:load(?S)),
            ?assertEqual(#{},maps:get(orders,damage_mm_cycle:journal(Path,C)))
        after ?A:stop() end
    after
        case Old of undefined->application:unset_env(damage,mm_state_dir);
                    {ok,V}->application:set_env(damage,mm_state_dir,V) end,
        file:del_dir_r(Dir)
    end.

worker(F) ->
    {ok,P}=gen_server:start_link(damage_mm,{?S,[{adapter,?A}]},[]),
    try
        %% Wait for the initial zero-delay reconciliation, including on restart.
        await(fun() ->
            case gen_server:call(P,status) of
                #{state:=paused,enabled:=false,busy:=false}->true;
                _->false
            end
        end),
        F(P)
    after gen_server:stop(P) end.

await(Check) -> await(Check,erlang:monotonic_time(millisecond)+4000).
await(Check,Deadline) ->
    case Check() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond)<Deadline of
                true -> timer:sleep(10),await(Check,Deadline);
                false -> error({trial_worker_timeout,?A:events()})
            end
    end.

events(K) -> [I||{Type,I}<-?A:events(),Type=:=K].
status(P) -> gen_server:call(P,live_status).
start(P,Request) ->
    ?assertMatch({ok,#{state:=checking_live_pair}},gen_server:call(P,Request)).
wait_pair(P) ->
    await(fun()->case status(P) of
        #{trial_running:=true,trial_open:=true,trial_orders:=[_,_]}->true;
        _->false
    end end),
    #{trial_orders:=Orders}=status(P),
    ?assertEqual([<<"BUY">>,<<"SELL">>],lists:sort([maps:get(side,O)||O<-Orders])),
    ?assert(lists:all(fun(O)->is_binary(maps:get(price,O)) end,Orders)),
    ?assertEqual(2,length(events(place))).
wait_done(P,Cleanup) ->
    await(fun()->case status(P) of
        #{trial_running:=false,last_trial_result:={K,#{cleanup:=Cleanup}}}
          when K=:=ok;K=:=error -> true;
        _ -> false
    end end),
    case Cleanup of
        confirmed ->
            %% A closed trial can retain formatted terminal receipts.
            ?assertMatch(#{trial_open:=false,trial_orders:=_},status(P)),
            ?assertEqual([],?A:active(none,?S));
        pending -> ok
    end.

one_pair_stop_test_() -> {timeout,12,fun()->fixture(fun(Request)->
    worker(fun(P)->
        start(P,Request),wait_pair(P),
        ?assertMatch({error,_},gen_server:call(P,Request)),
        gen_server:cast(P,rebalance),
        ?assertMatch(#{trial_running:=true},status(P)),
        ok=gen_server:call(P,live_stop),wait_done(P,confirmed),
        ?assertEqual(2,length(events(place))),
        ?assertEqual(lists:sort(events(place)),lists:sort(events(cancel))),
        ?assertMatch(#{enabled:=false},gen_server:call(P,status))
    end),
    Before=?A:events(),
    worker(fun(P)->
        gen_server:cast(P,rebalance),
        ?assertMatch(#{trial_running:=false,trial_open:=false},status(P)),
        ?assertEqual(Before,?A:events())
    end)
end) end}.

stop_between_legs_test_() -> {timeout,12,fun()->fixture(fun(Request)->
    %% The next fresh market read is deliberately slow. The worker must
    %% handle a stop request while the linked exchange task is in that read.
    ok=?A:set(market,market(250)),
    worker(fun(P)->
        start(P,Request),
        await(fun()->length(events(place))=:=1 end),
        ok=gen_server:call(P,live_stop),wait_done(P,confirmed),
        [Id]=events(place),?assertEqual([Id],events(cancel))
    end)
end) end}.

restart_during_hold_test_() -> {timeout,12,fun()->fixture(fun(Request)->
    %% Simulate a worker exiting with its GTC pair resting at the venue.
    worker(fun(P)->start(P,Request),wait_pair(P) end),
    worker(fun(P)->
        ?assertMatch(#{trial_running:=false,trial_open:=false},status(P)),
        ?assertEqual([],?A:active(none,?S)),
        ?assertEqual(2,length(events(place))),
        ?assertEqual(lists:sort(events(place)),lists:sort(events(cancel)))
    end)
end) end}.

unconfirmed_cancel_restart_test_() -> {timeout,12,fun()->fixture(fun(Request)->
    ok=?A:set(cancel_mode,timeout),
    worker(fun(P)->
        start(P,Request),wait_pair(P),ok=gen_server:call(P,live_stop),
        wait_done(P,pending),
        ?assertEqual(2,length(?A:active(none,?S)))
    end),
    ok=?A:set(cancel_mode,normal),
    worker(fun(_)->
        ?assertEqual([],?A:active(none,?S)),
        ?assertEqual(2,length(events(place)))
    end)
end) end}.

rejected_first_leg_test_() -> {timeout,12,fun()->fixture(fun(Request)->
    ok=?A:set(mode,reject),
    worker(fun(P)->
        start(P,Request),wait_done(P,confirmed),
        ?assertMatch(#{last_trial_result:={error,_}},status(P)),
        ?assertEqual(1,length(events(place))),
        ?assertEqual([],events(cancel))
    end)
end) end}.
