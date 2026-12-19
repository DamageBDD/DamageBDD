-module(damage_node_wallet_balance_tests).
-include_lib("eunit/include/eunit.hrl").

-define(ACCOUNT, <<"ak_NodeWallet">>).
-define(OTHER, <<"ak_SignedInAdmin">>).
-define(TOKEN, <<"ct_ConfiguredToken">>).

wallet_damage_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [
        fun exact_node_balance/0, fun empty_holder/0, fun invalid_index_reply/0,
        fun unavailable_balance/0, fun lookup_crash_preserves_address/0, fun locked_identity/0, fun admin_required/0
    ]}.

setup() ->
    Old = application:get_env(damage, damage_token_contract),
    ok = application:set_env(damage, damage_token_contract, ?TOKEN),
    lists:foreach(fun(M) -> meck:new(M, [non_strict]) end,
        [cowboy_req, damage_http, secrets, damage_ae, gun]),
    meck:expect(secrets, node_wallet_address, fun() -> {ok, ?ACCOUNT} end),
    meck:expect(damage_ae, get_ae_mdw_node, fun() -> {ok, self(), "/mdw/"} end),
    meck:expect(gun, get, fun(_, Path, _) ->
        <<"/mdw/v3/aex9/ct_ConfiguredToken/balances/ak_NodeWallet">> = iolist_to_binary(Path),
        make_ref()
    end),
    meck:expect(gun, close, fun(_) -> ok end),
    meck:expect(damage_ae, contract_path, fun(damage, Source) -> Source end),
    meck:expect(cowboy_req, reply, fun(Status, Headers, Body, _Req) ->
        <<"no-store">> = maps:get(<<"cache-control">>, Headers),
        {Status, jsx:decode(Body, [return_maps])}
    end),
    Old.

cleanup(Old) ->
    lists:foreach(fun meck:unload/1, [cowboy_req, damage_http, secrets, damage_ae, gun]),
    case Old of
        undefined -> application:unset_env(damage, damage_token_contract);
        {ok, V} -> application:set_env(damage, damage_token_contract, V)
    end.

