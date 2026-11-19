%% Apache-2.0. Offline regression for Coinstore's observed clOrdId="0" echo.
%% The first fixture reproduces the supplied probe. Other cases are synthetic.
%% No secrets, HTTP, real exchange orders, or production journals are used.
-module(damage_mm_client_id_tests).
-include_lib("eunit/include/eunit.hrl").
-import(damage_mm_math,[dec/1,fmt/1]).
-export([credentials/0,snapshot/1,market/2,active/2,lookup/2,place/2,cancel/2]).

probe_fixture_test() ->
    O=damage_mm_coinstore:lookup_with(probe_intent(),fun
        (ordId,<<"1881928021051210">>) -> [probe_reply()];
        (_,_) -> error(unexpected_fallback)
    end),
    ?assertEqual(client(),maps:get(client_id,O)),
    ?assertEqual(<<"0">>,maps:get(exchange_client_id,O)),
    ?assertEqual(order_id,maps:get(identity_match,O)),
    ?assertEqual(<<"CANCELED">>,maps:get(status,O)),
    ?assertEqual(dec(20),maps:get(remaining,O)),
    ?assertEqual(0,maps:get(filled,O)),
    ?assert(damage_mm_plan:terminal(O)).

zero_is_not_a_wildcard_test_() ->
    I=probe_intent(),
    Changes=[{order_id,<<"1881928021051211">>},{client_id,<<"another-client">>},
             {symbol,<<"BTCUSDT">>},{side,<<"BUY">>},
             {price,dec(<<"0.03089">>)},{quantity,dec(21)}],
    [?_assertError(order_lookup_identity_mismatch,
        damage_mm_coinstore:bind_order(I,(decoded_probe())#{K=>V})) || {K,V}<-Changes].

placeholder_requires_saved_id_test() ->
    ?assertError(order_lookup_identity_mismatch,
        damage_mm_coinstore:bind_order(maps:remove(order_id,probe_intent()),decoded_probe())).

placeholder_requires_all_contract_fields_test_() ->
    [?_assertError(order_lookup_identity_mismatch,
        damage_mm_coinstore:bind_order(maps:remove(K,probe_intent()),decoded_probe()))
        || K<-[symbol,side,price,quantity]].

placeholder_does_not_match_client_selector_test() ->
    ?assertError(order_lookup_identity_mismatch,
        damage_mm_coinstore:lookup_with(maps:remove(order_id,probe_intent()),
            fun(clOrdId,_) -> probe_reply() end)).

numeric_zero_echo_test() ->
    O=damage_mm_coinstore:lookup_with(probe_intent(),fun(ordId,_) ->
        (probe_reply())#{<<"clOrdId">>=>0}
    end),
    ?assertEqual(client(),maps:get(client_id,O)),
    ?assertEqual(<<"0">>,maps:get(exchange_client_id,O)).

other_empty_echoes_not_silently_accepted_test_() ->
    [?_assertException(error,_,damage_mm_coinstore:decode_order(
        (probe_reply())#{<<"clOrdId">>=>V})) || V<-[null,undefined,<<>>,false,42]].

normal_echo_restores_provenance_test() ->
    Bound=damage_mm_coinstore:bind_order(probe_intent(),decoded_probe()),
    Exact=(decoded_probe())#{client_id=>client()},
    Again=damage_mm_coinstore:bind_order(Bound,Exact),
    ?assertEqual(client(),maps:get(exchange_client_id,Again)),
    ?assertEqual(client_id,maps:get(identity_match,Again)).

binding_is_idempotent_test() ->
    I=probe_intent(),Bound=damage_mm_coinstore:bind_order(I,decoded_probe()),
    ?assertEqual(Bound,damage_mm_coinstore:bind_order(I,Bound)).

cancel_uses_saved_venue_id_test() ->
    ?assertEqual({<<"/api/trade/order/cancelBatch">>,
        #{symbol=>symbol(),orderIds=>[1881928021051210]}},
        damage_mm_coinstore:cancel_request(probe_intent())).

unacknowledged_cancel_keeps_original_client_id_test() ->
    ?assertEqual({<<"/api/trade/order/cancelBatchByClOrdId">>,
        #{symbol=>symbol(),clientOrderIds=>[client()]}},
        damage_mm_coinstore:cancel_request(maps:remove(order_id,probe_intent()))).

invalid_cancel_ids_fail_closed_test_() ->
    [?_assertError(invalid_exchange_identifier,
        damage_mm_coinstore:cancel_request((probe_intent())#{order_id=>Id}))
        || Id<-[0,<<"0">>,<<"000">>,<<>>,<<"other-order">>,null,-1,1.0]].

never_cancel_by_zero_client_id_test() ->
    ?assertError(order_lookup_identity_mismatch,damage_mm_coinstore:cancel_request(
        (maps:remove(order_id,probe_intent()))#{client_id=><<"0">>})).

cancel_body_signed_exactly_test() ->
    {Path,Body}=damage_mm_coinstore:cancel_request(probe_intent()),
    C=#{api_key=><<"fixture-key">>,api_secret=><<"fixture-secret">>},T=1700000000000,
    {Path,H,Wire}=damage_mm_coinstore:prepare_request(C,post,Path,Body,T),
    ?assertEqual(#{<<"symbol">>=>symbol(),<<"orderIds">>=>[1881928021051210]},
                 jsx:decode(Wire,[return_maps])),
    ?assertEqual(damage_mm_coinstore:sign(<<"fixture-secret">>,T,Wire),
                 proplists:get_value(<<"x-cs-sign">>,H)).

cycle_test_() ->
    {foreach,fun setup/0,fun cleanup/1,[
        fun(P)->?_test(canceled_fixture_clears_without_writes(P)) end,
        fun(P)->?_test(three_terminal_orders_clear_independently(P)) end,
        fun(P)->?_test(live_echo_preserves_keys_without_duplicate_posts(P)) end,
        fun(P)->?_test(active_id_deduplicates_external_depth(P)) end,
        fun(P)->?_test(fill_progress_and_regression(P)) end,
        fun(P)->?_test(unknown_never_releases(P)) end,
        fun(P)->?_test(unacknowledged_placeholder_stays_unowned(P)) end,
        fun(P)->?_test(real_conflict_never_cancels_or_releases(P)) end,
        fun(P)->?_test(economic_conflict_never_cancels_or_releases(P)) end,
        fun(P)->?_test(other_zero_echo_orders_are_untouched(P)) end,
        fun(P)->?_test(uid_mismatch_blocks_every_write(P)) end
    ]}.

setup() ->
    {ok,_}=application:ensure_all_started(crypto),
    {ok,_}=damage_mm_fake_exchange:start_link(),
    filename:join("/tmp","damage-mm-client-id-"++os:getpid()++"-"++
        integer_to_list(erlang:unique_integer([positive,monotonic]))++".journal").
cleanup(P) ->
    [erase({?MODULE,K})||K<-[mode,cancel_requests]],
    damage_mm_fake_exchange:stop(),file:delete(P),ok.

canceled_fixture_clears_without_writes(P) ->
    Old=probe_intent(), Closed=Old#{status=><<"CANCELED">>},
    seed(P,[Old]),ok=damage_mm_fake_exchange:inject(Closed),
    ?assertMatch({ok,#{state:=paused,active_orders:=0,cleanup:=confirmed,
                       last_submission:=not_recorded}},run(P,false)),
    ?assertEqual(#{},orders(P)),?assertEqual([],damage_mm_fake_exchange:events()),
    %% Re-reading the persisted journal represents the next process incarnation.
    ?assertMatch({ok,#{state:=paused,active_orders:=0,cleanup:=confirmed,
                       last_submission:=not_recorded}},run(P,false)),
    ?assertEqual([],damage_mm_fake_exchange:events()).

three_terminal_orders_clear_independently(P) ->
    Os=[(probe_intent())#{client_id=>damage_mm_plan:new_id(symbol()),
                         order_id=>integer_to_binary(1000+N)} || N<-lists:seq(1,3)],
    seed(P,Os),
    [ok=damage_mm_fake_exchange:inject(O#{status=><<"CANCELED">>})||O<-Os],
    ?assertMatch({ok,#{state:=paused}},run(P,false)),
    ?assertEqual(#{},orders(P)),?assertEqual([],damage_mm_fake_exchange:events()).

live_echo_preserves_keys_without_duplicate_posts(P) ->
    ?assertMatch({ok,#{state:=quoting}},run(P,true)),N=posts(),?assert(N>0),
    ?assertMatch({ok,#{state:=quoting}},run(P,true)),?assertEqual(N,posts()),
    ?assertNot(maps:is_key(<<"0">>,orders(P))),
    [begin
        ?assertEqual(Id,maps:get(client_id,O)),
        ?assertEqual(<<"0">>,maps:get(exchange_client_id,O))
    end || {Id,O}<-maps:to_list(orders(P))],
    ?assertMatch({ok,#{state:=paused}},run(P,false)),?assertEqual(#{},orders(P)),
    ?assertEqual(N,posts()),
    Rs=get({?MODULE,cancel_requests}),?assert(is_list(Rs) andalso Rs=/=[]),
    ?assert(lists:all(fun
        ({<<"/api/trade/order/cancelBatch">>,#{orderIds:=[Id]}})->is_integer(Id) andalso Id>0;
        (_)->false
    end,Rs)).

active_id_deduplicates_external_depth(_P) ->
    %% Thirty tokens at .03 comprise our twenty plus ten external. Counting
    %% a zero-echo row twice would wrongly remove this public price level.
    O=(probe_intent())#{side=><<"BUY">>,price=>dec(<<"0.03">>)},
    J=#{orders=>#{client()=>O}},
    Active=damage_mm_cycle:associate_active([
        damage_mm_coinstore:decode_order(raw_echo(O))],J),
    [Associated]=Active,
    ?assertEqual(client(),maps:get(client_id,Associated)),
    Known=[X||X<-Active,not damage_mm_plan:owns(X,symbol())]++[O],
    ?assertEqual(1,length(Known)),
    M0=damage_mm_fake_exchange:fixture_market(),
    M=M0#{fetched_mono=>erlang:monotonic_time(millisecond),bid=>dec(<<"0.03">>),
          bids=>[{dec(<<"0.03">>),dec(30)}|maps:get(bids,M0)]},
    ?assertEqual(dec(<<"0.047">>),damage_mm_plan:reference(M,Known,config(true))),
    ?assertError(ambiguous_order_lookup,
        damage_mm_cycle:associate_active([Associated,Associated],J)).

fill_progress_and_regression(P) ->
    O=probe_intent(),seed(P,[O]),
    Partial=O#{status=><<"PARTIAL_FILLED">>,filled=>dec(5),remaining=>dec(15)},
    ok=damage_mm_fake_exchange:inject(Partial),
    ok=damage_mm_fake_exchange:set(cancel_mode,ack_only),
    ?assertMatch({error,#{reason:=awaiting_terminal_order_confirmation}},run(P,false)),
    Stored=maps:get(client(),orders(P)),?assertEqual(dec(5),maps:get(filled,Stored)),
    Before=damage_mm_fake_exchange:events(),
    ok=damage_mm_fake_exchange:inject(Partial#{filled=>dec(4),remaining=>dec(16)}),
    ?assertMatch({error,#{reason:=order_fill_regression}},run(P,false)),
    ?assertEqual(Before,damage_mm_fake_exchange:events()),
    ?assertEqual(dec(5),maps:get(filled,maps:get(client(),orders(P)))).

unknown_never_releases(P) ->
    O=probe_intent(),seed(P,[O]),ok=damage_mm_fake_exchange:inject(O),
    put({?MODULE,mode},all_missing),ok=damage_mm_fake_exchange:set(cancel_mode,ack_only),
    ?assertMatch({error,#{cleanup:=pending}},run(P,false)),
    ?assertEqual(1,map_size(orders(P))),?assertEqual(0,posts()).

unacknowledged_placeholder_stays_unowned(P) ->
    O=probe_intent(),Old=(maps:remove(order_id,O))#{status=>unknown,phase=>place_pending},
    seed(P,[Old]),ok=damage_mm_fake_exchange:inject(O),
    ok=damage_mm_fake_exchange:set(cancel_mode,ack_only),
    ?assertMatch({error,#{cleanup:=pending}},run(P,false)),
    Stored=maps:get(client(),orders(P)),?assertNot(maps:is_key(order_id,Stored)),
    ?assertEqual(0,posts()).

real_conflict_never_cancels_or_releases(P) ->
    O=probe_intent(),seed(P,[O]),ok=damage_mm_fake_exchange:inject(O),
    put({?MODULE,mode},wrong_client),
    ?assertMatch({error,#{reason:=order_lookup_identity_mismatch}},run(P,false)),
    ?assertEqual(1,map_size(orders(P))),?assertEqual([],damage_mm_fake_exchange:events()).

economic_conflict_never_cancels_or_releases(P) ->
    O=probe_intent(),seed(P,[O]),ok=damage_mm_fake_exchange:inject(O),
    put({?MODULE,mode},wrong_price),
    ?assertMatch({error,#{reason:=order_lookup_identity_mismatch}},run(P,false)),
    ?assertEqual(1,map_size(orders(P))),?assertEqual([],damage_mm_fake_exchange:events()).

other_zero_echo_orders_are_untouched(P) ->
    O=probe_intent(),seed(P,[O]),
    ok=damage_mm_fake_exchange:inject(O#{status=><<"CANCELED">>}),
    Foreign=O#{client_id=><<"manual">>,order_id=><<"7000001">>},
    ok=damage_mm_fake_exchange:inject(Foreign),
    ?assertMatch({ok,#{state:=paused}},run(P,false)),
    ?assertEqual(#{},orders(P)),?assertEqual([],damage_mm_fake_exchange:events()),
    ?assertEqual(<<"SUBMITTED">>,maps:get(status,damage_mm_fake_exchange:order(none,<<"manual">>))).

uid_mismatch_blocks_every_write(P) ->
    O=probe_intent(),seed(P,[O]),ok=damage_mm_fake_exchange:inject(O),
    ok=damage_mm_fake_exchange:set(uid,<<"different-account">>),
    ?assertMatch({error,#{reason:=exchange_account_identity_changed,cleanup:=not_attempted}},run(P,false)),
    ?assertEqual(1,map_size(orders(P))),?assertEqual([],damage_mm_fake_exchange:events()).

%% Test adapter: use the actual lookup, decoder and cancellation-body builders,
%% but route every operation to the existing in-memory fake exchange.
credentials() -> fixture_credentials.
snapshot(C) -> damage_mm_fake_exchange:snapshot(C).
market(C,S) -> damage_mm_fake_exchange:market(C,S).
active(C,S) -> [damage_mm_coinstore:decode_order(raw_echo(O)) || O<-damage_mm_fake_exchange:active(C,S)].
lookup(C,Intent) ->
    Id=maps:get(client_id,Intent),
    damage_mm_coinstore:lookup_with(Intent,fun
        (clOrdId,_) -> error(missing4003());
        (ordId,Value) ->
            case {get({?MODULE,mode}),damage_mm_fake_exchange:order(C,Id)} of
                {all_missing,_} -> error(missing4003());
                {_,unknown} -> error(missing4003());
                {_,O} ->
                    R=raw_echo(O),
                    Value=integer_to_binary(maps:get(<<"ordId">>,R)),R
            end
    end).
place(C,O) ->
    case damage_mm_fake_exchange:place(C,O) of
        {ok,_} -> {ok,venue_id(maps:get(client_id,O))};
        Other -> Other
    end.
cancel(C,O) ->
    Request=damage_mm_coinstore:cancel_request(O),
    Previous=case get({?MODULE,cancel_requests}) of undefined->[];L->L end,
    put({?MODULE,cancel_requests},[Request|Previous]),
    damage_mm_fake_exchange:cancel(C,O).
raw_echo(O) ->
    Raw=raw(O),
    case get({?MODULE,mode}) of
        wrong_client -> Raw#{<<"clOrdId">>=><<"another-client">>};
        wrong_price -> Raw#{<<"ordPrice">>=><<"0.099">>};
        _ -> Raw#{<<"clOrdId">>=><<"0">>}
    end.
raw(O) ->
    Id0=maps:get(order_id,O),
    Id=case re:run(Id0,<<"^[0-9]+$">>,[{capture,none}]) of
        match->Id0; _->venue_id(maps:get(client_id,O))
    end,
    #{<<"clOrdId">>=>maps:get(client_id,O),<<"ordId">>=>binary_to_integer(Id),
      <<"symbol">>=>maps:get(symbol,O),<<"side">>=>maps:get(side,O),
      <<"ordPrice">>=>fmt(maps:get(price,O)),<<"ordQty">>=>fmt(maps:get(quantity,O)),
      <<"leavesQty">>=>fmt(maps:get(remaining,O)),<<"cumQty">>=>fmt(maps:get(filled,O)),
      <<"ordStatus">>=>maps:get(status,O)}.
venue_id(Id) -> integer_to_binary(erlang:phash2(Id,16#ffffffff)+1).
seed(P,Os) ->
    J=damage_mm_cycle:journal(P,config(false)),
    damage_mm_disk:write(P,J#{orders=>maps:from_list([{maps:get(client_id,O),O}||O<-Os])}).
orders(P) -> maps:get(orders,damage_mm_cycle:journal(P,config(false))).
run(P,Enabled) -> run_config(P,config(Enabled)).
run_config(P,C) -> damage_mm_cycle:run(symbol(),C,?MODULE,P,fun()->ok end).
config(Enabled) -> (damage_mm_config:defaults())#{enabled=>Enabled,expected_uid=><<"42">>,max_spread_bps=>20000}.
posts() -> length([ok||{place,_}<-damage_mm_fake_exchange:events()]).
missing4003() -> {exchange_rejected,<<"4003">>,#{method=>get,
    endpoint=><<"/api/v2/trade/order/orderInfo">>,http_status=>200,message=><<"Order Not Found">>}}.
symbol() -> <<"DAMAGEUSDT">>.
client() -> <<"dmm2-68dc1c-10ece76f41ab0bf55435">>.
probe_intent() ->
    O=damage_mm_coinstore:decode_order((probe_reply())#{<<"clOrdId">>=>client(),<<"ordStatus">>=><<"SUBMITTED">>}),
    O#{phase=>cancel_pending,created_ms=>0}.
decoded_probe() -> damage_mm_coinstore:decode_order(probe_reply()).
probe_reply() ->
    #{<<"symbol">>=>symbol(),<<"side">>=><<"SELL">>,<<"ordStatus">>=><<"CANCELED">>,
      <<"ordQty">>=><<"20">>,<<"cumQty">>=><<"0">>,<<"leavesQty">>=><<"20">>,
      <<"clOrdId">>=><<"0">>,<<"ordId">>=>1881928021051210,<<"ordPrice">>=><<"0.03088">>}.
