%%%-------------------------------------------------------------------
%%% damage_balance_cache.erl
%%% The execution cache uses stale-while-revalidate. Dashboard reads
%%% use a separate short-lived cache with per-source availability and a
%%% shared deadline. Neither path should mine a transaction to read a balance.
%%%-------------------------------------------------------------------
-module(damage_balance_cache).

-author("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").

-include_lib("kernel/include/logger.hrl").
-include_lib("damage.hrl").

-behaviour(gen_server).

-export([
    start_link/0,
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).
-export([
    snapshot/1,
    public_snapshot/1,
    wallet_snapshot/3,
    invalidate_wallet/1,
    read_token_balance/1,
    snapshot/2,
    damage_balance/1,
    refresh/1,
    refresh_async/1,
    warm/1,
    invalidate/1,
    mark_dirty/1,
    debit_damage/2,
    credit_damage/2,
    execution_damage_balance/1,
    has_enough_damage/2,
    fetch_sats_ledger/1,
    fetch_damage_balance_mdw/1
]).

-define(TAB, damage_balance_cache_ets).

-define(DEFAULT_FRESH_MS, 5000).
-define(DEFAULT_STALE_MS, 60000).
-define(DEFAULT_HARD_MS, 300000).
-define(DEFAULT_REQUEST_TIMEOUT_MS, 60000).
-define(DEFAULT_REFRESH_DELAY_MS, 2500).
-define(WALLET_TIMEOUT_MS, 6000).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    create_table(),
    {ok, #{}}.

%% Only the display cache uses this server's state. Never feed a partial
%% dashboard read into execution billing, or a managed ledger to a public read.
handle_call({wallet, Key, Force}, From, State) ->
    Now = erlang:monotonic_time(millisecond),
    case maps:get(Key, State, undefined) of
        {cached, _, Until, Snap} when not Force, Now < Until ->
            {reply, annotate(Snap, false, maps:get(updated_at_ms, Snap)), State};
        Ref when is_reference(Ref) ->
            {Key, Waiting} = maps:get(Ref, State),
            {noreply, State#{Ref := {Key, [From | Waiting]}}};
        _ ->
            {_, Ref} = spawn_monitor(fun() -> exit({wallet_result, read_wallet(Key, Force)}) end),
            {noreply, State#{Key => Ref, Ref => {Key, [From]}}}
    end;
handle_call(_Call, _From, State) ->
    {reply, ok, State}.

handle_cast({invalidate_wallet, Account}, State) ->
    %% Removing the current generation detaches pending reads as well. Their
    %% callers still get a labelled reply, but they cannot refill the cache.
    {noreply, maps:without([wallet_key(Account, public), wallet_key(Account, managed)], State)};
handle_cast(_Cast, State) ->
    {noreply, State}.

handle_info({'DOWN', Ref, process, _Pid, Reason}, State) when is_map_key(Ref, State) ->
    {{Key, Waiting}, Rest} = maps:take(Ref, State),
    Current = maps:get(Key, Rest, undefined) =:= Ref,
    Snap = case Reason of
        {wallet_result, Result} -> Result;
        _ -> wallet_result(Key, #{})
    end,
    Reply = annotate(Snap, not Current, maps:get(updated_at_ms, Snap)),
    lists:foreach(fun(From) -> gen_server:reply(From, Reply) end, Waiting),
    case Current of
        true ->
            Ttl = max(0, min(fresh_ms(), ?DEFAULT_FRESH_MS)),
            Until = erlang:monotonic_time(millisecond) + Ttl,
            erlang:send_after(Ttl, self(), {expire_wallet, Key, Ref}),
            {noreply, Rest#{Key := {cached, Ref, Until, Snap}}};
        false ->
            {noreply, Rest}
    end;
handle_info({expire_wallet, Key, Ref}, State) ->
    case maps:get(Key, State, undefined) of
        {cached, Ref, _, _} -> {noreply, maps:remove(Key, State)};
        _ -> {noreply, State}
    end;
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.
%%====================================================================
%% Public API
%%====================================================================

snapshot(AeAccount) ->
    snapshot(AeAccount, []).

snapshot(AeAccount0, _Opts) ->
    AeAccount = normalize_account(AeAccount0),
    ensure_table(),
    Now = now_ms(),

    case ets:lookup(?TAB, {snapshot, AeAccount}) of
        [{{snapshot, AeAccount}, Snap0, FetchedAt, FreshUntil, _StaleUntil}] when
            Now =< FreshUntil
        ->
            annotate(Snap0, false, FetchedAt);
        [{{snapshot, AeAccount}, Snap0, FetchedAt, _FreshUntil, StaleUntil}] when
            Now =< StaleUntil
        ->
            refresh_async(AeAccount),
            annotate(Snap0, true, FetchedAt);
        Old ->
            case fetch_with_timeout(AeAccount, request_timeout_ms()) of
                {ok, Snap} ->
                    store_snapshot(AeAccount, Snap),
                    annotate(Snap, false, Now);
                {error, Reason} ->
                    case Old of
                        [{{snapshot, AeAccount}, Snap0, FetchedAt, _FreshUntil, _StaleUntil}] ->
                            ?LOG_WARNING("balance cache stale fallback account=~p reason=~p", [
                                AeAccount, Reason
                            ]),
                            annotate(
                                maps:put(error, format_error(Reason), Snap0),
                                true,
                                FetchedAt
                            );
                        _ ->
                            ?LOG_WARNING("balance cache miss account=~p reason=~p", [
                                AeAccount, Reason
                            ]),
                            default_snapshot(AeAccount, Reason)
                    end
            end
    end.

damage_balance(AeAccount) ->
    execution_damage_balance(AeAccount).

%% Execution billing must look only at the DAMAGE token balance.
%% AE balance and sats/NWC ledger balance are dashboard fields only and must
%% never make an execution pass or fail.
execution_damage_balance(AeAccount) ->
    damage_from_snapshot(snapshot(AeAccount)).

%% Return a DAMAGE-only balance decision.  On an apparent miss/low balance,
%% force one foreground refresh before rejecting so a stale cache cannot create
%% a false 402 for a funded account.
has_enough_damage(AeAccount0, Required0) ->
    AeAccount = normalize_account(AeAccount0),
    Required = to_integer_ceil(Required0),
    Snap0 = snapshot(AeAccount),
    Balance0 = damage_from_snapshot(Snap0),
    case Balance0 >= Required of
        true ->
            {ok, Balance0, Snap0};
        false ->
            case refresh_execution(AeAccount) of
                {ok, Snap1} ->
                    Balance1 = damage_from_snapshot(Snap1),
                    case Balance1 >= Required of
                        true -> {ok, Balance1, Snap1};
                        false -> {error, insufficient_damage, Balance1, Snap1}
                    end;
                {error, Reason} ->
                    {error, insufficient_damage, Balance0,
                        maps:put(error, format_error(Reason), Snap0)}
            end
    end.

refresh(AeAccount0) ->
    AeAccount = normalize_account(AeAccount0),
    ensure_table(),
    case fetch_with_timeout(AeAccount, request_timeout_ms()) of
        {ok, Snap} ->
            store_snapshot(AeAccount, Snap),
            {ok, Snap};
        Error ->
            Error
    end.

refresh_execution(AeAccount0) ->
    AeAccount = normalize_account(AeAccount0),
    ensure_table(),
    case fetch_with_timeout(AeAccount, request_timeout_ms(), true) of
        {ok, Snap} ->
            store_snapshot(AeAccount, Snap),
            {ok, Snap};
        Error ->
            Error
    end.

refresh_async(AeAccount0) ->
    AeAccount = normalize_account(AeAccount0),
    ensure_table(),
    Now = now_ms(),
    case ets:insert_new(?TAB, {{refreshing, AeAccount}, self(), Now}) of
        true ->
            spawn(fun() ->
                try
                    case fetch_snapshot(AeAccount) of
                        {ok, Snap} ->
                            store_snapshot(AeAccount, Snap);
                        {error, Reason} ->
                            ?LOG_WARNING("balance async refresh failed account=~p reason=~p", [
                                AeAccount, Reason
                            ])
                    end
                catch
                    Class:Reason0:Stack ->
                        ?LOG_ERROR("balance async refresh crashed ~p", [
                            #{
                                account => AeAccount,
                                class => Class,
                                reason => Reason0,
                                stack => Stack
                            }
                        ])
                after
                    ets:delete(?TAB, {refreshing, AeAccount})
                end
            end),
            ok;
        false ->
            ok
    end.

warm(<<"ak_", _/binary>> = Account) ->
    refresh_async(Account);
warm([$a, $k, $_ | _] = Account) ->
    refresh_async(Account);
warm(Accounts) when is_list(Accounts) ->
    lists:foreach(fun refresh_async/1, Accounts),
    ok;
warm(Account) ->
    refresh_async(Account).

invalidate(AeAccount0) ->
    AeAccount = normalize_account(AeAccount0),
    invalidate_wallet(AeAccount),
    ensure_table(),
    ets:delete(?TAB, {snapshot, AeAccount}),
    ets:delete(?TAB, {refreshing, AeAccount}),
    ok.

%% Keep old value visible, force next read to return stale and refresh.
mark_dirty(AeAccount0) ->
    AeAccount = normalize_account(AeAccount0),
    invalidate_wallet(AeAccount),
    ensure_table(),
    Now = now_ms(),
    case ets:lookup(?TAB, {snapshot, AeAccount}) of
        [{{snapshot, AeAccount}, Snap, FetchedAt, _FreshUntil, StaleUntil}] ->
            ets:insert(?TAB, {
                {snapshot, AeAccount},
                maps:merge(Snap, #{stale => true, source => <<"dirty-cache">>}),
                FetchedAt,
                0,
                erlang:max(StaleUntil, Now + hard_ms())
            });
        _ ->
            ok
    end,
    delayed_refresh(AeAccount, refresh_delay_ms()).

debit_damage(AeAccount0, Amount0) ->
    AeAccount = normalize_account(AeAccount0),
    invalidate_wallet(AeAccount),
    Amount = to_integer(Amount0),
    optimistic_damage_delta(AeAccount, -Amount),
    delayed_refresh(AeAccount, refresh_delay_ms()).

credit_damage(AeAccount0, Amount0) ->
    AeAccount = normalize_account(AeAccount0),
    invalidate_wallet(AeAccount),
    Amount = to_integer(Amount0),
    optimistic_damage_delta(AeAccount, Amount),
    delayed_refresh(AeAccount, refresh_delay_ms()).

%%====================================================================
%% Fetching
%%====================================================================

fetch_with_timeout(AeAccount, TimeoutMs) ->
    fetch_with_timeout(AeAccount, TimeoutMs, false).

fetch_with_timeout(AeAccount, TimeoutMs, ForceTop) ->
    Parent = self(),
    Ref = make_ref(),
    Pid =
        spawn(fun() ->
            Parent !
                {Ref,
                    try fetch_snapshot(AeAccount, ForceTop) of
                        Result -> Result
                    catch
                        Class:Reason:Stack ->
                            {error, {Class, Reason, Stack}}
                    end}
        end),
    receive
        {Ref, {ok, Snap}} ->
            {ok, Snap};
        {Ref, {error, Reason}} ->
            {error, Reason};
        {Ref, {'EXIT', Reason}} ->
            {error, Reason};
        {Ref, Other} ->
            {error, {bad_fetch_result, Other}}
    after TimeoutMs ->
        exit(Pid, kill),
        {error, timeout}
    end.

%% The two dashboard routes share a short-lived snapshot, including the
%% already-read session records for the managed wallet's activity view.
%% The HTTP layer selects which fields to expose on each route.
public_snapshot(Account) ->
    wallet_snapshot(Account, public, false).

-spec wallet_snapshot(binary(), public | managed, boolean()) -> map().
wallet_snapshot(Account, Mode, Force) when
    is_binary(Account), (Mode =:= managed orelse Mode =:= public), is_boolean(Force)
->
    Key = wallet_key(Account, Mode),
    case whereis(?MODULE) of
        undefined ->
            %% Allow a read during application startup without creating a
            %% process-owned ETS table in the short-lived HTTP handler.
            Snap = read_wallet(Key, Force),
            annotate(Snap, false, maps:get(updated_at_ms, Snap));
        Pid ->
            gen_server:call(Pid, {wallet, Key, Force}, ?WALLET_TIMEOUT_MS + 1000)
    end.

wallet_key(Account, Mode) ->
    {Account, Mode, token_contract()}.

invalidate_wallet(Account) ->
    gen_server:cast(?MODULE, {invalidate_wallet, normalize_account(Account)}).

read_wallet({Account, Mode, Contract} = Key, Force) ->
    Sources = #{
        damage => fun() ->
            {ok, N} = read_token_balance(Account, list_to_binary(Contract), mdw_top_query(Force)),
            N
        end,
        ae => fun() -> wallet_ae(Account) end
    },
    Reads = case Mode of
        public -> Sources;
        managed -> Sources#{ledger => fun() -> wallet_ledger(Account) end}
    end,
    Budget = max(0, min(?WALLET_TIMEOUT_MS, request_timeout_ms())),
    wallet_result(Key, damage_wallet_reads:run(Reads, Budget)).

wallet_ae(Account) ->
    Result = damage_ae:get_ae_balance(Account),
    Account = maps:get(id, Result, maps:get(<<"id">>, Result, Account)),
    wallet_amount(maps:get(balance, Result, maps:get(<<"balance">>, Result, null))).

wallet_ledger(Account) ->
    %% An AE address is not an NWC client key. Use the wallet's established
    %% account total over the same session window as /api/nwc/sessions.
    case damage_nwc_http:resolve_user_ledger_ct(Account) of
        {ok, Ct} ->
            LedgerCt = iolist_to_binary(Ct),
            {ok, Sessions} = damage_nwc_ledger_events:sessions(LedgerCt, 200),
            Total = lists:sum([
                wallet_amount(maps:get(balance_msat, S, maps:get(<<"balance_msat">>, S, null)))
             || S <- Sessions
            ]),
            #{configured => true, session_count => length(Sessions), ledger_ct => LedgerCt,
                balance_msat => Total, nwc_sessions => Sessions};
        {error, account_registry_absent} -> #{configured => false};
        {error, {ledger_absent, _}} -> #{configured => false};
        _ -> unavailable
    end.

wallet_amount(N) when is_integer(N), N >= 0 -> N;
wallet_amount(B) when is_binary(B) -> wallet_amount(binary_to_integer(B));
wallet_amount(L) when is_list(L) -> wallet_amount(list_to_integer(L)).

wallet_result({Account, Mode, _}, Values) ->
    Damage = maps:get(damage, Values, null),
    Ae = maps:get(ae, Values, null),
    Ledger = maps:get(ledger, Values, #{}),
    Msats = maps:get(balance_msat, Ledger, null),
    Source = case Mode of public -> <<"public_chain_reads">>; managed -> <<"wallet_reads">> end,
    Ledger#{
        status => <<"ok">>, address => Account, id => Account,
        source => Source, updated_at_ms => now_ms(),
        amount => Damage, damage => Damage, ae => Ae, balance_msat => Msats,
        sats => case Msats of null -> null; _ -> Msats div 1000 end,
        damage_available => is_integer(Damage),
        ae_available => is_integer(Ae),
        sats_available => is_integer(Msats),
        damage_raw => wallet_raw(Damage),
        ae_raw => wallet_raw(Ae),
        balance_msat_raw => wallet_raw(Msats),
        damage_display => public_units(Damage, ?DAMAGE_DECIMALS),
        ae_display => public_units(Ae, ?AE_DECIMALS)
    }.

%% Keep the legacy numeric fields alongside lossless atomic strings.
wallet_raw(null) -> null;
wallet_raw(Amount) -> integer_to_binary(Amount).

public_units(null, _) -> null;
public_units(Amount, Decimals) -> units(Amount, Decimals).

fetch_snapshot(AeAccount) ->
    fetch_snapshot(AeAccount, false).

fetch_snapshot(AeAccount, ForceTop) ->
    Damage = fetch_damage_balance_mdw(AeAccount, ForceTop),
    Ae = fetch_ae_balance_fast(AeAccount),
    Ledger = fetch_sats_ledger(AeAccount),
    Msats = maps:get(balance_msat, Ledger, 0),
    Sats = Msats div 1000,

    {ok, #{
        status => <<"ok">>,
        id => AeAccount,
        address => AeAccount,

        %% Backwards-compatible field for older balance.js.
        amount => Damage,

        %% Raw smallest-unit values.
        damage => Damage,
        ae => Ae,
        balance_msat => Msats,
        sats => Sats,

        %% UI-friendly display values.
        damage_display => units(Damage, ?DAMAGE_DECIMALS),
        ae_display => units(Ae, ?AE_DECIMALS),

        source => <<"aemdw-cache">>,
        updated_at_ms => now_ms()
    }}.

%% A confirmed amount for wallet display. The billing/cache paths tolerate
%% missing data by returning zero. Here both identity and amount must match.
-spec read_token_balance(binary()) -> {ok, non_neg_integer()} | unavailable.
read_token_balance(<<"ak_", _/binary>> = Account) ->
    read_token_balance(Account, list_to_binary(token_contract()), "").

read_token_balance(Account, Contract, Query) ->
    Indexed = try
        mdw_get_json(fun(Prefix) ->
            [Prefix, "v3/aex9/", Contract, "/balances/", Account, Query]
        end, erlang:min(5000, request_timeout_ms()))
    catch
        _:_ -> unavailable
    end,
    case Indexed of
        {ok, #{account := Account, contract := Contract, amount := N}}
            when is_integer(N), N >= 0 -> {ok, N};
        {ok, #{account := Account, contract := Contract, amount := <<D, _/binary>> = Digits}}
            when D >= $0, D =< $9 ->
            try {ok, binary_to_integer(Digits)}
            catch error:badarg -> dry_token_balance(Account, Contract)
            end;
        _ -> dry_token_balance(Account, Contract)
    end.

dry_token_balance(Account, Contract) ->
    %% A missing indexed row or a failed middleware lookup cannot prove a
    %% zero balance. The token contract's successful None is authoritative.
    try
        Source = application:get_env(damage, damage_token_contract_source, "contracts/token.aes"),
        Path = case filelib:is_regular(Source) of
            true -> Source;
            false -> damage_ae:contract_path(damage, Source)
        end,
        damage_ae:contract_call_dry(#{public_key => Account, private_key => undefined},
            binary_to_list(Contract), Path, "balance", [binary_to_list(Account)])
    of
        #{"return_type" := "ok", "return_value" := {variant, [0, 1], 1, {N}}}
            when is_integer(N), N >= 0 -> {ok, N};
        #{"return_type" := "ok", "return_value" := {variant, [0, 1], 0, {}}} -> {ok, 0};
        _ -> unavailable
    catch
        _:_ -> unavailable
    end.

fetch_damage_balance_mdw(AeAccount) ->
    fetch_damage_balance_mdw(AeAccount, false).

fetch_damage_balance_mdw(AeAccount, ForceTop) ->
    Contract = token_contract(),
    case
        mdw_get_json(fun(PathPrefix) ->
            PathPrefix ++
                "v3/aex9/" ++ Contract ++
                "/balances/" ++ binary_to_list(AeAccount) ++
                mdw_top_query(ForceTop)
        end)
    of
        {ok, Json} ->
            extract_damage_amount(Json, Contract);
        {error, Reason} ->
            ?LOG_WARNING(
                "mdw damage contract balance failed account=~p contract=~s reason=~p",
                [AeAccount, Contract, Reason]
            ),
            fetch_damage_balance_from_account_list(AeAccount, Contract)
    end.

fetch_damage_balance_from_account_list(AeAccount, Contract) ->
    case
        mdw_get_json(fun(PathPrefix) ->
            PathPrefix ++
                "v3/accounts/" ++ binary_to_list(AeAccount) ++
                "/aex9/balances"
        end)
    of
        {ok, Json} ->
            extract_damage_amount(Json, Contract);
        {error, Reason} ->
            ?LOG_WARNING(
                "mdw account aex9 fallback failed account=~p contract=~s reason=~p",
                [AeAccount, Contract, Reason]
            ),
            0
    end.

fetch_ae_balance_fast(AeAccount) ->
    try damage_ae:get_ae_balance(AeAccount) of
        #{balance := Balance} ->
            to_integer(Balance);
        #{<<"balance">> := Balance} ->
            to_integer(Balance);
        #{amount := Balance} ->
            to_integer(Balance);
        #{<<"amount">> := Balance} ->
            to_integer(Balance)
    catch
        _Class:Reason:_Stack ->
            ?LOG_DEBUG("ae balance fallback account=~p error=~p", [AeAccount, Reason]),
            0
    end.

fetch_sats_ledger(AeAccount) ->
    try damage_nwc:ledger_balance_for_account_cached(AeAccount) of
        #{balance_msat := _} = Ledger ->
            Ledger;
        #{<<"balance_msat">> := Msats} = Ledger ->
            maps:put(balance_msat, to_integer(Msats), Ledger);
        Msats when is_integer(Msats) ->
            #{balance_msat => Msats};
        Other ->
            ?LOG_DEBUG("NWC ledger balance unavailable for account=~p result=~p", [
                AeAccount, Other
            ]),
            #{balance_msat => 0, nwc_status => <<"unavailable">>}
    catch
        _:{invalid_hex64, _} ->
            #{balance_msat => 0, nwc_status => <<"not_nwc_client">>};
        _:{{invalid_hex64, _}, _} ->
            #{balance_msat => 0, nwc_status => <<"not_nwc_client">>};
        Class:Reason:Stack ->
            ?LOG_DEBUG("NWC ledger balance failed account=~p error=~p", [
                AeAccount,
                #{class => Class, reason => Reason, stack => Stack}
            ]),
            #{balance_msat => 0, nwc_status => <<"error">>}
    end.

%%====================================================================
%% Middleware HTTP
%%====================================================================

mdw_get_json(PathFun) -> mdw_get_json(PathFun, request_timeout_ms()).

mdw_get_json(PathFun, TimeoutMs) ->
    case damage_ae:get_ae_mdw_node() of
        {ok, ConnPid, PathPrefix} ->
            try
                Path = PathFun(PathPrefix),
                Headers = [{<<"accept">>, <<"application/json">>}],
                StreamRef = gun:get(ConnPid, Path, Headers),
                await_json(ConnPid, StreamRef, TimeoutMs)
            after
                try
                    gun:close(ConnPid)
                catch
                    _Class:_Reason:_Stack -> ok
                end
            end;
        Error ->
            {error, Error}
    end.

await_json(ConnPid, StreamRef, TimeoutMs) ->
    case gun:await(ConnPid, StreamRef, TimeoutMs) of
        {response, nofin, Status, _Headers} when Status >= 200, Status < 300 ->
            case gun:await_body(ConnPid, StreamRef, TimeoutMs) of
                {ok, Body} ->
                    decode_json(Body);
                Error ->
                    {error, Error}
            end;
        {response, fin, Status, _Headers} when Status >= 200, Status < 300 ->
            {ok, #{}};
        {response, nofin, 404, _Headers} ->
            _ = gun:await_body(ConnPid, StreamRef, TimeoutMs),
            {ok, #{amount => 0}};
        {response, fin, 404, _Headers} ->
            {ok, #{amount => 0}};
        {response, nofin, Status, _Headers} ->
            Body =
                case gun:await_body(ConnPid, StreamRef, TimeoutMs) of
                    {ok, B} -> B;
                    _ -> <<>>
                end,
            {error, {http_status, Status, Body}};
        Other ->
            {error, Other}
    end.

decode_json(Body) ->
    try jsx:decode(Body, [return_maps, {labels, atom}]) of
        Json ->
            {ok, Json}
    catch
        Class:Reason:_Stack ->
            {error, {json_decode_failed, {Class, Reason}, Body}}
    end.

%%====================================================================
%% Cache internals
%%====================================================================

store_snapshot(AeAccount, Snap) ->
    ensure_table(),
    Now = now_ms(),
    ets:insert(?TAB, {
        {snapshot, AeAccount},
        Snap,
        Now,
        Now + fresh_ms(),
        Now + hard_ms()
    }),
    ok.

optimistic_damage_delta(AeAccount0, Delta0) ->
    AeAccount = normalize_account(AeAccount0),
    Delta = to_integer(Delta0),
    ensure_table(),
    Now = now_ms(),
    case ets:lookup(?TAB, {snapshot, AeAccount}) of
        [{{snapshot, AeAccount}, Snap0, FetchedAt, _FreshUntil, StaleUntil}] ->
            Current = maps:get(damage, Snap0, maps:get(amount, Snap0, 0)),
            NewDamage = erlang:max(0, Current + Delta),
            Snap =
                maps:merge(Snap0, #{
                    amount => NewDamage,
                    damage => NewDamage,
                    damage_display => units(NewDamage, ?DAMAGE_DECIMALS),
                    stale => true,
                    source => <<"optimistic-cache">>,
                    updated_at_ms => Now
                }),
            ets:insert(?TAB, {
                {snapshot, AeAccount},
                Snap,
                FetchedAt,
                0,
                erlang:max(StaleUntil, Now + hard_ms())
            }),
            ok;
        _ ->
            refresh_async(AeAccount)
    end.

delayed_refresh(AeAccount, DelayMs) ->
    spawn(fun() ->
        timer:sleep(DelayMs),
        refresh_async(AeAccount)
    end),
    ok.

annotate(Snap, Stale, FetchedAt) ->
    maps:merge(Snap, #{
        stale => Stale,
        cached_at_ms => FetchedAt,
        age_ms => now_ms() - FetchedAt
    }).

default_snapshot(AeAccount, Reason) ->
    #{
        status => <<"error">>,
        id => AeAccount,
        address => AeAccount,
        amount => 0,
        damage => 0,
        ae => 0,
        sats => 0,
        balance_msat => 0,
        damage_display => 0.0,
        ae_display => 0.0,
        stale => true,
        source => <<"empty-cache">>,
        error => format_error(Reason),
        cached_at_ms => 0,
        age_ms => 0,
        updated_at_ms => now_ms()
    }.

ensure_table() ->
    case ets:info(?TAB) of
        undefined ->
            try
                ets:new(?TAB, [
                    named_table,
                    public,
                    set,
                    {read_concurrency, true},
                    {write_concurrency, true}
                ]),
                ok
            catch
                error:badarg ->
                    case ets:info(?TAB, protection) of
                        public ->
                            ok;
                        Protection ->
                            exit({balance_cache_bad_ets_protection, ?TAB, Protection})
                    end
            end;
        _ ->
            case ets:info(?TAB, protection) of
                public ->
                    ok;
                Protection ->
                    exit({balance_cache_bad_ets_protection, ?TAB, Protection})
            end
    end.

create_table() ->
    case ets:info(?TAB) of
        undefined ->
            ets:new(?TAB, [
                named_table,
                public,
                set,
                {read_concurrency, true},
                {write_concurrency, true}
            ]),
            ok;
        _ ->
            ok
    end.

%%====================================================================
%% JSON shape handling
%%====================================================================

extract_damage_amount(#{amount := null}, _Contract) ->
    0;
extract_damage_amount(#{<<"amount">> := null}, _Contract) ->
    0;
%% Direct endpoint:
%% /v3/aex9/<contract>/balances/<account>
extract_damage_amount(#{contract := Contract0, amount := Amount}, Contract) ->
    case to_list(Contract0) =:= Contract of
        true -> to_integer(Amount);
        false -> 0
    end;
extract_damage_amount(#{<<"contract">> := Contract0, <<"amount">> := Amount}, Contract) ->
    case to_list(Contract0) =:= Contract of
        true -> to_integer(Amount);
        false -> 0
    end;
%% Some MDW/client shapes use contract_id.
extract_damage_amount(#{contract_id := Contract0, amount := Amount}, Contract) ->
    case to_list(Contract0) =:= Contract of
        true -> to_integer(Amount);
        false -> 0
    end;
extract_damage_amount(#{<<"contract_id">> := Contract0, <<"amount">> := Amount}, Contract) ->
    case to_list(Contract0) =:= Contract of
        true -> to_integer(Amount);
        false -> 0
    end;
%% Fallback list endpoint.
extract_damage_amount(#{data := Data}, Contract) when is_list(Data) ->
    extract_damage_amount_from_list(Data, Contract);
extract_damage_amount(#{<<"data">> := Data}, Contract) when is_list(Data) ->
    extract_damage_amount_from_list(Data, Contract);
%% If direct endpoint returns only amount, trust it because the path already
%% included the DAMAGE contract.
extract_damage_amount(#{amount := Amount}, _Contract) ->
    to_integer(Amount);
extract_damage_amount(#{<<"amount">> := Amount}, _Contract) ->
    to_integer(Amount);
extract_damage_amount(_, _Contract) ->
    0.

extract_damage_amount_from_list([], _Contract) ->
    0;
extract_damage_amount_from_list([Item | Rest], Contract) when is_map(Item) ->
    case extract_damage_amount(Item, Contract) of
        0 -> extract_damage_amount_from_list(Rest, Contract);
        Amount -> Amount
    end;
extract_damage_amount_from_list([_ | Rest], Contract) ->
    extract_damage_amount_from_list(Rest, Contract).

%%====================================================================
%% Config/helpers
%%====================================================================

mdw_top_query(ForceTop) ->
    case ForceTop of
        true -> "?top=true";
        false -> mdw_top_query()
    end.

mdw_top_query() ->
    %% Dashboard default should be MDW cache. Set true only for admin/debug.
    case env_bool(balance_cache_mdw_top, false) of
        true -> "?top=true";
        false -> ""
    end.

fresh_ms() ->
    env_int(balance_cache_fresh_ms, ?DEFAULT_FRESH_MS).

hard_ms() ->
    env_int(balance_cache_hard_ms, ?DEFAULT_HARD_MS).

request_timeout_ms() ->
    env_int(balance_cache_request_timeout_ms, ?DEFAULT_REQUEST_TIMEOUT_MS).

refresh_delay_ms() ->
    env_int(balance_cache_refresh_delay_ms, ?DEFAULT_REFRESH_DELAY_MS).

env_int(Key, Default) ->
    case application:get_env(damage, Key) of
        {ok, V} when is_integer(V) ->
            V;
        {ok, V} when is_binary(V) ->
            binary_to_integer(V);
        {ok, V} when is_list(V) ->
            list_to_integer(V);
        _ ->
            Default
    end.

env_bool(Key, Default) ->
    case application:get_env(damage, Key) of
        {ok, true} -> true;
        {ok, <<"true">>} -> true;
        {ok, "true"} -> true;
        {ok, false} -> false;
        {ok, <<"false">>} -> false;
        {ok, "false"} -> false;
        _ -> Default
    end.

token_contract() ->
    case application:get_env(damage, damage_token_contract) of
        {ok, Contract} ->
            to_list(Contract);
        _ ->
            to_list(?DAMAGE_TOKEN_CONTRACT)
    end.

normalize_account(AeAccount) when is_binary(AeAccount) ->
    AeAccount;
normalize_account(AeAccount) when is_list(AeAccount) ->
    list_to_binary(AeAccount).

to_list(V) when is_binary(V) ->
    binary_to_list(V);
to_list(V) when is_list(V) ->
    V;
to_list(V) ->
    lists:flatten(io_lib:format("~p", [V])).

to_integer(null) ->
    0;
to_integer(undefined) ->
    0;
to_integer(V) when is_integer(V) ->
    V;
to_integer(V) when is_float(V) ->
    round(V);
to_integer(V) when is_binary(V) ->
    binary_to_integer(V);
to_integer(V) when is_list(V) ->
    list_to_integer(V).

to_integer_ceil(V) when is_integer(V) ->
    V;
to_integer_ceil(V) when is_float(V) ->
    T = trunc(V),
    case V > T of
        true -> T + 1;
        false -> T
    end;
to_integer_ceil(V) when is_binary(V) ->
    to_integer_ceil(binary_to_integer(V));
to_integer_ceil(V) when is_list(V) ->
    to_integer_ceil(list_to_integer(V));
to_integer_ceil(null) ->
    0;
to_integer_ceil(undefined) ->
    0.

damage_from_snapshot(#{damage := Damage}) ->
    to_integer(Damage);
damage_from_snapshot(#{<<"damage">> := Damage}) ->
    to_integer(Damage);
damage_from_snapshot(_Snap) ->
    0.

units(Amount, Decimals) ->
    Amount / math:pow(10, Decimals).

format_error(Reason) when is_binary(Reason) ->
    Reason;
format_error(Reason) ->
    list_to_binary(lists:flatten(io_lib:format("~p", [Reason]))).

now_ms() ->
    erlang:system_time(millisecond).
