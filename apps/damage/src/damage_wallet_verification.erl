%% A wallet login authorises quotation. Only a fresh signature over the exact
%% inner DAMAGE call authorises a fixed-price, single, prepaid verification.
-module(damage_wallet_verification).
-include_lib("damage.hrl").
-export([quote/2, execute/4, receipt/2, enabled/0]).

enabled() -> application:get_env(damage, wallet_verification_enabled, false) =:= true.

quote(Address, Feature) ->
    {Terms, _Context} = preview(Address, Feature),
    #{node_address := Node, cost_atomic := Amount, feature_sha256 := Sha} = Terms,
    Cost = binary_to_integer(Amount),
    case damage_balance_cache:read_token_balance(Address) of
        {ok, Balance} when is_integer(Balance), Balance >= 0, Balance < Cost ->
            {402, (public(Terms))#{
                status => funding_required, funding_address => Address,
                balance_atomic => integer_to_binary(Balance),
                shortfall_atomic => integer_to_binary(Cost - Balance)
            }};
        {ok, Balance} when is_integer(Balance), Balance >= Cost ->
            Id = binary:encode_hex(crypto:strong_rand_bytes(32), lowercase),
            case damage_ae:prepare_wallet_spend(Address, Node, Cost, Sha, Id) of
                {ok, <<"tx_", _/binary>> = Tx} ->
                    Q = Terms#{quote_id => Id, unsigned_tx => Tx,
                        expires_at => erlang:system_time(second) + 300},
                    case damage_wallet_receipts:offer(Q) of
                        ok -> {200, (public(Q))#{status => ready, unsigned_tx => Tx,
                            expires_at => maps:get(expires_at, Q)}};
                        full -> problem(429, too_many_quotes)
                    end;
                _ -> problem(503, payment_preparation_unavailable)
            end;
        _ -> problem(503, damage_balance_unavailable)
    end.

%% Never use the managed account's private context, NWC ledger or signing key.
%% The caller supplies no roles, runtime variables, extra scopes or concurrency.
preview(Address, Feature) ->
    require(enabled(), 503, wallet_verification_disabled),
    require(not damage_auth:is_tax_admin_account(Address), 403, privileged_wallet),
    Network = iolist_to_binary(vanillae:network_id()),
    Token = iolist_to_binary(application:get_env(damage, damage_token_contract, ?DAMAGE_TOKEN_CONTRACT)),
    require(Network =:= <<"ae_mainnet">> andalso Token =:= list_to_binary(?DAMAGE_TOKEN_CONTRACT),
        503, wallet_network_mismatch),
    Principal = #{public_key => Address, auth_mode => wallet, authenticated => true,
        node_admin => false, tax_admin => false, stream => nostream, concurrency => 1},
    Catalog = damage_bdd_catalog:snapshot(Principal),
    case damage_bdd_validator:validate(Feature, Catalog) of
        #{valid := true} -> ok;
        _ -> throw({wallet_error, 422, invalid_feature})
    end,
    Context = damage_context:effective_context(undefined, Principal),
    #{node_public_key := Node, context_proofs := Proofs} = Context,
    require(Node =/= Address andalso damage_browser_auth:valid_address(Node), 403, invalid_payer),
    Cost = estimate(Feature, Context),
    {#{address => Address, node_address => Node, network_id => Network, token_contract => Token,
        feature_sha256 => damage_verification_catalog:sha256(Feature),
        cost_atomic => integer_to_binary(Cost), decimals => ?DAMAGE_DECIMALS,
        context_sha256 => damage_verification_catalog:fingerprint(#{proofs => Proofs}),
        catalog_revision => maps:get(revision, Catalog),
        runner_revision => damage_verification_runner:revision()}, Context}.

%% Use the normal step_dry metering, without publishing a preview to IPFS,
%% firing webhooks or producing an apparent execution receipt.
estimate(Feature, Context) ->
    {Line, Tags, Name, Description, Background, Scenarios} = case egherkin:parse(Feature) of
        {ok, AST} -> AST;
        AST -> AST
    end,
    Config = [{dry_run, true}, {public_key, maps:get(public_key, Context)},
        {concurrency, 1}, {formatters, []},
        {strict_no_catchall, application:get_env(damage, strict_no_catchall, true)}],
    case damage:execute_feature(Config, Context#{cost => 0}, Name, Line, Tags,
        Description, Background, Scenarios) of
        #{fail := _} -> throw({wallet_error, 422, preview_failed});
        #{cost := N} when is_number(N), N > 0, N < 9007199254740992 -> ceil(N);
        _ -> throw({wallet_error, 422, invalid_cost})
    end.

public(Q) -> maps:with([address, node_address, network_id, token_contract, feature_sha256,
    cost_atomic, decimals, quote_id], Q).

