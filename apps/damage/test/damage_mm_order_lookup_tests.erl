%% Apache-2.0. Offline tests: no credentials, no network, no exchange writes.
-module(damage_mm_order_lookup_tests).
-include_lib("eunit/include/eunit.hrl").
%% Test-only exchange seam reuses the existing in-memory fixture while routing
%% its raw replies through the real adapter's order lookup implementation.
-export([credentials/0,snapshot/1,market/2,active/2,lookup/2,place/2,cancel/2]).
-import(damage_mm_math,[dec/1,fmt/1]).

missing_codes_test_() ->
    [?_assertEqual(unknown,damage_mm_coinstore:order_with(clOrdId,<<"client">>,
        fun(_,_) -> error(E) end)) || E <- [
            {exchange_rejected,<<"3103">>},
            {exchange_rejected,<<"3103">>,context()},
            missing4003(),
            {exchange_rejected,<<"4003">>,(context())#{message=><<" order not found ">>}}
        ]].

not_absence_test_() ->
    [?_assertError(E,damage_mm_coinstore:order_with(clOrdId,<<"client">>,
        fun(_,_) -> error(E) end)) || E <- [
            {exchange_rejected,<<"1401">>,(context())#{message=><<"Unauthorized">>}},
            {exchange_rejected,<<"4003">>},
            {exchange_rejected,<<"4003">>,(context())#{message=><<"Other error">>}},
            {exchange_rejected,<<"4003">>,(context())#{method=>post}},
            {exchange_rejected,<<"4003">>,(context())#{http_status=>403}},
            {exchange_rejected,<<"4003">>,(context())#{endpoint=><<"/api/trade/order/place">>}},
            exchange_rate_limited,exchange_transport_error
        ]].

empty_or_not_found_test_() ->
    [?_assertEqual(unknown,damage_mm_coinstore:order_with(clOrdId,<<"client">>,
        fun(_,_) -> R end)) || R <- [null,[],#{<<"ordStatus">>=><<"NOT_FOUND">>},
            [#{<<"clOrdId">>=><<"client">>,<<"ordState">>=><<"NOT_FOUND">>}]]].

acknowledged_exchange_id_is_preferred_test() ->
    I=intent(),
    O=damage_mm_coinstore:lookup_with(I,fun
        (ordId,<<"12345">>)->[raw_order()];
        (_,_) -> error(unexpected_client_id_lookup)
    end),
    ?assertEqual(<<"12345">>,maps:get(order_id,O)),
    ?assertEqual(<<"client">>,maps:get(client_id,O)).

fallback_client_id_after_missing_exchange_id_test() ->
    I=intent(),
    O=damage_mm_coinstore:lookup_with(I,fun
        (ordId,<<"12345">>)->error(missing4003());
        (clOrdId,<<"client">>)->raw_order()
    end),
    ?assertEqual(<<"12345">>,maps:get(order_id,O)).

unacknowledged_order_uses_client_id_test() ->
    O=damage_mm_coinstore:lookup_with(maps:remove(order_id,intent()),fun
        (clOrdId,<<"client">>)->raw_order();
        (_,_) -> error(unexpected_order_id_lookup)
    end),
    ?assertEqual(<<"12345">>,maps:get(order_id,O)).

both_missing_never_means_cancelled_test() ->
    ?assertEqual(unknown,damage_mm_coinstore:lookup_with(intent(),fun(_,_) -> error(missing4003()) end)).

transport_failure_does_not_fall_back_test() ->
    ?assertError(exchange_transport_error,damage_mm_coinstore:lookup_with(intent(),fun
        (ordId,_)->error(exchange_transport_error);
        (_,_) -> error(unexpected_fallback)
    end)).

client_id_mismatch_blocks_test() ->
    ?assertError(order_lookup_identity_mismatch,damage_mm_coinstore:lookup_with(intent(),
        fun(ordId,_)->(raw_order())#{<<"clOrdId">>=><<"other">>} end)).

exchange_id_mismatch_blocks_test() ->
    ?assertError(order_lookup_identity_mismatch,damage_mm_coinstore:lookup_with(intent(),fun
        (ordId,_)->null;
        (clOrdId,_)->(raw_order())#{<<"ordId">>=>54321}
    end)).

unexpected_order_response_blocks_test() ->
    ?assertError(order_lookup_identity_mismatch,damage_mm_coinstore:order_with(clOrdId,<<"wrong">>,
        fun(_,_) -> raw_order() end)),
    ?assertError(ambiguous_order_lookup,damage_mm_coinstore:order_with(clOrdId,<<"client">>,
        fun(_,_) -> [raw_order(),raw_order()] end)),
    ?assertError(invalid_order_lookup_response,damage_mm_coinstore:order_with(clOrdId,<<"client">>,
        fun(_,_) -> <<"not an order">> end)).

invalid_saved_exchange_id_fails_closed_test() ->
    ?assertError(invalid_exchange_identifier,damage_mm_coinstore:lookup_with(
        (intent())#{order_id=><<"not-an-exchange-id">>},fun(_,_) -> error(should_not_request) end)).

numeric_exchange_id_is_encoded_test() ->
    O=damage_mm_coinstore:lookup_with((intent())#{order_id=>12345},fun
        (ordId,<<"12345">>)->raw_order()
    end),
    ?assertEqual(<<"12345">>,maps:get(order_id,O)).

query_is_signed_and_sent_unchanged_test() ->
    C=#{api_key=><<"fixture-key">>,api_secret=><<"fixture-secret">>}, T=1700000000000,
    Path = <<"/api/v2/trade/order/orderInfo">>,
    {Target,H,<<>>}=damage_mm_coinstore:prepare_request(C,get,Path,[{<<"ordId">>,<<"12345">>}],T),
    ?assertEqual(<<Path/binary,"?ordId=12345">>,Target),
    ?assertEqual(damage_mm_coinstore:sign(<<"fixture-secret">>,T,<<"ordId=12345">>),
                 proplists:get_value(<<"x-cs-sign">>,H)).

cycle_recovery_test_() ->
    {foreach,fun setup/0,fun cleanup/1,[
        fun(P)->?_test(ack_recovery_no_duplicate(P)) end,
        fun(P)->?_test(active_list_recovers_lost_ack(P)) end,
        fun(P)->?_test(invisible_submission_remains_blocked(P)) end,
        fun(P)->?_test(active_evidence_retains_reservation(P)) end,
        fun(P)->?_test(auth_failure_preserves_journal(P)) end,
        fun(P)->?_test(identity_mismatch_blocks_release(P)) end,
        fun(P)->?_test(terminal_progress_survives_later_failure(P)) end
    ]}.

setup() ->
    {ok,_}=application:ensure_all_started(crypto),
    P=filename:join("/tmp","damage-mm-lookup-"++os:getpid()++"-"++
        integer_to_list(erlang:unique_integer([positive,monotonic]))++".journal"),
    {ok,_}=damage_mm_fake_exchange:start_link(),P.
cleanup(P) ->
    damage_mm_fake_exchange:stop(), file:delete(P),ok.

ack_recovery_no_duplicate(P) ->
    %% Client-ID lookups always return the user's observed 4003 in this fixture.
    {ok,#{state:=quoting}}=run(P,config()),N=posts(),?assert(N>0),
    {ok,#{state:=quoting}}=run(P,config()),?assertEqual(N,posts()),
    {ok,#{state:=paused}}=run(P,(config())#{enabled=>false}),
    ?assertEqual(N,posts()),?assertEqual(#{},maps:get(orders,journal(P))).

active_list_recovers_lost_ack(P) ->
    C=config(),Id=damage_mm_plan:new_id(symbol()),
    O=fixture_order(Id),ok=damage_mm_fake_exchange:inject(O),
    %% Existing v1 intent, no exchange ID: crash after venue acceptance.
    Old=(maps:remove(order_id,O))#{status=>unknown,phase=>place_pending,created_ms=>0},
    seed(P,#{Id=>Old}),
    {ok,#{state:=paused}}=run(P,C#{enabled=>false}),
    ?assertEqual(#{},maps:get(orders,journal(P))),?assertEqual(0,posts()).

invisible_submission_remains_blocked(P) ->
    ok=damage_mm_fake_exchange:set(mode,invisible_timeout),
    ?assertMatch({error,_},run(P,config())),?assertEqual(1,posts()),
    {error,Info}=run(P,config()),
    ?assertEqual(awaiting_terminal_order_confirmation,maps:get(reason,Info)),
    ?assertEqual(pending,maps:get(cleanup,Info)),
    [Pending]=maps:get(pending_orders,Info),
    ?assertEqual(not_found,maps:get(lookup_state,Pending)),
    ?assertEqual(unknown,maps:get(status,Pending)),
    ?assertEqual(1,map_size(maps:get(orders,journal(P)))),
    ?assertEqual(1,posts()).

active_evidence_retains_reservation(P) ->
    {ok,_}=run(P,config()),N=posts(),
    put({?MODULE,lookup_mode},all_missing),
    try
        %% Active evidence can keep a funded quote, but cannot prove terminal.
        ?assertMatch({ok,#{state:=quoting}},run(P,config())),
        {error,Info}=run(P,(config())#{enabled=>false}),
        ?assertEqual(pending,maps:get(cleanup,Info)),
        ?assert(map_size(maps:get(orders,journal(P)))>0),
        ?assertEqual(N,posts())
    after erase({?MODULE,lookup_mode}) end.

auth_failure_preserves_journal(P) ->
    {ok,_}=run(P,config()),N=posts(),
    put({?MODULE,lookup_mode},unauthorized),
    try
        ?assertMatch({error,#{reason:={exchange_rejected,<<"1401">>,_}}},run(P,config())),
        ?assert(map_size(maps:get(orders,journal(P)))>0),?assertEqual(N,posts())
    after erase({?MODULE,lookup_mode}) end.

identity_mismatch_blocks_release(P) ->
    {ok,_}=run(P,config()),N=posts(),
    put({?MODULE,lookup_mode},wrong_client),
    try
        ?assertMatch({error,#{reason:=order_lookup_identity_mismatch}},run(P,config())),
        ?assert(map_size(maps:get(orders,journal(P)))>0),?assertEqual(N,posts())
    after erase({?MODULE,lookup_mode}) end.

terminal_progress_survives_later_failure(P) ->
    A=fixture_order(<<"first">>),B=fixture_order(<<"second">>),
    [First,Second]=maps:keys(#{<<"first">>=>A,<<"second">>=>B}),
    Os=#{<<"first">>=>A,<<"second">>=>B},
    Ended=(maps:get(First,Os))#{status=><<"FILLED">>,filled=>dec(10),remaining=>0},
    ok=damage_mm_fake_exchange:inject(Ended),
    ok=damage_mm_fake_exchange:inject(maps:get(Second,Os)),
    seed(P,Os),put({?MODULE,fail_client},Second),
    try
        ?assertMatch({error,_},run(P,(config())#{enabled=>false})),
        Remaining=maps:get(orders,journal(P)),
        ?assertNot(maps:is_key(First,Remaining)),?assert(maps:is_key(Second,Remaining)),
        ?assertNot(lists:member({cancel,First},damage_mm_fake_exchange:events()))
    after erase({?MODULE,fail_client}) end.

%% Offline adapter: normalized venue IDs are numeric and differ from client IDs.
credentials() -> fixture_credentials.
snapshot(C) -> damage_mm_fake_exchange:snapshot(C).
market(C,S) -> damage_mm_fake_exchange:market(C,S).
active(C,S) -> [normalized(O)||O<-damage_mm_fake_exchange:active(C,S)].
place(C,O) ->
    case damage_mm_fake_exchange:place(C,O) of
        {ok,Id}->{ok,venue_id(Id)};
        Other->Other
    end.
cancel(C,O) -> damage_mm_fake_exchange:cancel(C,O).
lookup(C,Intent) ->
    ClientId=maps:get(client_id,Intent),
    damage_mm_coinstore:lookup_with(Intent,fun(Key,Value) ->
        case {get({?MODULE,lookup_mode}),get({?MODULE,fail_client})} of
            {unauthorized,_}->error({exchange_rejected,<<"1401">>,(context())#{message=><<"Unauthorized">>}});
            {_,ClientId}->error(exchange_transport_error);
            {all_missing,_}->error(missing4003());
            {Mode,_}->
                case Key of
                    clOrdId->error(missing4003());
                    ordId->
                        case damage_mm_fake_exchange:order(C,ClientId) of
                            unknown->error(missing4003());
                            O->
                                Raw=raw(normalized(O)),
                                Value=maps:get(<<"ordId">>,Raw),
                                case Mode of
                                    wrong_client->Raw#{<<"clOrdId">>=><<"wrong-client">>};
                                    _->Raw
                                end
                        end
                end
        end
    end).
normalized(O)->O#{order_id=>venue_id(maps:get(client_id,O))}.
venue_id(Id)->integer_to_binary(erlang:phash2(Id,16#ffffffff)+1).
raw(O)->#{<<"clOrdId">>=>maps:get(client_id,O),<<"ordId">>=>maps:get(order_id,O),
    <<"symbol">>=>maps:get(symbol,O),<<"side">>=>maps:get(side,O),
    <<"ordPrice">>=>fmt(maps:get(price,O)),<<"ordQty">>=>fmt(maps:get(quantity,O)),
    <<"leavesQty">>=>fmt(maps:get(remaining,O)),<<"cumQty">>=>fmt(maps:get(filled,O)),
    <<"ordStatus">>=>maps:get(status,O)}.
fixture_order(Id)->#{client_id=>Id,order_id=>venue_id(Id),symbol=>symbol(),side=><<"BUY">>,
    price=>dec(<<"0.03">>),quantity=>dec(10),remaining=>dec(10),filled=>0,
    status=><<"SUBMITTED">>,created_ms=>0,phase=>place_pending}.
seed(P,Os)->J=journal(P),damage_mm_disk:write(P,J#{orders=>Os}).
journal(P)->damage_mm_cycle:journal(P,config()).
run(P,C)->damage_mm_cycle:run(symbol(),C,?MODULE,P,fun()->ok end).
config()->(damage_mm_config:defaults())#{enabled=>true,expected_uid=><<"42">>,max_spread_bps=>20000}.
symbol()-><<"DAMAGEUSDT">>.
posts()->length([ok||{place,_}<-damage_mm_fake_exchange:events()]).
context()->#{method=>get,endpoint=><<"/api/v2/trade/order/orderInfo">>,http_status=>200,
             proxy=>direct,message=><<"Order Not Found">>}.
missing4003()->{exchange_rejected,<<"4003">>,context()}.
intent()->#{client_id=><<"client">>,order_id=><<"12345">>}.
raw_order()->#{<<"clOrdId">>=><<"client">>,<<"ordId">>=>12345,
    <<"symbol">>=>symbol(),<<"side">>=><<"BUY">>,<<"ordPrice">>=><<"0.03">>,
    <<"ordQty">>=><<"10">>,<<"leavesQty">>=><<"10">>,<<"cumQty">>=><<"0">>,
    <<"ordStatus">>=><<"SUBMITTED">>}.
