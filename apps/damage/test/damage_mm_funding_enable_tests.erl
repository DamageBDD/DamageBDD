%% Offline activation tests: no real credentials, HTTP, wallet or order writes.
-module(damage_mm_funding_enable_tests).
-include_lib("eunit/include/eunit.hrl").
-define(A,damage_mm_fake_exchange).
-define(BTC,<<"BTCUSDT">>).
-define(DAMAGE,<<"DAMAGEUSDT">>).
-define(UID,<<"10164233">>).

policy() -> #{low_usdt=><<"3">>,target_usdt=><<"5">>,chunk_usdt=><<"1">>,
    reserve_btc=><<"0.0001">>,daily_btc_cap=><<"0.0001">>,
    lifetime_btc_cap=><<"0.001">>,max_daily_usdt=><<"10">>,cooldown_ms=>300000}.

setup() ->
    {ok,_}=application:ensure_all_started(crypto),
    Prev=application:get_env(damage,mm_state_dir),
    Dir=filename:join("/tmp","dmm-funding-enable-"++os:getpid()++"-"++
        integer_to_list(erlang:unique_integer([positive,monotonic]))),
    ok=application:set_env(damage,mm_state_dir,Dir),
    {ok,_}=?A:start_link(), ok=?A:set(uid,?UID),
    {Dir,Prev}.
cleanup({Dir,Prev}) ->
    ?A:stop(), _=file:del_dir_r(Dir),
    case Prev of
        {ok,V}->application:set_env(damage,mm_state_dir,V);
        undefined->application:unset_env(damage,mm_state_dir)
    end.

save(S,P) -> damage_mm_config:save(S,maps:merge(damage_mm_config:defaults(),P)).
%% Capture exactly the configuration passed to the unchanged durable gate.
%% Check that it can be enabled: undefined UID would fail this validation.
capture(S,C) ->
    ?assertEqual(?BTC,S), ?assertEqual(?UID,maps:get(expected_uid,C)),
    {ok,Safe}=damage_mm_config:validate(C#{enabled=>true}), {ok,Safe}.
no_enable(_,_) -> error(test_unexpected_enable_call).
activate() -> damage_mm_funding:enable_with(policy(),?A,fun capture/2).
blocked() -> damage_mm_funding:enable_with(policy(),?A,fun no_enable/2).

activation_test_() -> {foreach,fun setup/0,fun cleanup/1,[
    fun(_)->?_test(begin
        ?assertEqual(undefined,maps:get(expected_uid,damage_mm_config:load(?BTC))),
        {ok,C}=activate(),
        ?assertEqual(?UID,maps:get(expected_uid,C)),
        ?assertEqual(replenish_usdt,maps:get(strategy,C)),
        ?assertEqual(<<"1">>,maps:get(max_order_usdt,C)),
        %% Capturing a proposal must not write config or any order.
        ?assertEqual(false,filelib:is_regular(damage_mm_disk:path(?BTC,config))),
        ?assertEqual([],?A:events())
    end) end,
    fun(_)->?_test(begin
        ok=save(?DAMAGE,#{expected_uid=>?UID}),
        {ok,C}=activate(),?assertEqual(?UID,maps:get(expected_uid,C)),
        ?assertEqual([],?A:events())
    end) end,
    fun(_)->?_test(begin
        ok=save(?BTC,#{expected_uid=>?UID}),
        ok=save(?DAMAGE,#{expected_uid=>?UID}),
        {ok,C}=activate(),?assertEqual(?UID,maps:get(expected_uid,C))
    end) end,
    fun(_)->?_test(begin
        ok=save(?BTC,#{expected_uid=><<"999">>}),
        ?assertEqual({error,exchange_account_identity_changed},blocked()),
        ?assertEqual(<<"999">>,maps:get(expected_uid,damage_mm_config:load(?BTC)))
    end) end,
    fun(_)->?_test(begin
        ok=save(?DAMAGE,#{expected_uid=><<"999">>}),
        ?assertEqual({error,exchange_account_identity_changed},blocked()),
        ?assertEqual(false,filelib:is_regular(damage_mm_disk:path(?BTC,config)))
    end) end,
    fun(_)->?_test(begin
        P=damage_mm_disk:path(?BTC,journal),
        J=#{orders=>#{<<"pending">>=>#{}},submitted=>100},
        ok=damage_mm_disk:write(P,J),
        ?assertEqual({error,pause_and_reconcile_btc_before_mode_change},blocked()),
        ?assertEqual(J,damage_mm_disk:read(P,#{}))
    end) end,
    fun(_)->?_test(begin
        ok=save(?BTC,#{enabled=>true,expected_uid=>?UID}),
        ?assertEqual({error,pause_and_reconcile_btc_before_mode_change},blocked())
    end) end,
    fun(_)->?_test(begin
        {ok,C}=activate(),ok=damage_mm_config:save(?BTC,C#{enabled=>false}),
        P=damage_mm_disk:path(?BTC,journal),
        J=#{orders=>#{},submitted=>123,treasury_state=>#{lifetime_btc=>456}},
        ok=damage_mm_disk:write(P,J),
        {ok,C2}=damage_mm_funding:enable_with(#{},?A,fun capture/2),
        ?assertEqual(maps:get(treasury,C),maps:get(treasury,C2)),
        ?assertEqual(J,damage_mm_disk:read(P,#{}))
    end) end,
    fun(_)->?_test(begin
        O=#{client_id=><<(damage_mm_plan:prefix(?BTC))/binary,(binary:copy(<<"a">>,20))/binary>>,
            symbol=>?BTC,status=><<"SUBMITTED">>,side=><<"SELL">>,
            remaining=>damage_mm_math:dec(<<"0.00001">>),price=>damage_mm_math:dec(65000)},
        ok=?A:inject(O),
        ?assertEqual({error,existing_btc_strategy_orders_require_cleanup},blocked()),
        ?assertEqual([],?A:events())
    end) end,
    fun(_)->?_test(begin
        ok=?A:set(fail_snapshot,true),
        ?assertMatch({error,_},blocked()),
        ?assertEqual(false,filelib:is_regular(damage_mm_disk:path(?BTC,config))),
        ?assertEqual([],?A:events())
    end) end,
    fun(_)->?_test(begin
        ?assertEqual({error,invalid_treasury_policy},
            damage_mm_funding:enable_with((policy())#{expected_uid=>?UID},?A,fun no_enable/2))
    end) end
]}.
