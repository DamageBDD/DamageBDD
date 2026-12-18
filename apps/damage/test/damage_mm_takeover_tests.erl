-module(damage_mm_takeover_tests).
-include_lib("eunit/include/eunit.hrl").
-export([inspect_venue_order/2,order/2]).
-export([credentials/0,snapshot/1,active/2,lookup/2,cancel/2]).
-import(damage_mm_math,[dec/1]).
-define(S,<<"DAMAGEUSDT">>).
-define(B,<<"DAMAGE">>).
-define(U,<<"USDT">>).

credentials()->fake.
snapshot(fake)->#{uid=>get(uid),balances=>get(balances)}.
active(fake,?S)->[O||O<-get(orders),damage_mm_plan:open(O)].
lookup(fake,O)->
    X=inspect_venue_order(fake,maps:get(order_id,O)),
    case {get(mode),maps:get(status,X)} of
        {slow,<<"CANCELED">>} -> put(mode,ok),unknown;
        _ -> damage_mm_coinstore:bind_order(O,X)
    end.
inspect_venue_order(fake,Id)->
    X=hd([Row||Row<-get(orders),maps:get(order_id,Row)=:=Id]),
    case {get(mode),maps:get(status,X)} of
        {pre_cancel_mismatch,<<"SUBMITTED">>} -> X#{client_id=><<"29964">>};
        {uuid_echo,<<"CANCELED">>} ->
            Echo=maps:get(Id,get(echoes)),
            X#{client_id=>Echo,remaining=>maps:get(quantity,X)};
        {major_echo,<<"CANCELED">>} ->
            <<Prefix:20/binary,"major">>=maps:get(client_id,X),
            X#{client_id=>integer_to_binary(binary_to_integer(Prefix)),remaining=>maps:get(quantity,X)};
        {{custom,Patch},<<"CANCELED">>} ->
            maps:merge(X#{client_id=><<"4125242499000757546">>,remaining=>maps:get(quantity,X)},Patch);
        {changed,<<"CANCELED">>} -> X#{client_id=><<"changed-echo">>};
        {filled,<<"CANCELED">>} -> X#{client_id=><<"changed-echo">>,filled=>1};
        _ -> X
    end.
order(fake,_)->
    case get(by_client) of undefined->unknown; Value->Value end.
cancel(fake,O)->
    put(calls,get(calls)+1),
    case get(mode) of
        timeout -> error(timeout);
        _ ->
            put(orders,[case X=:=O of true->X#{status=><<"CANCELED">>,remaining=>0};
                                       false->X end||X<-get(orders)]),
            Q=maps:get(remaining,O),
            {Cur,Amount}=case maps:get(side,O) of
                <<"SELL">>->{?B,Q};
                _->{?U,damage_mm_math:mul(Q,maps:get(price,O))}
            end,
            Bs=get(balances),#{available:=V,frozen:=F}=maps:get(Cur,Bs),
            case get(mode) of
                lag -> ok;
                _ -> put(balances,Bs#{Cur=>#{available=>V+Amount,frozen=>F-Amount}})
            end,ok
    end.
order(N,Side,P,Q)->
    Id=integer_to_binary(N),
    Client=case N=<40 of true-> <<Id/binary,"major">>;false->Id end,
    #{client_id=>Client,order_id=>Id,side=>Side,symbol=>?S,
      price=>dec(P),quantity=>dec(Q),remaining=>dec(Q),filled=>0,status=><<"SUBMITTED">>}.
fixture(F) ->
    Old=application:get_env(damage,mm_state_dir),
    Dir=filename:join("/tmp","takeover-"++binary_to_list(damage_mm_math:hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Dir),application:set_env(damage,mm_state_dir,Dir),
    try
        C=(damage_mm_config:defaults())#{expected_uid=><<"42">>},
        ok=damage_mm_config:save(?S,C),put(uid,<<"42">>),put(calls,0),put(mode,ok),erase(by_client),
        put(balances,#{?B=>#{available=>dec("750150.5"),frozen=>dec("23647.9")},
                       ?U=>#{available=>dec("2.76988327240268"),frozen=>dec("18.7711385")}}),
        %% Aggregate of 40 major orders reconstructed with synthetic prices and sizes.
        put(orders,[order(N,<<"SELL">>,"0.046",500)||N<-lists:seq(1,39)]++
          [order(40,<<"SELL">>,"0.046","1307.59"),
           order(41,<<"SELL">>,"0.0491","2036.65"),order(42,<<"SELL">>,"0.0491","203.66"),
           order(43,<<"SELL">>,"0.0491",100),order(44,<<"SELL">>,"0.08165",500),
           order(45,<<"BUY">>,"0.00347","4595.71"),order(46,<<"BUY">>,"0.00347","406.92"),
           order(47,<<"BUY">>,"0.00347","406.92")]),
        F(C)
    after
        file:del_dir_r(Dir),
        case Old of undefined->application:unset_env(damage,mm_state_dir);
            {ok,V}->application:set_env(damage,mm_state_dir,V) end
    end.
run(C,Action)->damage_mm_takeover:run(Action,C,?MODULE).
confirm(C,P)->run(C,{execute,P,{confirm_cancel,maps:get(confirmation,P)}}).
full_test()->fixture(fun(C)->
    ?assertMatch({ok,#{count:=47,groups:=#{major:=#{count:=40},other:=#{count:=7}}}},run(C,inventory)),
    {ok,P}=run(C,{preview,major}),
    ?assertMatch(#{estimated_release:=#{?B:= <<"20807.59">>,?U:= <<"0">>}},P),
    ?assertEqual(0,get(calls)),
    ?assertMatch({ok,#{inventory:=#{count:=7}}},confirm(C,P)),
    ?assertEqual(40,get(calls)),
    ?assertMatch({error,preview_changed},confirm(C,P)),
    {ok,P2}=run(C,{preview,all_external}),
    ?assertMatch({ok,#{inventory:=#{count:=0,balances:=#{
      ?B:=#{available:= <<"773798.4">>},?U:=#{available:= <<"21.54102177240268">>}}}}},confirm(C,P2)),
    ?assertEqual(47,get(calls)),
    ?assertEqual(47,length(filelib:wildcard(filename:join(damage_mm_disk:root(),"*.receipt"))))
end).
guards_test()->fixture(fun(C)->
    {ok,P}=run(C,{preview,{ids,[<<"45">>]}}),
    ?assertMatch({error,explicit_confirmation_required},run(C,{execute,P,yes})),
    ?assertMatch({error,preview_expired},confirm(C,P#{issued_ms=>0})),
    ?assertMatch({error,preview_changed},confirm(C,P#{count=>99})),
    ?assertMatch({error,pause_required},confirm(C#{enabled=>true},P)),
    put(uid,<<"777">>),?assertMatch({error,exchange_account_identity_changed},confirm(C,P)),
    put(uid,<<"42">>),put(orders,tl(get(orders))),
    ?assertMatch({error,preview_changed},confirm(C,P)),
    ?assertEqual(0,get(calls))
end).
timeout_test()->fixture(fun(C)->
    {ok,P}=run(C,{preview,major}),put(mode,timeout),
    ?assertMatch({error,#{reason:=terminal_confirmation_required}},confirm(C,P)),
    ?assertError(external_cleanup_pending,damage_mm_takeover:ensure_clear(?S)),
    ?assertMatch({error,external_cleanup_pending},confirm(C,P)),
    ?assertMatch({error,terminal_confirmation_required},run(C,reconcile)),
    ?assertEqual(1,get(calls)),
    ?assertMatch({ok,#{pending_id:=Id}} when is_binary(Id),run(C,status)),
    #{order:=Pending}=damage_mm_disk:read(damage_mm_disk:path(?S,takeover_pending),none),
    %% Simulate a delayed exchange confirmation outside the cleanup worker.
    put(mode,ok),cancel(fake,Pending),
    ?assertMatch({ok,#{count:=46}},run(C,reconcile)),
    ?assertEqual(2,get(calls)),
    ?assertEqual(ok,damage_mm_takeover:ensure_clear(?S))
end).
mismatch_test()->fixture(fun(C)->
    {ok,P}=run(C,{preview,major}),put(mode,lag),
    ?assertMatch({error,#{reason:=terminal_confirmed_review_balance_or_order_change}},confirm(C,P)),
    ?assertEqual(1,get(calls))
end).

echo_test()->fixture(fun(C)->
    {ok,P}=run(C,{preview,major}),put(mode,changed),
    ?assertMatch({error,#{reason:=order_lookup_identity_mismatch}},confirm(C,P)),
    {ok,R}=run(C,review_pending),
    #{blockers:=[],order_id:=Id,confirmation:=Hash}=R,
    ?assertEqual({error,review_changed},run(C,{resolve_pending,R,Id,<<"wrong">>})),
    ?assertEqual({error,review_changed},run(C,{resolve_pending,R,<<"wrong">>,Hash})),
    put(mode,filled),
    {ok,R2}=run(C,review_pending),
    ?assertEqual({error,conflicting_cancellation_evidence},
        run(C,{resolve_pending,R2,Id,maps:get(confirmation,R2)})),
    put(mode,changed),
    ?assertMatch({ok,#{inventory:=#{count:=46},enabled:=false}},run(C,{resolve_pending,R,Id,Hash})),
    ?assertEqual({error,no_pending_cleanup},run(C,review_pending)),
    ?assertEqual(1,get(calls))
end).
poll_test()->fixture(fun(C)->
    {ok,P}=run(C,{preview,{ids,[<<"1">>,<<"2">>]}}),put(mode,slow),
    ?assertMatch({ok,#{inventory:=#{count:=45}}},confirm(C,P)),
    ?assertEqual(2,get(calls))
end).

observed() ->
    [_,Second|Tail]=get(orders),
    O=(order(1,<<"SELL">>,"0.05223","590.05"))#{
        client_id=><<"04125242499000757546major">>,order_id=><<"1883619928858445">>},
    put(orders,[O,Second#{quantity=>dec("409.95"),remaining=>dec("409.95"),
        client_id=><<"04125242509728361675major">>}|Tail]), O.

legacy_pending_test()->fixture(fun(C)->
    O=observed(),put(mode,changed),
    {ok,P}=run(C,{preview,major}),
    ?assertMatch({error,#{reason:=order_lookup_identity_mismatch}},confirm(C,P)),
    put(mode,major_echo),
    ?assertMatch({ok,#{blockers:=[],venue:=#{client_id:= <<"4125242499000757546">>,
                  remaining:= <<"590.05">>}}},run(C,review_pending)),
    ?assertError(order_lookup_identity_mismatch,lookup(fake,O)),
    ?assertMatch({ok,#{count:=46,groups:=#{major:=#{count:=39}},
        balances:=#{?B:=#{available:= <<"750740.55">>,frozen:= <<"23057.85">>}}}},run(C,reconcile)),
    ?assertEqual(1,get(calls)),?assertEqual({ok,no_pending_cleanup},run(C,reconcile))
end).
continuation_test()->fixture(fun(C)->
    O=observed(),put(mode,major_echo),
    {ok,P}=run(C,{preview,{ids,[maps:get(order_id,O),<<"2">>]}}),
    ?assertMatch({ok,#{inventory:=#{count:=45}}},confirm(C,P)),
    ?assertEqual(2,get(calls))
end).
echo_conflicts_test()->fixture(fun(C)->
    observed(),put(mode,changed),
    {ok,P}=run(C,{preview,major}),
    ?assertMatch({error,_},confirm(C,P)),
    lists:foreach(fun(Patch)->
        put(mode,{custom,Patch}),
        ?assertMatch({error,_},run(C,reconcile)),
        ?assertError(external_cleanup_pending,damage_mm_takeover:ensure_clear(?S))
    end,[#{filled=>1},#{remaining=>dec(1)},#{price=>dec(1)},#{quantity=>dec(1)},
         #{client_id=><<"4125242499000757547">>},#{order_id=><<"999">>},
         #{status=><<"PARTIAL_FILLED">>},#{side=><<"BUY">>}]),
    put(mode,major_echo),Bs=get(balances),
    put(balances,Bs#{?U=>#{available=>0,frozen=>0}}),
    ?assertMatch({error,conflicting_cancellation_evidence},run(C,reconcile)),
    put(balances,Bs),[First,_|Tail]=get(orders),put(orders,[First|Tail]),
    ?assertMatch({error,conflicting_cancellation_evidence},run(C,reconcile)),
    ?assertEqual(1,get(calls))
end).

%% Synthetic IDs preserve the observed prefixes. Only the first numeric echo
%% was observed on the venue. The other six are hypothetical
%% exchange responses for the supplied open orders, including a shared "9".
uuid_book() ->
    Rows=[
        {<<"1000000000029097">>,<<"29964caaaaaa4aaa8aaaaaaaaaaaaaa4">>,<<"BUY">>,"0.00347","4595.71",<<"29964">>},
        {<<"1000000000029682">>,<<"7978486daaaa4aaa8aaaaaaaaaaaaaa3">>,<<"SELL">>,"0.0491","100",<<"7978486">>},
        {<<"1000000000003656">>,<<"9caaaaaaaaaa4aaa8aaaaaaaaaaaaaa3">>,<<"BUY">>,"0.00347","406.92",<<"9">>},
        {<<"1000000000079770">>,<<"9eaaaaaaaaaa4aaa8aaaaaaaaaaaaaa7">>,<<"SELL">>,"0.0491","2036.65",<<"9">>},
        {<<"1000000000075468">>,<<"caaaaaaaaaaa4aaa8aaaaaaaaaaaaaad">>,<<"BUY">>,"0.00347","406.92",<<"0">>},
        {<<"1000000000059263">>,<<"caaaaaaaaaaa4aaa8aaaaaaaaaaaaaa5">>,<<"SELL">>,"0.0491","203.66",<<"0">>},
        {<<"1000000000018443">>,<<"daaaaaaaaaaa4aaa8aaaaaaaaaaaaaa7">>,<<"SELL">>,"0.08165","500",<<"0">>}],
    Os=[(order(51,Side,P,Q))#{order_id=>Id,client_id=>Client}
        ||{Id,Client,Side,P,Q,_}<-Rows],
    put(orders,Os),
    put(echoes,maps:from_list([{Id,E}||{Id,_,_,_,_,E}<-Rows])),
    put(balances,#{?B=>#{available=>dec("770958.09"),frozen=>dec("2840.31")},
                   ?U=>#{available=>dec("2.76988327240268"),frozen=>dec("18.7711385")}}),
    Os.

uuid_pending(C,Rows) ->
    put(orders,Rows),
    [O|_]=Rows,
    %% Reproduce a pending file previously left by strict post-cancel binding.
    put(mode,changed),
    {ok,P}=run(C,{preview,{ids,[maps:get(order_id,O)]}}),
    ?assertMatch({error,#{reason:=order_lookup_identity_mismatch,confirmed:=[]}},confirm(C,P)),
    ?assertEqual(1,get(calls)),
    put(mode,uuid_echo),O.

uuid_recovery_and_remaining_test()->fixture(fun(C)->
    O=uuid_pending(C,uuid_book()),
    ?assertError(order_lookup_identity_mismatch,lookup(fake,O)),
    ?assertMatch({ok,#{blockers:=[],client_lookup:=not_found,
        venue:=#{client_id:= <<"29964">>,remaining:= <<"4595.71">>,filled:= <<"0">>}}},run(C,review_pending)),
    ?assertMatch({ok,#{count:=6,balances:=#{
        ?U:=#{available:= <<"18.71699697240268">>,frozen:= <<"2.8240248">>,matches_frozen:=true},
        ?B:=#{available:= <<"770958.09">>,frozen:= <<"2840.31">>,matches_frozen:=true}}}},
        run(C,reconcile)),
    ?assertMatch({ok,#{pending_id:=none,enabled:=false}},run(C,status)),
    ?assertEqual({ok,no_pending_cleanup},run(C,reconcile)),
    ?assertEqual(1,get(calls)),
    [Receipt]=filelib:wildcard(filename:join(damage_mm_disk:root(),"*.receipt")),
    ?assertMatch(#{order:=O,terminal:=#{client_id:= <<"29964">>},matched:=true,
        uuid_echo_review:=#{blockers:=[]}},damage_mm_disk:read(Receipt,none)),
    {ok,P}=run(C,{preview,all_external}),
    ?assertMatch(#{count:=6,estimated_release:=#{?U:= <<"2.8240248">>,?B:= <<"2840.31">>}},P),
    ?assertMatch({ok,#{inventory:=#{count:=0,balances:=#{
        ?U:=#{available:= <<"21.54102177240268">>,frozen:= <<"0">>},
        ?B:=#{available:= <<"773798.4">>,frozen:= <<"0">>}}}}},confirm(C,P)),
    ?assertEqual(7,get(calls))
end).

uuid_mismatches_test()->fixture(fun(C)->
    O=uuid_pending(C,uuid_book()),
    Pending=damage_mm_disk:path(?S,takeover_pending),
    {ok,Original}=file:read_file(Pending),
    lists:foreach(fun(Patch)->
        put(mode,{custom,maps:merge(#{client_id=><<"29964">>},Patch)}),
        ?assertMatch({error,_},run(C,reconcile)),
        ?assertEqual({ok,Original},file:read_file(Pending))
    end,[#{client_id=><<"2996">>},#{client_id=><<"029964">>},#{client_id=><<"299644">>},
         #{client_id=><<"29965">>},#{client_id=><<"29964x">>},#{order_id=><<"9">>},
         #{filled=>1,remaining=>0},#{remaining=>1},#{status=><<"FILLED">>},
         #{status=><<"SUBMITTED">>},#{quantity=>dec(100)},#{price=>dec(1)},
         #{symbol=><<"BTCUSDT">>},#{side=><<"SELL">>}]),
    put(mode,uuid_echo),
    put(by_client,O#{status=><<"CANCELED">>,order_id=><<"1234">>}),
    ?assertMatch({error,conflicting_cancellation_evidence},run(C,reconcile)),
    erase(by_client),Bs=get(balances),U=maps:get(?U,Bs),
    put(balances,Bs#{?U=>U#{available=>maps:get(available,U)-1}}),
    ?assertMatch({error,conflicting_cancellation_evidence},run(C,reconcile)),
    put(balances,Bs),put(uid,<<"11">>),
    ?assertEqual({error,exchange_account_identity_changed},run(C,reconcile)),
    put(uid,<<"42">>),put(orders,lists:droplast(get(orders))),
    ?assertMatch({error,conflicting_cancellation_evidence},run(C,reconcile)),
    ?assertEqual({ok,Original},file:read_file(Pending)),
    ?assertEqual(1,get(calls))
end).

uuid_collision_test()->fixture(fun(C)->
    [O,X|Tail]=uuid_book(),
    uuid_pending(C,[O,X#{client_id=><<"29964">>}|Tail]),
    ?assertMatch({ok,#{blockers:=[no_active_collision]}},run(C,review_pending)),
    ?assertMatch({error,conflicting_cancellation_evidence},run(C,reconcile)),
    ?assertError(external_cleanup_pending,damage_mm_takeover:ensure_clear(?S))
end).

uuid_malformed_test_()->
    [?_test(fixture(fun(C)->
        [O|Tail]=uuid_book(),
        uuid_pending(C,[O#{client_id=>Bad}|Tail]),
        ?assertMatch({error,order_lookup_identity_mismatch},run(C,reconcile)),
        ?assertError(external_cleanup_pending,damage_mm_takeover:ensure_clear(?S))
    end))||Bad<-[<<"29964c">>,<<"29964caaaaaa5aaa8aaaaaaaaaaaaaa4">>,
                 <<"29964caaaaaa4aaa7aaaaaaaaaaaaaa4">>,<<"29964caaaaaa4aaa8aaaaaaaaaaaaaag">>]].

uuid_before_cancel_test()->fixture(fun(C)->
    [O|_]=uuid_book(),
    {ok,P}=run(C,{preview,{ids,[maps:get(order_id,O)]}}),
    put(mode,pre_cancel_mismatch),
    ?assertMatch({error,#{reason:=order_lookup_identity_mismatch}},confirm(C,P)),
    ?assertEqual(0,get(calls)),
    ?assertEqual(ok,damage_mm_takeover:ensure_clear(?S))
end).

%% Recreate the stopped SELL after the preceding orders left the book.
%% Synthetic identifiers preserve the observed 9e5e16 prefix.
exponent_rows(Client) ->
    [_,_,_,Sell|Rest]=uuid_book(),
    Id=maps:get(order_id,Sell),
    put(echoes,(get(echoes))#{Id=><<"900000">>}),
    put(balances,#{?B=>#{available=>dec("771058.09"),frozen=>dec("2740.31")},
                   ?U=>#{available=>dec("20.12900937240268"),frozen=>dec("1.4120124")}}),
    [Sell#{client_id=>Client}|Rest].

exponent_pending_sell_test()->fixture(fun(C)->
    O=uuid_pending(C,exponent_rows(<<"9e5e16aaaaaa4aaa8aaaaaaaaaaaaaa7">>)),
    ?assertError(order_lookup_identity_mismatch,lookup(fake,O)),
    ?assertMatch({ok,#{blockers:=[],client_lookup:=not_found,
        venue:=#{client_id:= <<"900000">>,side:= <<"SELL">>,price:= <<"0.0491">>,
                 status:= <<"CANCELED">>,filled:= <<"0">>,remaining:= <<"2036.65">>}}},
        run(C,review_pending)),
    ?assertMatch({ok,#{count:=3,balances:=#{
        ?B:=#{available:= <<"773094.74">>,frozen:= <<"703.66">>,matches_frozen:=true},
        ?U:=#{available:= <<"20.12900937240268">>,frozen:= <<"1.4120124">>,matches_frozen:=true}}}},
        run(C,reconcile)),
    ?assertEqual(1,get(calls)),
    ?assertEqual({ok,no_pending_cleanup},run(C,reconcile)),
    [Receipt]=filelib:wildcard(filename:join(damage_mm_disk:root(),"*.receipt")),
    ?assertMatch(#{order:=O,terminal:=#{client_id:= <<"900000">>},matched:=true},
        damage_mm_disk:read(Receipt,none)),
    ?assertMatch({ok,#{enabled:=false,pending_id:=none}},run(C,status)),
    ?assertMatch({ok,#{count:=3,estimated_release:=#{?B:= <<"703.66">>,?U:= <<"1.4120124">>}}},
                 run(C,{preview,all_external})),
    ?assertEqual(1,get(calls))
end).

exponent_conflicts_test()->fixture(fun(C)->
    uuid_pending(C,exponent_rows(<<"9e5e16aaaaaa4aaa8aaaaaaaaaaaaaa7">>)),
    Pending=damage_mm_disk:path(?S,takeover_pending),
    {ok,Original}=file:read_file(Pending),
    lists:foreach(fun(Patch)->
        put(mode,{custom,maps:merge(#{client_id=><<"900000">>},Patch)}),
        ?assertMatch({error,_},run(C,reconcile)),
        ?assertEqual({ok,Original},file:read_file(Pending))
    end,[#{client_id=><<"9">>},#{client_id=><<"90000">>},#{client_id=><<"0900000">>},
         #{client_id=><<"9000000">>},#{client_id=><<"9e5">>},#{order_id=><<"99">>},
         #{filled=>1,remaining=>0},#{remaining=>1},#{price=>dec(1)}]),
    ?assertEqual(1,get(calls))
end).

exponent_bounds_test_()->
    [?_test(fixture(fun(C)->
        uuid_pending(C,exponent_rows(Client)),
        put(mode,{custom,#{client_id=>Echo}}),
        ?assertMatch({error,order_lookup_identity_mismatch},run(C,reconcile)),
        ?assertError(external_cleanup_pending,damage_mm_takeover:ensure_clear(?S)),
        ?assertEqual(1,get(calls))
    end))||{Client,Echo}<-[
         {<<"9e50aaaaaaaa4aaa8aaaaaaaaaaaaaa7">>,<<"900000">>},
         {<<"9e99999999994aaa8aaaaaaaaaaaaaa7">>,<<"9">>},
         {<<"9e15aaaaaaaa4aaa8aaaaaaaaaaaaaa7">>,<<"9000000000000000">>},
         {<<"0e5e16aaaaaa4aaa8aaaaaaaaaaaaaa7">>,<<"900000">>}]].
