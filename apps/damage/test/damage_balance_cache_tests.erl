-module(damage_balance_cache_tests).
-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"ak_WalletOwner">>).
-define(TOKEN, <<"ct_WalletToken">>).

wallet_cache_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun exact_balances_and_scope/0,
        fun missing_is_not_zero/0,
        fun concurrent_reads_share_deadline/0,
        fun expired_snapshot_refreshes/0,
        fun invalidation_detaches_old_read/0
    ]}.

setup() ->
    Keys = [damage_token_contract, balance_cache_request_timeout_ms, balance_cache_fresh_ms],
    Saved = [{K, application:get_env(damage, K)} || K <- Keys],
    application:set_env(damage, damage_token_contract, ?TOKEN),
    application:set_env(damage, balance_cache_request_timeout_ms, 2000),
    application:set_env(damage, balance_cache_fresh_ms, 5000),
    Mods = [damage_ae, gun, damage_nwc_http, damage_nwc_ledger_events],
    lists:foreach(fun(M) -> meck:new(M, [non_strict]) end, Mods),
    meck:expect(damage_ae, get_ae_mdw_node, fun() -> {ok, self(), "/"} end),
    meck:expect(damage_ae, get_ae_balance, fun(?ACCOUNT) -> #{balance => 1000000000000000001} end),
    meck:expect(gun, get, fun(_, _, _) -> make_ref() end),
    meck:expect(gun, await, fun(_, _, _) -> {response, nofin, 200, []} end),
    meck:expect(gun, await_body, fun(_, _, _) ->
        {ok, jsx:encode(#{account => ?ACCOUNT, contract => ?TOKEN, amount => 0})}
    end),
    meck:expect(gun, close, fun(_) -> ok end),
    meck:expect(damage_nwc_http, resolve_user_ledger_ct, fun(?ACCOUNT) -> {ok, <<"ct_Ledger">>} end),
    meck:expect(damage_nwc_ledger_events, sessions, fun(<<"ct_Ledger">>, 200) ->
        {ok, [#{balance_msat => 1000}, #{<<"balance_msat">> => <<"123">>}]}
    end),
    {ok, Pid} = damage_balance_cache:start_link(),
    {Pid, Mods, Saved}.

cleanup({Pid, Mods, Saved}) ->
    gen_server:stop(Pid),
    lists:foreach(fun meck:unload/1, Mods),
    lists:foreach(fun
        ({Key, undefined}) -> application:unset_env(damage, Key);
        ({Key, {ok, V}}) -> application:set_env(damage, Key, V)
    end, Saved).

managed(Force) ->
    damage_balance_cache:wallet_snapshot(?ACCOUNT, managed, Force).

exact_balances_and_scope() ->
    ?assertMatch(#{damage_raw := <<"0">>, damage_available := true,
        ae_raw := <<"1000000000000000001">>, balance_msat_raw := <<"1123">>,
        session_count := 2, nwc_sessions := [_, _], stale := false}, managed(false)),
    ?assertMatch(#{balance_msat := 1123}, managed(false)),
    Public = damage_balance_cache:public_snapshot(?ACCOUNT),
    ?assertMatch(#{sats_available := false, balance_msat := null}, Public),
    ?assertNot(maps:is_key(nwc_sessions, Public)),
    ?assertNot(maps:is_key(ledger_ct, Public)),
    ?assertEqual(1, meck:num_calls(damage_nwc_http, resolve_user_ledger_ct, 1)),
    meck:expect(gun, get, fun(_, Path, _) ->
        <<"/v3/aex9/ct_WalletToken/balances/ak_WalletOwner?top=true">> = iolist_to_binary(Path),
        make_ref()
    end),
    ?assertMatch(#{damage_available := true}, managed(true)),
    ?assertEqual(2, meck:num_calls(damage_nwc_ledger_events, sessions, 2)).

missing_is_not_zero() ->
    meck:expect(damage_ae, get_ae_balance, fun(_) -> {error, timeout} end),
    meck:expect(gun, await_body, fun(_, _, _) -> {ok, <<"{}">>} end),
    meck:expect(damage_ae, contract_path, fun(_, Path) -> Path end),
    meck:expect(damage_ae, contract_call_dry, fun(_, _, _, _, _) -> {error, unavailable} end),
    meck:expect(damage_nwc_ledger_events, sessions, fun(_, _) -> {ok, [#{}]} end),
    ?assertMatch(#{damage_available := false, damage := null, ae_available := false,
        ae_raw := null, sats_available := false, balance_msat := null}, managed(false)).

concurrent_reads_share_deadline() ->
    Parent = self(),
    application:set_env(damage, balance_cache_request_timeout_ms, 300),
    meck:expect(damage_nwc_ledger_events, sessions, fun(_, _) ->
        Parent ! reading_ledger,
        timer:sleep(1500),
        {ok, []}
    end),
    spawn(fun() -> Parent ! {first, managed(false)} end),
    receive reading_ledger -> ok after 1000 -> error(no_read) end,
    Second = managed(true),
    ?assertMatch(#{damage := 0, ae := 1000000000000000001, sats_available := false}, Second),
    receive {first, First} -> ?assertEqual(First, Second) after 1000 -> error(no_reply) end,
    ?assertEqual(1, meck:num_calls(damage_ae, get_ae_balance, 1)).

expired_snapshot_refreshes() ->
    application:set_env(damage, balance_cache_fresh_ms, 0),
    _ = managed(false),
    _ = managed(false),
    ?assertEqual(2, meck:num_calls(damage_ae, get_ae_balance, 1)).

invalidation_detaches_old_read() ->
    Parent = self(),
    meck:expect(damage_ae, get_ae_balance, fun(_) ->
        Parent ! {reading, self()},
        receive release -> #{balance => 1} end
    end),
    spawn(fun() -> Parent ! {first, managed(false)} end),
    Reader = receive {reading, Pid} -> Pid after 1000 -> error(no_read) end,
    damage_balance_cache:invalidate(?ACCOUNT),
    meck:expect(damage_ae, get_ae_balance, fun(_) -> #{balance => 2} end),
    ?assertMatch(#{ae := 2, stale := false}, managed(false)),
    Reader ! release,
    receive
        {first, Result} -> ?assertMatch(#{ae := 1, stale := true}, Result)
    after 1000 -> error(no_reply)
    end,
    ?assertMatch(#{ae := 2, stale := false}, managed(false)),
    ?assertEqual(2, meck:num_calls(damage_ae, get_ae_balance, 1)).