get_balance() ->
    State = #{action => wallet_damage, node_admin => true, public_key => ?OTHER},
    {stop, Result, State} = damage_node_wallet_http:to_json(#{}, State),
    Result.

indexed(Status, Body) ->
    meck:expect(gun, await, fun(_, _, _) -> {response, nofin, Status, []} end),
    meck:expect(gun, await_body, fun(_, _, _) -> {ok, jsx:encode(Body)} end).

dry_return(Value) ->
    meck:expect(damage_ae, contract_call_dry,
        fun(#{public_key := ?ACCOUNT, private_key := undefined}, "ct_ConfiguredToken", _,
                "balance", ["ak_NodeWallet"]) -> Value end).

exact_node_balance() ->
    lists:foreach(fun({WireAmount, N}) ->
        indexed(200, #{account => ?ACCOUNT, contract => ?TOKEN, amount => WireAmount}),
        {200, Result} = get_balance(),
        ?assertMatch(#{<<"ok">> := true, <<"account">> := ?ACCOUNT,
            <<"decimals">> := 8, <<"observed_at">> := <<_/binary>>}, Result),
        ?assertEqual(integer_to_binary(N), maps:get(<<"balance_base_units">>, Result))
    end, [{0, 0}, {9007199254740993123, 9007199254740993123},
          {<<"9007199254740993123">>, 9007199254740993123}]),
    ?assertEqual(0, meck:num_calls(damage_ae, contract_call_dry, '_')).

empty_holder() ->
    indexed(404, #{}),
    dry_return(#{"return_type" => "ok", "return_value" => {variant, [0, 1], 0, {}}}),
    ?assertMatch({200, #{<<"ok">> := true, <<"balance_base_units">> := <<"0">>}}, get_balance()).

invalid_index_reply() ->
    dry_return(#{"return_type" => "ok", "return_value" => {variant, [0, 1], 1, {41}}}),
    lists:foreach(fun(Record) ->
        indexed(200, Record),
        ?assertMatch({200, #{<<"balance_base_units">> := <<"41">>}}, get_balance())
    end, [
        #{account => ?OTHER, contract => ?TOKEN, amount => 12},
        #{account => ?ACCOUNT, contract => <<"ct_other">>, amount => 12},
        #{account => ?ACCOUNT, contract => ?TOKEN, amount => null},
        #{account => ?ACCOUNT, contract => ?TOKEN, amount => <<"1.5">>},
        #{},
        #{account => ?ACCOUNT, contract => ?TOKEN, amount => -10}
    ]).

unavailable_balance() ->
    indexed(503, #{}),
    dry_return({error, dry_run_unsupported}),
    ?assertMatch({503, #{<<"ok">> := false, <<"balance_base_units">> := null,
        <<"account">> := ?ACCOUNT}}, get_balance()).

lookup_crash_preserves_address() ->
    application:set_env(damage, damage_token_contract, [16#FFFF]),
    ?assertMatch({503, #{<<"ok">> := false, <<"balance_base_units">> := null,
        <<"account">> := ?ACCOUNT}}, get_balance()).

locked_identity() ->
    meck:expect(secrets, node_wallet_address, fun() -> {error, node_locked} end),
    ?assertMatch({503, #{<<"ok">> := false, <<"balance_base_units">> := null,
        <<"account">> := null}}, get_balance()),
    ?assertEqual(0, meck:num_calls(damage_ae, get_ae_mdw_node, '_')).

admin_required() ->
    State = #{action => wallet_damage},
    ?assertMatch({[<<"GET">>], _, _}, damage_node_wallet_http:allowed_methods(#{}, State)),
    meck:expect(damage_http, is_authorized, fun(Req, S) -> {true, Req, S} end),
    ?assertMatch({{false, _}, _, _}, damage_node_wallet_http:is_authorized(#{}, State)),
    ?assertMatch({true, _, _}, damage_node_wallet_http:is_authorized(#{}, State#{node_admin => true})).

cln_read_deadline_test() ->
    meck:new(damage_cln, [non_strict]),
    try
        meck:expect(damage_cln, status, fun() ->
            #{enabled => true, core_configured => true, cln_pool => true}
        end),
        meck:expect(damage_cln, getinfo, fun() -> #{alias => <<"Node">>} end),
        meck:expect(damage_cln, list_funds, fun() ->
            #{outputs => [#{amount_msat => 42000, reserved => false, status => <<"confirmed">>}],
                channels => []}
        end),
        meck:expect(damage_cln, list_peerchannels, fun() -> #{channels => []} end),
        meck:expect(damage_cln, feerates, fun() -> timer:sleep(1500), #{} end),
        ?assertMatch(#{wallet_state := degraded, fee_estimates := null,
            balances := #{onchain := #{source_available := true, confirmed_spendable_sats := 42}},
            sources := #{feerates := #{ok := false, kind := transport}},
            health_issues := [#{source := <<"feerates">>, code := transport}]},
            damage_node_wallet_http:wallet_get_summary(300)),
        meck:expect(damage_cln, feerates, fun() -> #{} end),
        meck:expect(damage_cln, list_funds, fun() -> timer:sleep(1500), #{} end),
        ?assertMatch(#{wallet_state := degraded, capabilities := #{send_onchain := false},
            balances := #{onchain := #{source_available := false}, lightning := #{source_available := true}}},
            damage_node_wallet_http:wallet_get_summary(300))
    after
        meck:unload(damage_cln)
    end.

cln_activity_partial_test() ->
    Mods = [damage_cln, cowboy_req],
    lists:foreach(fun(M) -> meck:new(M, [non_strict]) end, Mods),
    try
        meck:expect(cowboy_req, parse_qs, fun(_) -> [{<<"limit">>, <<"1">>}] end),
        meck:expect(cowboy_req, set_resp_header, fun(K, V, Req) -> Req#{K => V} end),
        meck:expect(damage_cln, list_transactions, fun() -> #{transactions => [#{txid => <<"t">>}]} end),
        meck:expect(damage_cln, list_pays, fun() -> #{code => 1502, message => <<"Denied">>} end),
        meck:expect(damage_cln, list_all_invoices, fun(#{page_limit := 1, order := desc}) ->
            {ok, [#{label => <<"first">>}, #{label => <<"second">>}]}
        end),
        State = #{action => wallet_activity, node_admin => true},
        {Json, Req, State} = damage_node_wallet_http:to_json(#{}, State),
        ?assertEqual(<<"private, no-store">>, maps:get(<<"cache-control">>, Req)),
        ?assertMatch(#{<<"ok">> := true, <<"onchain">> := [#{<<"txid">> := <<"t">>}],
            <<"incoming_invoices">> := [#{<<"label">> := <<"first">>}],
            <<"sources">> := #{<<"listpays">> := #{<<"ok">> := false, <<"kind">> := <<"rpc">>}}},
            jsx:decode(Json, [return_maps])),
        ?assertEqual(1, meck:num_calls(damage_cln, list_pays, 0))
    after
        lists:foreach(fun meck:unload/1, Mods)
    end.
