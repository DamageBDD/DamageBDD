%% Local, read-only observations. Never sample via an HTTP request to this node.
-module(damage_operations).
-behaviour(gen_server).
-export([child_spec/0, start_link/0, snapshot/0]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2]).
-ifdef(TEST).
-export([listener/1, retain/2, public_references/2, gate/2, sample/1]).
-endif.

-define(INTERVAL, 300000).
-define(LIMIT, 288).

child_spec() ->
    #{id => ?MODULE, start => {?MODULE, start_link, []}, restart => permanent,
      shutdown => 5000, type => worker, modules => [?MODULE]}.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    %% Give the HTTP start phase time to declare the Prometheus series.
    erlang:send_after(10000, self(), sample),
    {ok, {binary:encode_hex(crypto:strong_rand_bytes(16), lowercase), []}}.

handle_info(sample, {Instance, History}) ->
    Next = retain(sample(current()), History),
    erlang:send_after(?INTERVAL, self(), sample),
    {noreply, {Instance, Next}};
handle_info(_, State) -> {noreply, State}.

handle_call(history, _From, State) -> {reply, State, State};
handle_call(_, _From, State) -> {reply, {error, unsupported}, State}.
handle_cast(_, State) -> {noreply, State}.

retain(Entry, History) -> lists:sublist([Entry | History], ?LIMIT).

sample(#{observed_at_ms := T, listener := L, metrics := M, price := P}) ->
    #{observed_at_ms => T, subscribed => maps:get(subscribed, L),
      required => maps:get(required, L), health => maps:get(health, L),
      relay_observations => maps:get(relays, L),
      relays => [U || #{url := U, state := subscribed} <- maps:get(relays, L)],
      price_updated_ms => maps:get(price_updated_ms, P, null), metrics => M}.

%% Requests never insert samples or evict earlier observations. A sampler
%% restart creates a new instance id and a fresh, empty history.
snapshot() ->
    {Instance, History} = gen_server:call(?MODULE, history, 2000),
    Pins = application:get_env(damage, nwc_l402_new_wallets),
    Acceptance = application:get_env(damage, nwc_l402_new_wallets_acceptance),
    Refs = application:get_env(damage, nwc_operations_references, #{}),
    Release = maps:with([version, git_sha, build_env, runtime_modified], damage_release:info()),
    Now = current(),
    Now#{schema => 1, instance => Instance, release => Release,
         history => History, history_limit => ?LIMIT, history_interval_ms => ?INTERVAL,
         references => public_references(Pins, Refs), wallet => wallet(Pins, Acceptance)}.

current() ->
    L = try listener(gen_server:call(damage_nwc_listener, state_summary, 1000))
        catch _:_ -> unavailable() end,
    M = damage_metrics:operations_snapshot(),
    Price = price_feed:operations_snapshot(),
    #{observed_at_ms => erlang:system_time(millisecond),
      listener => L, metrics => M, price => Price}.

unavailable() ->
    #{health => unavailable, subscribed => null, required => null, configured => null, relays => []}.

%% Do not serialize the listener state. It can contain PIDs, connection
%% options, reasons supplied by third parties and internal subscription ids.
listener(#{stopped := Stopped, min_connected_relays := Required, relay_health := Rows})
        when is_boolean(Stopped), is_integer(Required), Required >= 0, is_list(Rows) ->
    Relays = [relay_row(R) || R <- Rows],
    Count = length(Relays),
    Count = length(lists:usort([U || #{url := U} <- Relays])),
    Live = length([ok || #{state := subscribed} <- Relays]),
    Health = if
        Stopped -> stopped;
        Count =:= 0 -> no_relays;
        Required > 0, Live >= Required -> healthy;
        true -> degraded
    end,
    #{health => Health, subscribed => Live, required => Required,
      configured => Count, relays => Relays};
listener(_) -> unavailable().

relay_row(#{url := URL, state := State} = R) ->
    true = lists:member(URL, damage_nwc_relay_policy:allowlist()),
    true = lists:member(State, [subscribed, pending, disconnected, retrying, cooldown, disabled]),
    Reason = maps:get(last_failure, R, none),
    Allowed = [subscription_closed, confirmation_timeout, websocket_closed,
               connection_failed, rate_limited, access_denied],
    #{url => URL, state => State, attempts => number(R, attempts),
      subscribed_at_ms => number(R, subscribed_at_ms), retry_after_ms => number(R, retry_after_ms),
      replies => case {State, maps:get(replies, R, null)} of
          {subscribed, Counts} when is_map(Counts) ->
              maps:from_list([{K, number(Counts, K)} || K <- [queued, accepted, rejected,
                                                              pending, unconfirmed, send_failed]]);
          _ -> null
      end,
      last_failure => case lists:member(Reason, Allowed) of true -> Reason; false -> null end}.

number(R, K) ->
    case maps:get(K, R, undefined) of
        N when is_integer(N), N >= 0 -> N;
        _ -> null
    end.

%% A configuration view only. Do not run a registry simulation, load
%% credentials, issue a challenge or claim to have seen a client's response.
wallet(Pins, Acceptance) ->
    Methods = damage_nwc_listener:supported_methods(),
    #{gate => gate(Pins, Acceptance), delivery => unverified, methods => Methods,
      spending_enabled => lists:any(fun(M) -> lists:member(M, Methods) end,
        [<<"pay_invoice">>, <<"pay_keysend">>, <<"multi_pay_invoice">>, <<"multi_pay_keysend">>])}.

gate(undefined, undefined) -> legacy;
gate({ok, #{owner := _, registry_ct := _, ledger_ct := _, admin := _, service_pubkey := _} = Pins},
     Acceptance) when map_size(Pins) =:= 5 ->
    case Acceptance of
        undefined -> staged;
        {ok, Digest} ->
            case damage_nwc_l402_new:acceptance_digest(Pins) of
                Digest -> acceptance_configured;
                _ -> invalid
            end
    end;
gate(_, _) -> invalid.

%% Only canonical public identifiers of the expected type can appear here.
%% The optional transaction references are operator declarations.
public_references(Config, Refs) ->
    Pins = case Config of {ok, P} when is_map(P) -> P; _ -> #{} end,
    Tx = case is_map(Refs) of true -> Refs; false -> #{} end,
    #{node_registry_ct => public_id(contract_pubkey, application:get_env(damage, node_registry_ct, null)),
      owner => public_id(account_pubkey, maps:get(owner, Pins, null)),
      registry_ct => public_id(contract_pubkey, maps:get(registry_ct, Pins, null)),
      ledger_ct => public_id(contract_pubkey, maps:get(ledger_ct, Pins, null)),
      admin => public_id(account_pubkey, maps:get(admin, Pins, null)),
      service_pubkey => public_hex(maps:get(service_pubkey, Pins, null)),
      registration_tx => public_id(tx_hash, maps:get(registration_tx, Tx, null)),
      deployment_tx => public_id(tx_hash, maps:get(deployment_tx, Tx, null)),
      binding_tx => public_id(tx_hash, maps:get(binding_tx, Tx, null))}.

public_id(Type, Raw) when is_binary(Raw); is_list(Raw) ->
    try
        Bin = iolist_to_binary(Raw),
        {Type, <<_:256>> = Bytes} = aeser_api_encoder:decode(Bin),
        Bin = aeser_api_encoder:encode(Type, Bytes)
    catch _:_ -> null end;
public_id(_, _) -> null.

public_hex(<<_:64/binary>> = Key) ->
    try binary:encode_hex(binary:decode_hex(Key), lowercase)
    catch _:_ -> null end;
public_hex(_) -> null.
