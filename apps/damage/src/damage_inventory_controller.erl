%% Account-isolated treasury logic. Called only by the serial native bridge.
-module(damage_inventory_controller).
-license("Apache-2.0").
-export([new_account/1,command/4,view/2,recover/1,tick/2,active/1]).
-import(damage_inventory_util,[need/2,g/2,g/3,keys/2,text/2,dec/1,fmt/1,uint/1,
    ms/0,day/0,id/0,hash/1,ceil_div/2,floor_step/2,ceil_step/2,public_action/1]).

new_account(Owner) -> #{owner => Owner,revision => 0,paused => false,halted => null,
    policy => damage_inventory_policy:default(),credentials => null,nwc_uri => null,
    venue_uid => null,wallet_id => null,snapshot => null,actions => #{},charges => [],audit => []}.
recover(A) ->
    Actions = maps:map(fun(_,P) ->
        case maps:get(state,P) of submitting -> P#{state := unknown,result => #{code => <<"restart_requires_reconciliation">>}};
            _ -> P end
    end,maps:get(actions,A)), A#{actions := Actions}.
view(A,S) ->
    C = maps:get(config,S), Owner = maps:get(owner,A),
    Actions = lists:sort(fun(X,Y)->maps:get(created_at,X) > maps:get(created_at,Y) end,maps:values(maps:get(actions,A))),
    (maps:with([owner,revision,paused,halted,policy,snapshot,audit],A))#{
      coinstore_connected => maps:get(credentials,A) =/= null,
      nwc_connected => maps:get(nwc_uri,A) =/= null,
      live_enabled => g(live,C) andalso lists:member(Owner,g(liveOwners,C)),
      auto_enabled => lists:member(Owner,g(autoOwners,C)),managed_maker_symbols => g(makerSymbols,C),
      usage => damage_inventory_policy:usage(A),actions => [public_action(P) || P <- lists:sublist(Actions,100)]}.
%% Connection-only browser surface. No node credentials, wallet hydration,
%% policy edits or execution. Connecting/rotating always pauses this owner.
command(<<"exchange_connection_status">>,I,A,_S) ->
    keys(I,[]), {exchange_connection_view(A),A};
