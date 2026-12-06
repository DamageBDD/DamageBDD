%% Offline tests. No node keys, real exchange calls, production journals or wallet.
-module(damage_mm_restriction_tests).
-include_lib("eunit/include/eunit.hrl").
-export([credentials/0,snapshot/1,active/2,market/2,order/2,place/2,cancel/2]).
-import(damage_mm_math,[dec/1]).
-define(S, <<"BTCUSDT">>).
-define(ID, <<"dmm2-19aa16-b6417116c4894c17db9d">>).
-define(OLD, <<"dmm2-19aa16-e2ec980774f34a2e9941">>).

reason() -> {exchange_rejected,<<"3130">>,#{message =>
    <<"This currency pair does not support API Key trading.">>,proxy=>direct,
    http_status=>200,method=>post,endpoint=><<"/api/trade/order/place">>}}.
intent() -> #{client_id=>?ID,symbol=>?S,side=><<"SELL">>,price=>dec(<<"64576.55">>),
    quantity=>dec(<<"0.000015">>),filled=>0,status=>unknown,phase=>cancel_pending,
    lookup_state=>not_found,created_ms=>1795039025000}.
receipt() -> #{client_id=>?ID,symbol=>?S,outcome=>unknown,reason=>reason(),
               recorded_ms=>1795039025523}.
order() -> (intent())#{submission=>receipt()}.
journal() ->
    {D,_}=calendar:universal_time(),
    #{version=>1,uid=><<"42">>,orders=>#{?ID=>order()},day=>calendar:date_to_gregorian_days(D),
      submitted=>dec(<<"0.96864825">>),last_quote_ms=>0,last_reference=>undefined,
      policy_hash=>undefined,last_submission=>receipt(),
      treasury_state=>#{refilling=>false,day=>calendar:date_to_gregorian_days(D),
          last_submit_ms=>0,daily_btc=>dec(<<"0.00001506">>),lifetime_btc=>dec(<<"0.00003">>)}}.
quarantined(J) ->
    O=(intent())#{client_id=>?OLD,created_ms=>1794811566591},
    J#{version=>2,operator_quarantines=>#{?OLD=>#{original_intent=>O,
        exchange_uid=><<"42">>,decision=>operator_accepted_unknown_outcome,outcome=>unknown,
        hold=>dec(<<"0.00002">>),decided_ms=>1795032336831}}}.
config() ->
    T=#{low_usdt=><<"3">>,target_usdt=><<"5">>,chunk_usdt=><<"1">>,reserve_btc=><<"0.0001">>,
        daily_btc_cap=><<"0.0001">>,lifetime_btc_cap=><<"0.001">>,max_daily_usdt=><<"10">>,
        cooldown_ms=>300000,refresh_ms=>30000,quote_lifetime_ms=>300000,
        max_spread_bps=>100,fee_buffer_bps=>20},
    (damage_mm_config:defaults())#{enabled=>false,expected_uid=><<"42">>,
        strategy=>replenish_usdt,treasury=>T,levels=>1,buy_budget_usdt=><<"0">>,
        sell_budget_base=><<"0.001">>,reserve_base=><<"0.0001">>,max_order_usdt=><<"1">>,
        max_daily_submitted_usdt=><<"10">>,refresh_ms=>30000,quote_lifetime_ms=>300000,
        max_spread_bps=>100,fee_buffer_bps=>20}.

exact_receipt_classifies_test() -> ?assert(damage_mm_restriction:is_pair_refusal(reason())).
bare_code_not_generalized_test() ->
    ?assertEqual({unknown,{exchange_rejected,<<"3130">>}},damage_mm_coinstore:placement_error(<<"3130">>)),
    ?assertNot(damage_mm_restriction:is_pair_refusal({exchange_rejected,<<"3130">>})).
placement_is_rejected_test() ->
    R=damage_mm_coinstore:place_with(intent(),fun(_)->error(reason()) end),
    ?assertEqual({rejected,reason()},R).
