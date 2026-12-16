%% Isolated service test. Real Gherkin, step metering, signed FATE calldata,
%% report metadata and receipt store. No network or production wallet.
-module(damage_wallet_verification_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("damage.hrl").
-export([setup/0, cleanup/1, balance/1]).

-define(W, damage_wallet_verification).
-define(R, damage_wallet_receipts).
-define(FEATURE, <<"Feature: Wallet test\n  Scenario: One step\n    When I wait \"0\" seconds\n">>).

wallet_flow_test_() ->
    {timeout, 60, fun() ->
        State = setup(),
        try exercise() after cleanup(State) end
    end}.

setup() ->
    Dir = filename:join("/tmp", "damage-wallet-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    Env = [{state_dir, Dir}, {runs_dir, filename:join(Dir, "runs")},
           {wallet_verification_enabled, true}, {api_url, "https://wallet.invalid"},
           {damage_token_contract, ?DAMAGE_TOKEN_CONTRACT}],
    Prev = [{K, application:get_env(damage, K)} || {K, _} <- Env],
    [application:set_env(damage, K, V) || {K, V} <- Env],
    Mods = [damage_balance_cache, damage_ae, secrets, damage_context_store, formatter,
            damage_ipfs, damage_analytics_store, damage_webhooks, damage_ntfy_events,
            damage_release, vanillae_man, prometheus_counter, prometheus_gauge],
    [ok = meck:new(M, [non_strict, no_link]) || M <- Mods],
    ok = meck:new(damage_context, [passthrough, no_link]),
    ok = meck:expect(prometheus_counter, inc, fun(_,_) -> ok end),
    ok = meck:expect(prometheus_gauge, inc, fun(_,_) -> ok end),
    ok = meck:expect(secrets, node_keypair, fun() -> #{public_key => node_address()} end),
    ok = meck:expect(vanillae_man, network_id, fun() -> "ae_mainnet" end),
    ok = meck:expect(damage_context_store, freeze_snapshot,
        fun(#{kind := node}) -> {ok, #{version => 1, entries => #{}}} end),
    ok = meck:expect(damage_context, publish_run_proof, fun(_, _) ->
        {ok, #{hash => <<"proof">>, uri => <<"ipfs://proof">>, url => <<"proof">>}}
    end),
    ok = meck:expect(formatter, format, fun(_,_,_) -> ok end),
    ok = meck:expect(damage_release, info, fun() -> #{} end),
    ok = meck:expect(damage_ntfy_events, run, fun(_,_) -> ok end),
    ok = meck:expect(damage_webhooks, trigger_webhooks, fun(_) -> ok end),
    ok = meck:expect(damage_ipfs, add, fun({directory, Path}) ->
        {ok, Meta} = file:read_file(filename:join(Path, "run.meta")),
        #{<<"run_id">> := Id} = jsx:decode(Meta, [return_maps]),
        DirName = list_to_binary(string:trim(Path, leading, "/")),
        {ok, [#{<<"Hash">> => <<"QmMockReportForLocalTest">>, <<"Name">> => DirName},
              #{<<"Hash">> => <<"QmMockFeatureForLocalTest">>,
                <<"Name">> => <<DirName/binary,"/",Id/binary,".feature">>}]}
    end),
    ok = meck:expect(damage_ae, prepare_wallet_spend, fun prepare/5),
    ok = meck:expect(damage_ae, submit_wallet_spend, fun submit/8),
    ok = meck:expect(damage_balance_cache, invalidate, fun(_) -> ok end),
    balance(0),
    {ok, _} = ?R:start_link(),
    {Dir, Prev, [damage_context | Mods]}.

cleanup({Dir, Prev, Mods}) ->
    ok = gen_server:stop(?R),
    [meck:unload(M) || M <- Mods],
    [case Value of
        undefined -> application:unset_env(damage, K);
        {ok, V} -> application:set_env(damage, K, V)
    end || {K, Value} <- Prev],
    ok = file:del_dir_r(Dir).

node_address() -> aeser_api_encoder:encode(account_pubkey, <<2:256>>).
balance(N) -> meck:expect(damage_balance_cache, read_token_balance, fun(_) -> {ok, N} end).

prepare(A, Node, Hits, Sha, Id) ->
    {account_pubkey, Pub} = aeser_api_encoder:decode(Node),
    {ok, Data} = aeb_fate_abi:create_calldata("spend", [{address, Pub}, Hits, Sha, Id]),
    vanillae:contract_call_with_ttl(A, 1, 70000, 1000000000, 1000000000000000, 0,
        ?DAMAGE_TOKEN_CONTRACT, Data, 1397003).

submit(A, Node, Hits, Sha, Id, Tx, Sig, Before) ->
    {ok, Tx} = prepare(A, Node, Hits, Sha, Id),
    {transaction, Raw} = aeser_api_encoder:decode(Tx),
    {account_pubkey, Pub} = aeser_api_encoder:decode(A),
    case crypto:verify(eddsa, none, <<"ae_mainnet-inner_tx", Raw/binary>>, Sig, [Pub, ed25519]) of
        false -> {not_submitted, invalid_signature};
        true ->
            Hash = aeser_api_encoder:encode(tx_hash, crypto:hash(sha256, Raw)),
            ok = Before(Hash),
            {202, #{settlement_status := pending, tx_hash := Hash}} = ?W:receipt(A, Id),
            {confirmed, Hash}
    end.

sign(#{unsigned_tx := Tx}, Priv) ->
    {transaction, Raw} = aeser_api_encoder:decode(Tx),
    crypto:sign(eddsa, none, <<"ae_mainnet-inner_tx", Raw/binary>>, [Priv, ed25519]).

exercise() ->
    {Pub, Priv} = crypto:generate_key(eddsa, ed25519),
    A = aeser_api_encoder:encode(account_pubkey, Pub),
    Other = aeser_api_encoder:encode(account_pubkey, <<3:256>>),
    application:set_env(damage, wallet_verification_enabled, false),
    ?assertThrow({wallet_error, 503, wallet_verification_disabled}, ?W:quote(A, ?FEATURE)),
    application:set_env(damage, wallet_verification_enabled, true),
    ?assertThrow({wallet_error, 422, invalid_feature}, ?W:quote(A, <<"invalid">>)),
    {402, Funding} = ?W:quote(A, ?FEATURE),
    ?assertMatch(#{address := A, funding_address := A, shortfall_atomic := <<"100000000">>}, Funding),
    ?assertNot(maps:is_key(unsigned_tx, Funding)),
    ?assertNot(meck:called(damage_ae, prepare_wallet_spend, '_')),
    ?assertNot(meck:called(damage_ipfs, add, '_')),
    ok = meck:expect(damage_balance_cache, read_token_balance, fun(_) -> unavailable end),
    ?assertMatch({503, #{error := damage_balance_unavailable}}, ?W:quote(A, ?FEATURE)),
    balance(500000000),
    {200, #{quote_id := Bad}} = ?W:quote(A, ?FEATURE),
    ?assertMatch({409, _}, ?W:execute(A, Bad, ?FEATURE, <<0:512>>)),
    {200, #{quote_id := Changed} = Before} = ?W:quote(A, ?FEATURE),
    meck:expect(damage_context_store, freeze_snapshot,
        fun(#{kind := node}) -> {ok, #{version => 2, entries => #{}}} end),
    ?assertMatch({409, #{error := quote_changed}}, ?W:execute(A, Changed, ?FEATURE, sign(Before, Priv))),
    {200, #{quote_id := Id} = Q} = ?W:quote(A, ?FEATURE),
    Sig = sign(Q, Priv),
    ?assertMatch({409, _}, ?W:execute(Other, Id, ?FEATURE, Sig)),
    ?assertMatch({409, _}, ?W:execute(A, Id, <<?FEATURE/binary,"\n">>, Sig)),
    ?assertNot(meck:called(damage_ipfs, add, '_')),
    Paid = ?W:execute(A, Id, ?FEATURE, Sig),
    ?assertMatch({200, #{status := ok, result := success, settlement_status := confirmed,
        address := A, quote_id := Id, report_hash := <<"QmMockReportForLocalTest">>}}, Paid),
    ?assertEqual(Paid, ?W:execute(A, Id, ?FEATURE, Sig)),
    ?assertEqual(1, meck:num_calls(damage_ipfs, add, '_')),
    ?assertNot(meck:called(damage_ae, spend, '_')),
    ?assertNot(meck:called(damage_ae, confirm_spend, '_')),
    ?assertNot(meck:called(damage_ae, get_wallet_proc, '_')),
    ok = gen_server:stop(?R),
    {ok, _} = ?R:start_link(),
    ?assertEqual(Paid, ?W:receipt(A, Id)),
    ?assertMatch({404, _}, ?W:receipt(Other, Id)),
    Fail = <<"Feature: Failure\n  Scenario: No response\n    Then the response status must be \"200\"\n">>,
    {200, #{quote_id := Failed} = FQ} = ?W:quote(A, Fail),
    ?assertMatch({400, #{status := failed, settlement_status := confirmed, result := fail,
                         report_hash := _}}, ?W:execute(A, Failed, Fail, sign(FQ, Priv))),
    {200, #{quote_id := Uncertain} = U} = ?W:quote(A, ?FEATURE),
    ok = meck:expect(damage_ae, submit_wallet_spend, fun(_,_,_,_,_,_,_,Write) ->
        ok = Write(<<"th_mock">>), {uncertain, <<"th_mock">>, timeout}
    end),
    Pending = ?W:execute(A, Uncertain, ?FEATURE, sign(U, Priv)),
    ?assertMatch({202, #{settlement_status := pending, retry_feature := false}}, Pending),
    ?assertEqual(Pending, ?W:execute(A, Uncertain, ?FEATURE, sign(U, Priv))),
    ?assertEqual(2, meck:num_calls(damage_ipfs, add, '_')),
    ?assertEqual(2, meck:num_calls(prometheus_counter, inc, 2)),
    atomic_claim(A).

atomic_claim(A) ->
    Sha = binary:copy(<<"b">>, 64),
    Id = binary:copy(<<"c">>, 64),
    Q = #{address => A, quote_id => Id, feature_sha256 => Sha},
    ok = ?R:offer(Q#{expires_at => erlang:system_time(second) - 1}),
    ?assertEqual(unavailable, ?R:claim(A, Id, Sha)),
    ok = ?R:offer(Q#{expires_at => erlang:system_time(second) + 30}),
    Me = self(),
    [spawn(fun() -> Me ! {claimed, ?R:claim(A, Id, Sha)} end) || _ <- lists:seq(1, 16)],
    Results = [receive {claimed, R} -> R after 1000 -> timeout end || _ <- lists:seq(1, 16)],
    ?assertEqual(1, length([ok || {ok, _} <- Results])),
    ?assertEqual(15, length([ok || unavailable <- Results])).

%% The web API must derive the funding destination from the bearer and
%% reject extra controls, even if the request is otherwise authenticated.
http_wallet_test_() ->
    {timeout, 60, fun() ->
        {ok, _} = application:ensure_all_started(cowboy),
        {ok, _} = application:ensure_all_started(inets),
        State = setup(),
        Ref = make_ref(),
        {ok, Auth} = damage_browser_auth:start_link(),
        Handler = damage_wallet_verify_http,
        Dispatch = cowboy_router:compile([{'_', [
            {"/accounts/wallet/quote", Handler, #{action => quote}},
            {"/accounts/wallet/execute", Handler, #{action => execute}},
            {"/accounts/wallet/receipt/:quote_id", Handler, #{action => receipt}}
        ]}]),
        try
            {ok, _} = cowboy:start_clear(Ref, #{socket_opts => [{ip, {127,0,0,1}}, {port, 0}]},
                #{env => #{dispatch => Dispatch}}),
            Base = "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(Ref)) ++ "/accounts/wallet/",
            #{public := Pub, secret := Key} = enacl:sign_keypair(),
            A = aeser_api_encoder:encode(account_pubkey, Pub),
            {ok, Token} = damage_access_token:generate_access_token(#{public_key => A, private_key => Key}),
            Header = [{"authorization", "Bearer " ++ binary_to_list(Token)}],
            Body = #{feature => ?FEATURE},
            ?assertMatch({401, _}, request(Base, "quote", [], Body)),
            ?assertMatch({401, _}, request(Base, "quote", [{"cookie","sessionid=" ++ binary_to_list(Token)}], Body)),
            ?assertMatch({400, _}, request(Base, "quote", Header, Body#{address => node_address()})),
            ?assertMatch({400, _}, request(Base, "execute", Header, Body#{signed_tx => <<"tx_fake">>})),
            ?assertMatch({402, #{<<"funding_address">> := A}}, request(Base, "quote", Header, Body)),
            %% A real browser proof can quote and read the same wallet's
            %% receipt. The sign-in signature cannot authorise a payment.
            {Session, LoginSig} = wallet_session(A, Key),
            Browser = [{"authorization", "Bearer " ++ binary_to_list(Session)}],
            ?assertMatch({402, #{<<"funding_address">> := A}}, request(Base, "quote", Browser, Body)),
            {ok, Managed, _} = damage_browser_auth:issue(A, custodial, <<"test@example.invalid">>),
            ManagedHeader = [{"authorization", "Bearer " ++ binary_to_list(Managed)}],
            ?assertMatch({401, _}, request(Base, "quote", ManagedHeader, Body)),
            balance(300000000),
            {200, #{<<"quote_id">> := NoPay}} = request(Base, "quote", Browser, Body),
            ?assertMatch({409, #{<<"settlement_status">> := <<"not_submitted">>}},
                request(Base, "execute", Browser, Body#{quote_id => NoPay, signature => LoginSig})),
            ?assertNot(meck:called(damage_ipfs, add, '_')),
            {200, #{<<"unsigned_tx">> := Tx, <<"quote_id">> := Id}} = request(Base, "quote", Header, Body),
            Sig = binary:encode_hex(sign(#{unsigned_tx => Tx}, binary:part(Key, 0, 32))),
            Signed = Body#{quote_id => Id, signature => Sig},
            Paid = request(Base, "execute", Header, Signed),
            ?assertMatch({200, #{<<"status">> := <<"ok">>, <<"settlement_status">> := <<"confirmed">>}}, Paid),
            ?assertEqual(Paid, request(Base, "execute", Header, Signed)),
            ?assertEqual(Paid, request(Base, "receipt/" ++ binary_to_list(Id), Header, undefined)),
            ?assertEqual(Paid, request(Base, "receipt/" ++ binary_to_list(Id), Browser, undefined)),
            ok = damage_browser_auth:revoke(Session),
            ?assertMatch({401, _}, request(Base, "receipt/" ++ binary_to_list(Id), Browser, undefined)),
            ?assertEqual(1, meck:num_calls(damage_ae, submit_wallet_spend, [A, '_', '_', '_', Id, '_', '_', '_'])),
            ?assertEqual(1, meck:num_calls(damage_ipfs, add, 1))
        after
            cowboy:stop_listener(Ref),
            gen_server:stop(Auth),
            cleanup(State)
        end
    end}.

wallet_session(A, Key) ->
    Origin = <<"https://wallet.invalid">>,
    Binding = crypto:strong_rand_bytes(32),
    {ok, #{challenge_id := Id, message := Message}} =
        damage_browser_auth:challenge(A, Origin, Binding, peer),
    Prefix = <<"aeternity Signed Message:\n">>,
    Size = byte_size(Message),
    true = Size >= 253 andalso Size =< 65535,
    {ok, Hash} = eblake2:blake2b(32,
        <<(byte_size(Prefix)), Prefix/binary, 253, Size:16/little, Message/binary>>),
    Sig = binary:encode_hex(enacl:sign_detached(Hash, Key)),
    {ok, Session, #{address := A, mode := wallet}} =
        damage_browser_auth:verify(Id, Sig, Origin, Binding),
    {Session, Sig}.

request(Base, Path, Headers, Body) ->
    {Method, Req} = case Body of
        undefined -> {get, {Base ++ Path, Headers}};
        _ -> {post, {Base ++ Path, Headers, "application/json", jsx:encode(Body)}}
    end,
    {ok, {{_, Status, _}, H, Data}} = httpc:request(Method, Req, [{timeout, 10000}], [{body_format, binary}]),
    ?assertEqual("no-store", proplists:get_value("cache-control", H)),
    {Status, jsx:decode(Data, [return_maps])}.
