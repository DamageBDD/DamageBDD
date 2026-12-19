%% Exercise both HTTP representations against the same isolated wallet read.
-module(damage_accounts_balance_tests).
-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"ak_Account">>).
-define(MANAGED, #{auth_type => browser_session, auth_mode => custodial}).
-define(HISTORY, {<<"include_sessions">>, <<"true">>}).
-define(REFRESH, {<<"refresh">>, <<"true">>}).
-define(LARGE, 9007199254740993123).

balance_routes_test_() ->
    {setup, fun setup/0, fun cleanup/1, [
        fun managed_representations/0,
        fun session_history_opt_in/0,
        fun public_routes/0,
        fun partial_read/0,
        fun ledger_invalidation/0,
        fun node_readiness_and_balances/0,
        fun locked_node/0
    ]}.

setup() ->
    Modules = [cowboy_req, damage_balance_cache, damage_utils, secrets, damage_cln],
    lists:foreach(fun(M) -> meck:new(M, [non_strict]) end, Modules),
    meck:expect(cowboy_req, parse_qs, fun(#{query := Query}) -> Query end),
    meck:expect(cowboy_req, set_resp_header, fun(K, V, Req) -> Req#{K => V} end),
    meck:expect(cowboy_req, reply, fun(Code, Headers, Json, Req) ->
        Req#{status => Code, headers => Headers, body => jsx:decode(Json, [return_maps])}
    end),
    meck:expect(damage_utils, to_bin, fun(B) when is_binary(B) -> B end),
    Modules.

cleanup(Modules) ->
    lists:foreach(fun meck:unload/1, Modules).

snapshot() ->
    #{address => ?ACCOUNT, status => <<"ok">>, updated_at_ms => 12345, stale => false,
        damage => 0, damage_raw => <<"0">>, ae => ?LARGE, ae_raw => integer_to_binary(?LARGE),
        balance_msat => ?LARGE, balance_msat_raw => integer_to_binary(?LARGE),
        ledger_ct => <<"ct_ledger">>, configured => true, session_count => 1,
        nwc_sessions => [#{balance_msat => ?LARGE}]}.

read(Action, Auth, Query, Mode, Force, Snapshot) ->
    meck:expect(damage_balance_cache, wallet_snapshot, fun(Account, Scope, Refresh) ->
        ?assertEqual({?ACCOUNT, Mode, Force}, {Account, Scope, Refresh}),
        Snapshot
    end),
    State = Auth#{action => Action, public_key => ?ACCOUNT},
    {Json, Req, State} = damage_accounts:to_json(#{query => Query}, State),
    ?assertMatch(#{<<"cache-control">> := <<"no-store">>, <<"pragma">> := <<"no-cache">>}, Req),
    jsx:decode(Json, [return_maps]).

managed_representations() ->
    Flat = read(balance, ?MANAGED, [?REFRESH, {<<"pubkey">>, <<"ak_Other">>}],
        managed, true, snapshot()),
    ?assertMatch(#{<<"damage">> := 0, <<"damage_decimals">> := 8,
        <<"ae_raw">> := <<"9007199254740993123">>,
        <<"balance_msat_raw">> := <<"9007199254740993123">>}, Flat),
    ?assertEqual(#{}, maps:with([<<"sessions">>, <<"nwc_sessions">>, <<"ledger_ct">>], Flat)),
    Nested = read(wallet, ?MANAGED, [?HISTORY], managed, false, snapshot()),
    ?assertMatch(#{<<"status">> := <<"ok">>, <<"updated_at">> := 12, <<"balances">> := #{
        <<"damage">> := #{<<"available">> := true, <<"amount">> := <<"0">>},
        <<"ae">> := #{<<"amount">> := <<"9007199254740993123">>, <<"decimals">> := 18},
        <<"lightning">> := #{<<"amount_msat">> := <<"9007199254740993123">>,
            <<"amount_sat">> := <<"9007199254740993">>, <<"session_count">> := 1}
    }}, Nested),
    ?assertEqual(nomatch, binary:match(jsx:encode(Nested), <<"sessions">>)).

session_history_opt_in() ->
    With = read(balance, ?MANAGED, [?HISTORY], managed, false, snapshot()),
    ?assertMatch(#{<<"sessions">> := [#{<<"balance_msat">> := <<"9007199254740993123">>}]}, With),
    ?assertEqual(#{}, maps:with([<<"nwc_sessions">>, <<"ledger_ct">>], With)),
    Legacy = read(balance, #{}, [?HISTORY], managed, false, snapshot()),
    ?assertNot(maps:is_key(<<"sessions">>, Legacy)).

public_routes() ->
    Public = maps:without([ledger_ct, configured, session_count, nwc_sessions], snapshot()),
    Snapshot = Public#{balance_msat => null, balance_msat_raw => null, sats_available => false},
    lists:foreach(fun(Auth) ->
        Flat = read(balance, Auth, [?HISTORY], public, false, Snapshot),
        ?assertMatch(#{<<"balance_msat">> := null, <<"sats_available">> := false}, Flat),
        ?assertNot(maps:is_key(<<"sessions">>, Flat)),
        Nested = read(wallet, Auth, [?REFRESH], public, true, Snapshot),
        ?assertMatch(#{<<"status">> := <<"partial">>, <<"balances">> := #{
            <<"lightning">> := #{<<"available">> := false, <<"amount">> := null},
            <<"damage">> := #{<<"source">> := <<"public_chain">>}
        }}, Nested)
    end, [#{auth_mode => wallet, auth_type => browser_session}, #{access_token => <<"ae1.agent">>}]).

partial_read() ->
    Partial = (snapshot())#{ae => null, ae_raw => null, stale => true},
    ?assertMatch(#{<<"status">> := <<"partial">>, <<"stale">> := true, <<"balances">> := #{
        <<"ae">> := #{<<"available">> := false, <<"amount">> := null},
        <<"damage">> := #{<<"available">> := true, <<"amount">> := <<"0">>}
    }}, read(wallet, ?MANAGED, [], managed, false, Partial)).

ledger_invalidation() ->
    meck:expect(damage_balance_cache, invalidate_wallet, fun(?ACCOUNT) -> ok end),
    ok = damage_nwc_balance_cache:put(?ACCOUNT, #{}),
    ok = damage_nwc_balance_cache:invalidate(binary_to_list(?ACCOUNT)),
    ?assertEqual(miss, damage_nwc_balance_cache:get(?ACCOUNT)),
    ?assert(meck:called(damage_balance_cache, invalidate_wallet, [?ACCOUNT])).

node_readiness_and_balances() ->
    meck:expect(secrets, node_keypair, fun() -> #{public_key => ?ACCOUNT, private_key => test} end),
    meck:expect(damage_balance_cache, wallet_snapshot, fun(?ACCOUNT, public, true) ->
        #{damage_raw => <<"1">>, damage_display => 0.00000001, ae_raw => null, ae_display => null,
            nwc_sessions => [#{}], balance_msat => 999}
    end),
    meck:expect(damage_cln, get_node_balance, fun() -> #{total_msat => 1234} end),
    meck:reset(damage_balance_cache),
    State = #{action => node_balances},
    {Ready, _, State} = damage_http:to_json(#{query => [{<<"status_only">>, <<"true">>}]}, State),
    ?assertEqual(#{<<"public_key">> => ?ACCOUNT, <<"ok">> => true}, jsx:decode(Ready, [return_maps])),
    ?assertEqual(0, meck:num_calls(damage_balance_cache, wallet_snapshot, 3)),
    ?assertEqual(0, meck:num_calls(damage_cln, get_node_balance, 0)),
    {Json, Req, State} = damage_http:to_json(#{query => [?REFRESH]}, State),
    ?assertMatch(#{<<"cache-control">> := <<"no-store">>}, Req),
    Data = jsx:decode(Json, [return_maps]),
    ?assertMatch(#{<<"ok">> := true, <<"damage_raw">> := <<"1">>, <<"ae_balance">> := null,
        <<"btc_balance">> := #{<<"total_msat">> := 1234}}, Data),
    ?assertEqual(#{}, maps:with([<<"nwc_sessions">>, <<"balance_msat">>, <<"private_key">>], Data)).

locked_node() ->
    meck:expect(secrets, node_keypair, fun() -> {error, node_locked} end),
    ?assertMatch({stop, #{status := 503, body := #{<<"error">> := <<"NODE_SECRETS_LOCKED">>}}, _},
        damage_http:to_json(#{query => [{<<"status_only">>, <<"true">>}]}, #{action => node_balances})).