wrong_context_stays_unknown_test_() ->
    {exchange_rejected,Code,D}=reason(),
    [?_test(begin
        E={exchange_rejected,Code,maps:merge(D,Patch)},
        Result=damage_mm_coinstore:place_with(intent(),fun(_)->error(E) end),
        ?assertMatch({unknown,_},Result),?assertNot(damage_mm_restriction:is_pair_refusal(E))
    end) || Patch <- [#{method=>get},#{endpoint=><<"/api/v2/trade/order/orderInfo">>},
                     #{http_status=>500},#{message=><<"Different error">>}]].
other_unknowns_preserved_test_() ->
    [?_test(?assertMatch({unknown,_},damage_mm_coinstore:place_with(
       intent(),fun(_)->error(E) end))) || E <- [exchange_transport_error,
       {exchange_rejected,<<"3111">>},{exchange_rejected,<<"4999">>}]].

recorded_refusal_repair_test() ->
    Before=quarantined(journal()), After=damage_mm_restriction:resolve(?S,Before,[]),
    ?assertEqual(#{},maps:get(orders,After)),?assertEqual(3,maps:get(version,After)),
    ?assertEqual(maps:get(operator_quarantines,Before),maps:get(operator_quarantines,After)),
    ?assertEqual(maps:get(submitted,Before),maps:get(submitted,After)),
    ?assertEqual(maps:get(treasury_state,Before),maps:get(treasury_state,After)),
    E=maps:get(?ID,maps:get(submission_rejections,After)),
    ?assertEqual(order(),maps:get(original_intent,E)),
    ?assertEqual(receipt(),maps:get(original_submission,E)),
    ?assertMatch(#{outcome:=rejected,previous_outcome:=unknown},maps:get(last_submission,After)),
    ?assert(damage_mm_restriction:denied(After)),
    ?assertEqual(ok,damage_mm_recovery:validate_journal(After)),
    ?assertEqual(ok,damage_mm_restriction:validate_journal(After)).
resolution_idempotent_test() ->
    J=damage_mm_restriction:resolve(?S,journal(),[]),
    ?assertEqual(J,damage_mm_restriction:resolve(?S,J,[])).
missing_receipt_not_resolved_test() ->
    J=(journal())#{orders=>#{?ID=>intent()}},
    ?assertEqual(J,damage_mm_restriction:resolve(?S,J,[])).
unrelated_order_not_touched_test() ->
    Manual=(intent())#{client_id=><<"manual">>,price=>dec(75000),quantity=>dec(<<"0.00325">>)},
    J=damage_mm_restriction:resolve(?S,journal(),[Manual]),
    ?assertEqual(#{},maps:get(orders,J)).
conflicts_not_resolved_test_() ->
    [?_test(begin
        O=maps:merge(order(),Patch),J=(journal())#{orders=>#{?ID=>O}},
        ?assertError(rejection_receipt_conflicts_with_order_evidence,
            damage_mm_restriction:resolve(?S,J,[]))
    end) || Patch <- [#{order_id=><<"12345">>},#{filled=>1},#{status=><<"SUBMITTED">>},
                     #{phase=>recovered}]].
receipt_mismatch_test_() ->
    [?_test(begin
        R=maps:merge(receipt(),Patch),O=(intent())#{submission=>R},
        J=(journal())#{orders=>#{?ID=>O}},
        ?assertError(rejection_receipt_identity_mismatch,damage_mm_restriction:resolve(?S,J,[]))
    end) || Patch <- [#{client_id=><<"another">>},#{symbol=><<"DAMAGEUSDT">>}]].
active_conflict_test_() ->
    [?_test(?assertError(rejection_receipt_conflicts_with_order_evidence,
        damage_mm_restriction:resolve(?S,journal(),[O])))
     || O <- [intent(),(intent())#{client_id=><<"0">>}]].
wrong_time_test() ->
    O=(intent())#{submission=>(receipt())#{recorded_ms=>1}},
    ?assertError(rejection_receipt_invalid_timestamp,
        damage_mm_restriction:resolve(?S,(journal())#{orders=>#{?ID=>O}},[])).
new_schema_fails_closed_test() ->
    J=damage_mm_restriction:resolve(?S,journal(),[]),
    ?assertError(invalid_api_trading_block,damage_mm_restriction:validate_journal(J#{version=>1})),
    ?assertError(invalid_api_trading_block,
        damage_mm_restriction:validate_journal(maps:remove(api_trading_block,J))).

%% Keep EUnit's default spawned-test isolation: setup/cleanup own the disk
%% fixture, while each actual test process owns its fake exchange dictionary.
cycle_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun(F) -> ?_test(with_mock_context(F, Test)) end
        || Test <- [
            fun mock_context_is_test_local/1,
            fun mock_context_restores_after_exception/1,
            fun fixture_storage_is_isolated/1,
            fun paused_cleanup_uses_receipt/1,
            fun enabled_cleanup_stays_denied/1,
            fun denial_survives_restart_and_no_posts/1,
            fun uid_mismatch_no_repair/1,
            fun future_rejection_archived_immediately/1,
            fun ack_requires_pause_and_explicit_authorization/1,
            fun ack_keeps_history_and_never_enables/1
        ]
    ]}.

with_mock_context(F, Test) ->
    OldUid = get({?MODULE, uid}),
    OldEvents = get({?MODULE, events}),
    put({?MODULE, uid}, maps:get(uid, maps:get(j, F))),
    put({?MODULE, events}, []),
    try Test(F)
    after
        restore_mock_value(uid, OldUid),
        restore_mock_value(events, OldEvents)
    end.

restore_mock_value(Key, undefined) -> erase({?MODULE, Key}), ok;
restore_mock_value(Key, Value) -> put({?MODULE, Key}, Value), ok.
setup() ->
    {ok,_}=application:ensure_all_started(crypto),
    Old=application:get_env(damage,mm_state_dir),
    Dir=filename:join("/tmp","mm-refusal-"++os:getpid()++"-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=application:set_env(damage,mm_state_dir,Dir),
    %% Fail before writing if a future path change ignores the test override.
    true=damage_mm_disk:root()=:=filename:absname(Dir),
    C=config(),ok=damage_mm_config:save(?S,C),P=damage_mm_disk:path(?S,journal),
    J=quarantined(journal()),ok=damage_mm_disk:write(P,J),
    %% Do not put mock UID/events here: setup runs in the fixture process,
    %% not in the process which will call the injected exchange adapter.
    #{dir=>Dir,old=>Old,path=>P,c=>C,j=>J,setup_pid=>self()}.
cleanup(F) ->
    file:del_dir_r(maps:get(dir,F)),
    case maps:get(old,F) of undefined->application:unset_env(damage,mm_state_dir);
        {ok,V}->application:set_env(damage,mm_state_dir,V) end,
    ok.
run(F,C) -> damage_mm_cycle:run(?S,C,?MODULE,maps:get(path,F),fun()->ok end).
read(F) -> damage_mm_cycle:journal(maps:get(path,F),maps:get(c,F)).
%% The test runner must not inherit setup's process dictionary. Verify the
%% injected adapter receives the synthetic UID from its own execution context.
mock_context_is_test_local(F) ->
    ?assertNotEqual(maps:get(setup_pid, F), self()),
    ?assertEqual(<<"42">>, get({?MODULE, uid})),
    ?assertEqual([], events()),
    Snapshot = snapshot(fixture),
    ?assertEqual(<<"42">>, maps:get(uid, Snapshot)),
    ?assertEqual([snapshot], events()).

mock_context_restores_after_exception(F) ->
    put({?MODULE, uid}, <<"outer-fixture">>),
    put({?MODULE, events}, [outer_event]),
    %% Assert outside the callback, so the exception wrapper cannot turn an
    %% assertion failure into the simulated exchange failure being checked.
    Result = try
        with_mock_context(F, fun(_) ->
            case {get({?MODULE, uid}), events()} of
                {<<"42">>, []} ->
                    event(inner_event),
                    put({?MODULE, uid}, <<"inner-fixture">>),
                    error(fixture_failure);
                Other -> error({unexpected_mock_context, Other})
            end
        end)
    catch error:Reason -> Reason end,
    ?assertEqual(fixture_failure, Result),
    ?assertEqual(<<"outer-fixture">>, get({?MODULE, uid})),
    ?assertEqual([outer_event], events()).

fixture_storage_is_isolated(F) ->
    Root = filename:absname(maps:get(dir, F)),
    ?assertEqual(Root, damage_mm_disk:root()),
    ?assertEqual(filename:join(Root, "BTCUSDT.journal"), maps:get(path, F)),
    ?assertEqual(maps:get(j, F), read(F)),
    ?assertEqual(maps:get(c, F), damage_mm_config:load(?S)).

paused_cleanup_uses_receipt(F) ->
    {ok,R}=run(F,maps:get(c,F)),
    ?assertMatch(#{state:=paused,active_orders:=0,cleanup:=confirmed,
        api_trading:=#{state:=denied},quarantined_btc_hold:= <<"0.00002">>},R),
    ?assertEqual(#{},maps:get(orders,read(F))),
    ?assertEqual([],mutations()),
    ?assertNot(lists:member({order,?ID},events())).
enabled_cleanup_stays_denied(F) ->
    {error,R}=run(F,(maps:get(c,F))#{enabled=>true}),
    ?assertEqual(exchange_api_trading_disabled,maps:get(reason,R)),
    ?assertEqual([],maps:get(pending_orders,R)),?assertEqual([],mutations()).
denial_survives_restart_and_no_posts(F) ->
    {ok,_}=run(F,maps:get(c,F)),Before=read(F),
    put({?MODULE,events},[]),
    {error,R}=run(F,(maps:get(c,F))#{enabled=>true}),
    ?assertEqual(exchange_api_trading_disabled,maps:get(reason,R)),
    ?assertEqual([],events()),?assertEqual(Before,read(F)).
uid_mismatch_no_repair(F) ->
    put({?MODULE,uid},<<"999">>),
    ?assertMatch({error,#{reason:=exchange_account_identity_changed}},run(F,maps:get(c,F))),
    ?assertEqual(maps:get(j,F),read(F)),?assertEqual([],mutations()).
future_rejection_archived_immediately(F) ->
    I=(intent())#{phase=>place_pending},J=(maps:get(j,F))#{orders=>#{?ID=>I}},
    ok=damage_mm_disk:write(maps:get(path,F),J),
    {rejected,New}=damage_mm_cycle:submit_once(?MODULE,fixture,maps:get(path,F),J,I),
    ?assertEqual(New,read(F)),?assertEqual(#{},maps:get(orders,New)),
    ?assert(damage_mm_restriction:denied(New)),?assertEqual([place],mutations()).
ack_requires_pause_and_explicit_authorization(F) ->
    {ok,_}=run(F,maps:get(c,F)),P=maps:get(path,F),C=maps:get(c,F),
    Opt=#{allow_new_attempt=>true,exchange_reference=><<"fixture-support-reference">>},
    ?assertEqual({error,explicit_api_retry_required},damage_mm_restriction:acknowledge(?S,C,P,#{})),
    ?assertEqual({error,api_resolution_requires_pause},damage_mm_restriction:acknowledge(?S,C#{enabled=>true},P,Opt)),
    ?assert(damage_mm_restriction:denied(read(F))),?assertEqual([],mutations()).
ack_keeps_history_and_never_enables(F) ->
    {ok,_}=run(F,maps:get(c,F)),Before=read(F),
    Opt=#{allow_new_attempt=>true,exchange_reference=><<"fixture-support-reference">>},
    {ok,R}=damage_mm_restriction:acknowledge(?S,maps:get(c,F),maps:get(path,F),Opt),
    After=read(F),?assertMatch(#{api_trading:=#{state:=operator_acknowledged}},R),
    ?assertNot(damage_mm_restriction:denied(After)),
    ?assertEqual(maps:remove(api_trading_block,Before),maps:remove(api_trading_block,After)),
    ?assertEqual(false,maps:get(enabled,damage_mm_config:load(?S))),?assertEqual([],mutations()).

event(E) -> put({?MODULE,events},[E|events()]).
events() -> case get({?MODULE,events}) of undefined->[]; E->E end.
mutations() -> [E || E <- events(), E=:=place orelse E=:=cancel].
credentials() -> event(credentials),fixture.
snapshot(_) -> event(snapshot),#{uid=>get({?MODULE,uid}),balances=>#{
    <<"BTC">>=>#{available=>dec(<<"0.001">>),frozen=>0},
    <<"USDT">>=>#{available=>dec(2),frozen=>0}}}.
active(_,_) -> event(active),[].
order(_,Id) -> event({order,Id}),unknown.
market(_,_) -> error(unexpected_market_call).
place(_,_) -> event(place),{rejected,reason()}.
cancel(_,_) -> event(cancel),error(unexpected_cancel_call).