execute(Address, Id, Feature, Signature) ->
    Sha = damage_verification_catalog:sha256(Feature),
    case damage_wallet_receipts:claim(Address, Id, Sha) of
        unavailable ->
            case damage_wallet_receipts:lookup(Address, Id) of
                {ok, #{feature_sha256 := Sha} = R} -> response(R);
                _ -> problem(409, quote_expired_changed_or_used)
            end;
        {ok, Q} ->
            %% The job must survive an HTTP timeout. Redaction references and the
            %% frozen execution context belong to this one worker.
            {Pid, Ref} = spawn_monitor(fun() ->
                Response = try submit(Q, Feature, Signature)
                catch
                    throw:{wallet_error, Code, Error} -> problem(Code, Error);
                    _:_ -> unknown(Q)
                end,
                exit({wallet_response, Response})
            end),
            receive
                {'DOWN', Ref, process, Pid, {wallet_response, Result}} -> Result;
                {'DOWN', Ref, process, Pid, _} -> unknown(Q)
            after 90000 ->
                demonitor(Ref, [flush]),
                unknown(Q)
            end
    end.

submit(#{address := Address, quote_id := Id, unsigned_tx := Tx, expires_at := Expires,
         node_address := Node, feature_sha256 := Sha, cost_atomic := Amount} = Q, Feature, Sig) ->
    {Checked, Context} = preview(Address, Feature),
    require(Checked =:= maps:without([quote_id, unsigned_tx, expires_at], Q), 409, quote_changed),
    require(erlang:system_time(second) < Expires, 409, quote_expired),
    Pending = (public(Q))#{status => pending, settlement_status => pending, retry_feature => false},
    Checkpoint = fun(Hash) ->
        case enabled() andalso erlang:system_time(second) < Expires of
            true -> damage_wallet_receipts:save(Pending#{tx_hash => Hash});
            false -> error
        end
    end,
    case damage_ae:submit_wallet_spend(Address, Node, binary_to_integer(Amount), Sha, Id,
                                      Tx, Sig, Checkpoint) of
        {confirmed, <<"th_", _/binary>> = Hash} ->
            Paid = Pending#{tx_hash => Hash, settlement_status => confirmed},
            ok = damage_wallet_receipts:save(Paid),
            run_paid(Paid, Context, Feature);
        {rejected, Hash} ->
            finish(Pending#{tx_hash => Hash, status => rejected, settlement_status => rejected});
        {not_submitted, _} ->
            {409, Pending#{status => rejected, settlement_status => not_submitted,
                           error => payment_not_submitted}};
        {uncertain, Hash, _} when is_binary(Hash) -> finish(Pending#{tx_hash => Hash});
        _ -> unknown(Q)
    end.

run_paid(#{quote_id := Id, address := Address, tx_hash := Hash} = Paid, Context, Feature) ->
    %% Server-only config. Never let external JSON select a settlement mode.
    Config = damage_config:get_default_config([{public_key, Address}, {concurrency, 1},
        {settlement, wallet_prepaid}, {defer_summary, true},
        {run_id, binary_to_list(<<"wallet-", Id/binary>>)}]),
    try damage_http:execute_bdd_once(Config, Context#{cost => 0}, Feature) of
        {Code, #{report_hash := Report, dry_run := false, public_key := Address} = Record}
            when (Code =:= 200 orelse Code =:= 400), is_binary(Report), byte_size(Report) > 0 ->
            try damage_analytics_store:settle_run(Record, Hash, chain_confirmed) catch _:_ -> ok end,
            Evidence = maps:with([report_hash, run_id, feature_hash, context_ipfs_hash], Record),
            R = maps:merge(Paid, Evidence),
            case {Code, maps:get(status, Record), maps:get(result, Record, undefined)} of
                {200, <<"ok">>, Success} when Success =:= <<"success">>; Success =:= success;
                                                  Success =:= "success" ->
                    finish(R#{status => ok, result => success});
                _ -> finish(R#{status => failed, result => fail})
            end;
        _ -> finish(Paid#{status => indeterminate, error => report_unavailable})
    catch
        _:_ -> finish(Paid#{status => indeterminate, error => run_unconfirmed})
    end.

finish(R) ->
    ok = damage_wallet_receipts:save(R),
    response(R).

receipt(Address, Id) ->
    case damage_wallet_receipts:lookup(Address, Id) of
        {ok, R} -> response(R);
        missing -> problem(404, receipt_not_found)
    end.

unknown(Q) ->
    try receipt(maps:get(address, Q), maps:get(quote_id, Q)) of
        {404, _} -> pending(Q);
        Result -> Result
    catch _:_ -> pending(Q)
    end.
pending(Q) ->
    {202, (public(Q))#{status => indeterminate, settlement_status => pending, retry_feature => false}}.

response(#{status := ok} = R) -> {200, R};
response(#{status := failed} = R) -> {400, R};
response(#{status := rejected} = R) -> {409, R};
response(R) -> {202, R}.

require(true, _, _) -> ok;
require(false, Code, Error) -> throw({wallet_error, Code, Error}).
problem(Code, Error) -> {Code, #{status => error, error => Error}}.