command(<<"exchange_connect">>,I,A,S) ->
    keys(I,[<<"api_key">>,<<"api_secret">>,<<"permissions_acknowledged">>]),
    need(g(permissions_acknowledged,I,false) =:= true,permissions_acknowledgement_required),
    _ = text(g(api_key,I),256), _ = text(g(api_secret,I),512),
    {_,A1} = credentials(maps:with([<<"api_key">>,<<"api_secret">>],I),A,S),
    A2 = event(A1#{paused := true},exchange_connection_saved_paused,null),
    {exchange_connection_view(A2),A2};
command(<<"exchange_disconnect">>,I,A,S) ->
    keys(I,[]),
    {_,A1} = credentials(#{<<"disconnect_coinstore">> => true},A,S),
    A2 = event(A1#{paused := true},exchange_connection_removed_paused,null),
    {exchange_connection_view(A2),A2};
command(<<"status">>,I,A,S) -> keys(I,[]),{view(A,S),A};
command(<<"credentials">>,I,A,S) -> credentials(I,A,S);
command(<<"policy">>,I,A,S) ->
    C = maps:get(config,S), P = damage_inventory_policy:validate(I,C),
    need(g(mode,P) =/= <<"auto">> orelse lists:member(maps:get(owner,A),g(autoOwners,C)),automatic_mode_not_authorized),
    A1 = event(A#{policy := P,revision := maps:get(revision,A)+1},policy_updated,null), {view(A1,S),A1};
command(<<"refresh">>,I,A,S) ->
    keys(I,[]), A1 = refresh(A,S), {view(A1,S),A1};
command(<<"suggest">>,I,A,S) -> keys(I,[]), suggest(A,S);
command(<<"propose">>,I,A,S) -> propose(I,A,S,user);
command(<<"funding">>,I,A,S) -> propose_funding(I,A,S);
command(<<"execute">>,I,A,S) ->
    keys(I,[<<"id">>,<<"digest">>,<<"approve">>,<<"acknowledge_external_route">>]),
    P = action(A,g(id,I)),
    case maps:get(state,P) of proposed -> execute(P,I,A,S,false); _ -> {public_action(P),A} end;
command(<<"reconcile">>,I,A,S) -> keys(I,[<<"id">>]), reconcile(action(A,g(id,I)),A,S);
command(<<"cancel">>,I,A,S) -> keys(I,[<<"id">>]), cancel(action(A,g(id,I)),A,S);
command(<<"settlement">>,I,A,S) -> settlement(I,A,S);
command(<<"pause">>,I,A,S) ->
    keys(I,[<<"paused">>]), B = g(paused,I), need(is_boolean(B),invalid_pause),
    A1 = event(A#{paused := B,revision := maps:get(revision,A)+1},pause_changed,null), {view(A1,S),A1};
command(_,_,_,_) -> need(false,unknown_operation).

exchange_connection_view(A) ->
    #{scope => account_connection, owner => maps:get(owner,A),
      connected => maps:get(credentials,A) =/= null,
      exchange_uid => maps:get(venue_uid,A), paused => maps:get(paused,A),
      policy_mode => g(mode,maps:get(policy,A)), revision => maps:get(revision,A),
      unresolved_actions => length(active(A)), permissions_verified => false,
      node_treasury_access => false, node_credentials_changed => false}.

credentials(I,A,S) ->
    keys(I,[<<"api_key">>,<<"api_secret">>,<<"nwc_uri">>,<<"disconnect_coinstore">>,<<"disconnect_nwc">>]), idle(A),
    A0 = case g(disconnect_coinstore,I,false) of true -> A#{credentials := null}; false -> A; _ -> need(false,invalid_switch) end,
    A1 = case g(disconnect_nwc,I,false) of true -> A0#{nwc_uri := null}; false -> A0; _ -> need(false,invalid_switch) end,
    A2 = case g(api_key,I) =/= undefined orelse g(api_secret,I) =/= undefined of
        true ->
            need(g(disconnect_coinstore,I,false) =:= false,conflicting_request),
            Creds = #{api_key => text(g(api_key,I),256),api_secret => text(g(api_secret,I),512)},
            Snapshot = ex(S,snapshot,[Creds]), Uid = g(uid,Snapshot),
            need(maps:get(venue_uid,A) =:= null orelse maps:get(venue_uid,A) =:= Uid,exchange_account_change_forbidden),
            unique_identity(venue_uid,Uid,A,S), A1#{credentials := Creds,venue_uid := Uid};
        false -> A1
    end,
    A3 = case g(nwc_uri,I) of
        undefined -> A2;
        URI ->
            need(g(disconnect_nwc,I,false) =:= false,conflicting_request),
            Info = damage_inventory_nwc:connection(URI,g(allowedRelays,maps:get(config,S))),
            Wid = maps:get(wallet_id,Info),
            need(maps:get(wallet_id,A) =:= null orelse maps:get(wallet_id,A) =:= Wid,wallet_change_requires_operator_migration),
            unique_identity(wallet_id,Wid,A,S), _ = nw(S,info,[URI]),
            A2#{nwc_uri := URI,wallet_id := Wid}
    end,
    A4 = event(A3#{revision := maps:get(revision,A)+1,snapshot := null},credentials_updated,null),{view(A4,S),A4}.
unique_identity(Key,Value,A,S) ->
    Owner = maps:get(owner,A),
    need(not lists:any(fun(Other)-> maps:get(owner,Other) =/= Owner andalso maps:get(Key,Other,null) =:= Value end,
        maps:values(maps:get(accounts,S))),connection_already_owned).
exchange_snapshot(A,S) ->
    C = maps:get(credentials,A), need(is_map(C),coinstore_not_connected),
    Start = ms(), R = ex(S,snapshot,[C]),
    need(g(uid,R) =:= maps:get(venue_uid,A),exchange_identity_changed),
    R#{request_started_at => Start,fetched_at => ms()}.
refresh(A,S) ->
    X = case maps:get(credentials,A) of null -> null; _ -> exchange_snapshot(A,S) end,
    W = case maps:get(nwc_uri,A) of null -> null; URI ->
        #{balance_msat => nw(S,balance,[URI]),spendable_on_coinstore => false} end,
    A#{snapshot := #{fetched_at => ms(),exchange => X,nwc => W}}.
propose(I,A,S,Source) ->
    keys(I,[<<"symbol">>,<<"side">>,<<"price">>,<<"quantity">>]), capacity(A),
    C = maps:get(config,S), P = damage_inventory_policy:validate(maps:get(policy,A),C),
    O = #{symbol => text(g(symbol,I),20),side => g(side,I),price => g(price,I),quantity => g(quantity,I)},
    _ = dec(g(price,O)), _ = dec(g(quantity,O)),
    Check = check_order(O,P,A,S), check_budget(A,quote,maps:get(charge,Check)),
    Details = O#{order_type => <<"POST_ONLY">>,notional_quote => fmt(maps:get(notional,Check)),
                 reserved_budget_quote => fmt(maps:get(charge,Check))},
    Act = make_action(A,S,trade,O,Details,ms()+g(proposalTtlMs,C),Source),
    A1 = event(put_action(A,Act),trade_proposed,maps:get(id,Act)),{public_action(Act),A1}.
check_order(O,P,A,S) ->
    C = maps:get(config,S), Creds = maps:get(credentials,A),
    M = ex(S,market,[Creds,g(symbol,O)]), Open = ex(S,active,[Creds,g(symbol,O)]),
    Snapshot = exchange_snapshot(A,S), Now = ms(),
    need(Now-g(request_started_at,Snapshot) =< g(maxSnapshotMs,C),stale_balances),
    damage_inventory_policy:order(O,P,C,Snapshot,M,Open,Now).
suggest(A,S) ->
    C = maps:get(config,S), P = damage_inventory_policy:validate(maps:get(policy,A),C),
    Snapshot = exchange_snapshot(A,S), Bs = g(balances,Snapshot),
    Available = dec(g(available,maps:get(<<"USDT">>,Bs,#{}),<<"0">>)),
    case Available >= dec(g(target_usdt_low,P)) of
        true -> {#{suggestion => null,reason => <<"usdt_within_band">>},A};
        false ->
            idle(A), need(lists:member(<<"BTCUSDT">>,g(symbols,P)),btc_conversion_not_allowed),
            M = ex(S,market,[maps:get(credentials,A),<<"BTCUSDT">>]),
            R = g(<<"BTCUSDT">>,g(symbols,C)), need(g(confirmed,R) =:= true,symbol_rules_unconfirmed),
            Price = ceil_step(dec(g(ask,M)),dec(g(priceStep,R))),
            Quote = erlang:min(dec(g(target_usdt,P))-Available,dec(g(single_quote,P))),
            BTC = erlang:max(0,dec(g(available,maps:get(<<"BTC">>,Bs,#{}),<<"0">>))-dec(g(<<"BTC">>,g(reserves,P)))),
            Qty = floor_step(erlang:min(Quote*damage_inventory_util:scale() div Price,
                BTC*10000 div (10000+g(feeBufferBps,C))),dec(g(quantityStep,R))),
            need(Qty > 0,no_exchange_btc_available_use_funding_route),
            propose(#{<<"symbol">> => <<"BTCUSDT">>,<<"side">> => <<"SELL">>,
                      <<"price">> => fmt(Price),<<"quantity">> => fmt(Qty)},A,S,planner)
    end.
live(A,S) ->
    C = maps:get(config,S), _ = damage_inventory_policy:validate(maps:get(policy,A),C),
    need(g(live,C) =:= true andalso lists:member(maps:get(owner,A),g(liveOwners,C)),live_execution_disabled),
    need(not maps:get(paused,A) andalso maps:get(halted,A) =:= null,account_halted_or_paused),
    need(g(mode,maps:get(policy,A)) =/= <<"observe">>,observe_mode).
approve(P,I,A,S,Auto) ->
    C = maps:get(config,S),
    need(maps:get(state,P) =:= proposed,action_not_proposed),
    need(maps:get(account_revision,P) =:= maps:get(revision,A) andalso maps:get(config_hash,P) =:= hash(C),proposal_invalidated),
    need(ms() < maps:get(expires_at,P),proposal_expired),
    case Auto of
        true -> need(maps:get(kind,P) =:= trade andalso maps:get(source,P) =:= planner andalso
            g(mode,maps:get(policy,A)) =:= <<"auto">> andalso lists:member(maps:get(owner,A),g(autoOwners,C)),auto_action_forbidden);
        false -> need(g(approve,I) =:= true andalso g(digest,I) =:= maps:get(digest,P),exact_approval_required)
    end.
execute(P,I,A,S,Auto) ->
    live(A,S), approve(P,I,A,S,Auto), idle(A),
    case maps:get(kind,P) of
        funding -> need(Auto =:= false,auto_funding_forbidden), execute_funding(P,I,A,S);
        trade ->
            Check = check_order(maps:get(payload,P),maps:get(policy,A),A,S),
            approve(P,I,A,S,Auto), Charge = maps:get(charge,Check), check_budget(A,quote,Charge),
            P0 = P#{state := submitting}, A0 = add_charge(put_action(A,P0),P0,quote,Charge),
            A1 = event(A0,trade_submitting,maps:get(id,P)), write(A1,S),
            P1 = try ex(S,place,[maps:get(credentials,A),maps:get(payload,P)]) of
                Result -> P0#{state := submitted,result => Result}
            catch _:_ -> P0#{state := unknown,result => #{code => <<"submission_outcome_unknown">>,no_automatic_retry => true}} end,
            A2 = put_action(A1,P1), write(A2,S), {public_action(P1),A2}
    end.

propose_funding(I,A,S) ->
    keys(I,[<<"route_id">>,<<"invoice">>,<<"expected_btc">>,<<"provider_reference">>]),capacity(A),idle(A),
    C = maps:get(config,S), P = damage_inventory_policy:validate(maps:get(policy,A),C),
    need(maps:get(nwc_uri,A) =/= null,nwc_not_connected),
    RouteId = text(g(route_id,I),80), R = route(A,S,RouteId),
    Invoice = text(g(invoice,I),12000), Decoded = decode(S,Invoice,g(payee_pubkey,R)),
    need(g(expires_at,Decoded) > ms()+30000,invoice_expiring),
    Expected = dec(g(expected_btc,I)),
    need(Expected > 0 andalso Expected =< dec(g(max_btc,R)) andalso
         Expected rem 10000000000 =:= 0,funding_amount_limit),
    Amount = uint(g(amount_msat,Decoded)),
    need(Expected*100000000000 =< Amount*damage_inventory_util:scale(),invalid_expected_btc),
    need(Amount =< uint(g(funding_single_msat,P)),funding_single_limit),
    Charge = Amount+uint(g(fee_reserve_msat,P)), check_budget(A,msat,Charge),
    destination(A,S,R),
    need(uint(nw(S,balance,[maps:get(nwc_uri,A)])) >= Charge+uint(g(nwc_reserve_msat,P)),insufficient_nwc_balance),
    Hash = g(payment_hash,Decoded),
    need(not payment_seen(Hash,A,S),payment_hash_already_recorded),
    Payload = Decoded#{invoice => Invoice,route_id => RouteId,expected_btc => g(expected_btc,I),
        destination => g(address,R),provider_reference => text(g(provider_reference,I),256),
        fee_reserve_msat => g(fee_reserve_msat,P)},
    Public = (maps:remove(invoice,Payload))#{warning =>
        <<"Verify provider quote binds this Coinstore address. NWC payment is NOT exchange credit. Wallet-side fee limits required.">>},
    Expiry = erlang:min(g(expires_at,Decoded)-15000,ms()+g(proposalTtlMs,C)),
    Act = make_action(A,S,funding,Payload,Public,Expiry,user),
    A1 = event(put_action(A,Act),funding_proposed,maps:get(id,Act)),{public_action(Act),A1}.
execute_funding(P,I,A,S) ->
    C = maps:get(config,S), Policy = maps:get(policy,A), O = maps:get(payload,P),
    need(lists:member(maps:get(owner,A),g(nwcPayOwners,C)),nwc_payments_disabled),
    need(g(acknowledge_external_route,I) =:= true,external_route_acknowledgement_required),
    need(g(wallet_fee_limit_acknowledged,Policy) =:= true,wallet_fee_limit_required),
    R = route(A,S,g(route_id,O)), destination(A,S,R),
    Fresh = decode(S,g(invoice,O),g(payee_pubkey,R)),
    need(g(payment_hash,Fresh) =:= g(payment_hash,O) andalso g(amount_msat,Fresh) =:= g(amount_msat,O),invoice_changed),
    Amount = uint(g(amount_msat,Fresh)), need(Amount =< uint(g(funding_single_msat,Policy)),funding_single_limit),
    Charge = Amount+uint(g(fee_reserve_msat,O)), URI = maps:get(nwc_uri,A),
    _ = nw(S,info,[URI]),
    need(uint(nw(S,balance,[URI])) >= Charge+uint(g(nwc_reserve_msat,Policy)),insufficient_nwc_balance),
    Prior = ex(S,deposits,[maps:get(credentials,A)]),
    %% Require a complete baseline: a full page might hide pre-existing deposits.
    need(length(Prior) < 1000,deposit_baseline_requires_pagination),
    Ids = [g(id,D) || D <- Prior], need(lists:all(fun is_binary/1,Ids),invalid_deposit_history),
    approve(P,I,A,S,false), check_budget(A,msat,Charge),
    P0 = P#{state := submitting,payload := O#{prior_deposit_ids => Ids,submitted_at => ms()}},
    A0 = event(add_charge(put_action(A,P0),P0,msat,Charge),nwc_payment_submitting,maps:get(id,P)),write(A0,S),
    {P1,A1} = try nw(S,pay,[URI,g(invoice,O)]) of
        Result -> finish_payment(P0,Result,A0)
    catch _:_ -> {P0#{state := unknown,result => #{code => <<"payment_outcome_unknown">>,no_automatic_retry => true}},A0} end,
    A2 = put_action(A1,P1),write(A2,S),{public_action(P1),A2}.
finish_payment(P,Result,A) ->
    O = maps:get(payload,P), Proof = damage_inventory_nwc:verify_payment(Result,g(payment_hash,O)),
    Fees = uint(g(fees_paid_msat,Proof)), Reserved = uint(g(fee_reserve_msat,O)),
    A1 = case Fees > Reserved of
        false -> A;
        true ->
            ActionId = maps:get(id,P), Total = uint(g(amount_msat,O))+Fees,
            Charges = [case maps:get(action_id,X) =:= ActionId of true -> X#{amount := Total};false -> X end || X <- maps:get(charges,A)],
            A#{halted := <<"nwc_fee_reserve_exceeded">>,charges := Charges}
    end,
    {P#{state := paid_awaiting_deposit,result => Proof#{exchange_credited => false}},A1}.
route(A,S,Id) ->
    C = maps:get(config,S), R = maps:get(Id,g(fundingRoutes,C),#{}),
    need(g(enabled,R) =:= true andalso g(owner,R) =:= maps:get(owner,A) andalso
         g(venue_uid,R) =:= maps:get(venue_uid,A),funding_route_not_authorized),R.
destination(A,S,R) ->
    X = ex(S,deposit_address,[maps:get(credentials,A),g(chain,R)]),
    need(g(address,X) =:= g(address,R) andalso normal_tag(g(tag,X,<<>>)) =:= g(tag,R,<<>>),deposit_destination_changed).

normal_tag(null) -> <<>>;
normal_tag(B) when is_binary(B) -> B;
normal_tag(_) -> need(false,invalid_deposit_tag).

reconcile(P,A,S) ->
    case lists:member(maps:get(state,P),[submitting,submitted,unknown,cancel_pending,paid_awaiting_deposit]) of
        false -> {public_action(P),A};
        true ->
            {P1,A1} = case maps:get(kind,P) of
                trade -> {reconcile_trade(P,A,S),A};
                funding -> reconcile_funding(P,A,S)
            end,
            A2 = event(put_action(A1,P1),reconciled,maps:get(id,P)),write(A2,S),{public_action(P1),A2}
    end.
reconcile_trade(P,A,S) ->
    O = maps:get(payload,P), R = ex(S,order,[maps:get(credentials,A),g(client_id,O)]),
    case R =:= null orelse g(ordStatus,R,g(ordState,R)) =:= <<"NOT_FOUND">> of
        true -> P;
        false ->
            need(g(clOrdId,R) =:= g(client_id,O) andalso g(symbol,R) =:= g(symbol,O) andalso
                 g(side,R) =:= g(side,O),order_identity_mismatch),
            need(dec(g(ordPrice,R)) =:= dec(g(price,O)) andalso dec(g(ordQty,R)) =:= dec(g(quantity,O)),order_payload_mismatch),
            Status = g(ordStatus,R,g(ordState,R)),
            need(lists:member(Status,[<<"SUBMITTING">>,<<"SUBMITTED">>,<<"PARTIAL_FILLED">>,<<"CANCELED">>,<<"FILLED">>]),unknown_order_state),
            Filled = dec(g(cumQty,R)), Qty = dec(g(quantity,O)),
            need(Filled =< Qty andalso (Status =/= <<"FILLED">> orelse Filled =:= Qty),invalid_filled_quantity),
            State = case Status of <<"CANCELED">> -> cancelled;<<"FILLED">> -> filled;
                _ -> case maps:get(state,P) of cancel_pending -> cancel_pending;_ -> submitted end end,
            P#{state := State,result => #{order_id => g(ordId,R),exchange_state => Status,
                filled_quantity => fmt(Filled),filled_quote => fmt(dec(g(cumAmt,R)))}}
    end.
reconcile_funding(#{state := paid_awaiting_deposit}=P,A,_) -> {P,A};
reconcile_funding(P,A,S) ->
    O = maps:get(payload,P), R = nw(S,lookup,[maps:get(nwc_uri,A),g(payment_hash,O)]),
    need(g(payment_hash,R) =:= g(payment_hash,O) andalso g(type,R) =:= <<"outgoing">>,payment_identity_mismatch),
    Settled = g(state,R) =:= <<"settled">> orelse (is_integer(g(settled_at,R)) andalso g(settled_at,R) > 0),
    case Settled of true -> finish_payment(P,R,A); false -> {P,A} end.
cancel(#{state := proposed}=P,A,S) ->
    P1 = P#{state := cancelled},A1 = put_action(A,P1),write(A1,S),{public_action(P1),A1};
cancel(P,A,S) ->
    need(maps:get(kind,P) =:= trade andalso lists:member(maps:get(state,P),[submitted,unknown,cancel_pending]),action_not_cancellable),
    P0 = P#{state := cancel_pending},A0 = put_action(A,P0),write(A0,S),
    _ = try ex(S,cancel,[maps:get(credentials,A),maps:get(payload,P)]) catch _:_ -> unknown end,
    %% Ack is not proof of cancellation. Only exchange order state is authoritative.
    reconcile(P0,A0,S).
settlement(I,A,S) ->
    keys(I,[<<"id">>,<<"tx_id">>,<<"deposit_id">>]),P = action(A,g(id,I)),
    case maps:get(state,P) of
        deposit_verified -> {public_action(P),A};
        _ ->
            need(maps:get(kind,P) =:= funding andalso maps:get(state,P) =:= paid_awaiting_deposit,payment_not_settled),
            O = maps:get(payload,P),R = route(A,S,g(route_id,O)),
            Tx = text(g(tx_id,I),64),need(re:run(Tx,<<"^[0-9a-f]{64}$">>,[{capture,none}]) =:= match,invalid_txid),
            DepositId = text(g(deposit_id,I),80),
            need(not lists:member(DepositId,g(prior_deposit_ids,O)),preexisting_deposit_not_eligible),
            Rows = ex(S,deposits,[maps:get(credentials,A)]),
            Matches = [X || X <- Rows,g(id,X) =:= DepositId,g(txId,X) =:= Tx],
            need(length(Matches) =:= 1,deposit_not_verified),D = hd(Matches),
            need(string:uppercase(g(symbol,D)) =:= <<"BTC">> andalso g(status,D) =:= <<"1">> andalso
                 g(internalType,D) =:= <<"0">> andalso g(lockAccount,D) =:= false,deposit_not_verified),
            need(string:uppercase(g(chainName,D)) =:= string:uppercase(g(chain,R)),deposit_chain_mismatch),
            need(dec(g(amount,D)) >= dec(g(expected_btc,O)),deposit_amount_short),
            need(not deposit_seen(DepositId,A,S),deposit_already_attributed),
            _ = exchange_snapshot(A,S),
            Result = (maps:get(result,P))#{exchange_credited => true,deposit_id => DepositId,tx_id => Tx,
                deposited_btc => g(amount,D),attribution => <<"user_supplied_txid_matched_to_exchange_record">>},
            P1 = P#{state := deposit_verified,result => Result},A1 = event(put_action(A,P1),deposit_verified,maps:get(id,P)),
            write(A1,S),{public_action(P1),A1}
    end.

%% Poll one account at a time. Every intermediate financial state is durable.
tick(A,S) ->
    A1 = lists:foldl(fun(P,Acc) ->
        {_,Next} = reconcile(P,Acc,S), Current = action(Next,maps:get(id,P)),
        C = maps:get(config,S),
        case maps:get(kind,Current) =:= trade andalso
             lists:member(maps:get(state,Current),[submitted,unknown,cancel_pending]) andalso
             ms()-maps:get(created_at,Current) > g(maxOrderAgeMs,C) of
            true -> {_,Cancelled} = cancel(Current,Next,S),Cancelled;
            false -> Next
        end
    end,A,active(A)),
    C = maps:get(config,S),Owner = maps:get(owner,A1),
    Eligible = g(mode,maps:get(policy,A1)) =:= <<"auto">> andalso not maps:get(paused,A1) andalso
        maps:get(halted,A1) =:= null andalso g(live,C) andalso
        lists:member(Owner,g(autoOwners,C)) andalso lists:member(Owner,g(liveOwners,C)),
    case Eligible of
        false -> A1;
        true ->
            {Suggestion,A2} = suggest(A1,S),
            case maps:find(id,Suggestion) of
                error -> A2;
                {ok,Id} -> write(A2,S),{_,A3} = execute(action(A2,Id),#{},A2,S,true),A3
            end
    end.
active(A) -> [P || P <- maps:values(maps:get(actions,A)),
    lists:member(maps:get(state,P),[submitting,submitted,unknown,cancel_pending,paid_awaiting_deposit])].
idle(A) -> need(active(A) =:= [],unresolved_action).
capacity(A) ->
    Actions = maps:values(maps:get(actions,A)),
    need(length(Actions) < 10000,journal_account_capacity),
    need(length([P || P <- Actions,maps:get(state,P) =:= proposed,maps:get(expires_at,P) > ms()]) < 10,too_many_proposals).
action(A,Id) ->
    _ = text(Id,64),case maps:find(Id,maps:get(actions,A)) of {ok,P} -> P;error -> need(false,action_not_found) end.
put_action(A,P) -> A#{actions := (maps:get(actions,A))#{maps:get(id,P) => P}}.
make_action(A,S,Kind,Payload,Public,Expiry,Source) ->
    Id = id(),ClientId = <<"di",(binary:part(Id,0,30))/binary>>,
    P0 = #{id => Id,owner => maps:get(owner,A),kind => Kind,state => proposed,created_at => ms(),
        expires_at => Expiry,account_revision => maps:get(revision,A),config_hash => hash(maps:get(config,S)),
        source => Source,payload => case Kind of trade -> Payload#{client_id => ClientId};_ -> Payload end,public => Public},
    P0#{digest => hash(P0)}.
event(A,Name,Id) ->
    Audit = [#{ts => ms(),event => Name,action_id => Id}|maps:get(audit,A)],
    A#{audit := lists:sublist(Audit,100)}.
add_charge(A,P,Unit,Amount) ->
    Row = #{action_id => maps:get(id,P),unit => Unit,day => day(),amount => Amount},
    A#{charges := [Row|maps:get(charges,A)]}.
check_budget(A,quote,Charge) ->
    P = maps:get(policy,A),damage_inventory_policy:budget(A,quote,Charge,dec(g(daily_quote,P)),dec(g(lifetime_quote,P)));
check_budget(A,msat,Charge) ->
    P = maps:get(policy,A),damage_inventory_policy:budget(A,msat,Charge,uint(g(funding_daily_msat,P)),uint(g(funding_lifetime_msat,P))).
all_actions(A,S) ->
    Owner = maps:get(owner,A), Others = [X || X <- maps:values(maps:get(accounts,S)),maps:get(owner,X) =/= Owner],
    lists:append([maps:values(maps:get(actions,X)) || X <- [A|Others]]).
payment_seen(Hash,A,S) ->
    lists:any(fun(P)->maps:get(kind,P) =:= funding andalso g(payment_hash,maps:get(payload,P)) =:= Hash end,all_actions(A,S)).
deposit_seen(Id,A,S) ->
    Uid = maps:get(venue_uid,A), Owner = maps:get(owner,A),
    Accounts = [A|[X || X <- maps:values(maps:get(accounts,S)),maps:get(owner,X) =/= Owner,maps:get(venue_uid,X) =:= Uid]],
    lists:any(fun(X)->lists:any(fun(P)-> g(deposit_id,maps:get(result,P,#{})) =:= Id end,
        maps:values(maps:get(actions,X))) end,Accounts).
write(A,S) -> damage_inventory_store:put(maps:get(store,S),maps:get(owner,A),A).
ex(S,F,Args) -> apply(maps:get(exchange,S,damage_inventory_coinstore),F,Args).
nw(S,F,[URI|Args]) ->
    apply(maps:get(nwc,S,damage_inventory_nwc),F,[URI,g(allowedRelays,maps:get(config,S))|Args]).
decode(S,Invoice,Payee) -> apply(maps:get(decoder,S,damage_inventory_bolt11),decode,[Invoice,Payee]).
