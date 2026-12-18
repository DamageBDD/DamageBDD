-module(price_feed).
-behaviour(gen_server).

%% API
-export([start_link/0, get_prices/0]).
-export([operations_snapshot/0]).
-ifdef(TEST).
-export([finish_refresh/4, snapshot/2]).
-endif.

-export([sats_to_damage/1,billing_status/0,spot_reference/0]).
-export([damage_to_sats_quote/2, execution_quote/2]).
-export([fetch_coinstore_prices/0]).

%% gen_server callbacks
-export([init/1, handle_info/2, handle_call/3, handle_cast/2, terminate/2, code_change/3]).
-export([damage_to_sats/1]).

-include_lib("kernel/include/logger.hrl").

% 10 minutes in milliseconds
-define(INTERVAL, 10 * 60 * 1000).
-define(QUOTE_MAX_AGE, (2 * ?INTERVAL)).
-define(OBSERVATIONS, price_feed_observations).
-define(HISTORY_SIZE, 16).

-record(state, {
    %% keep existing (BTC/AUD) if you still want it
    price = undefined :: undefined | float(),
    btc_usdt = undefined :: undefined | float(),
    damage_usdt = undefined :: undefined | float(),
    updated_ms = 0 :: non_neg_integer()
}).

%%%===================================================================
%%% API
%%%===================================================================

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

get_prices() ->
    gen_server:call(?MODULE, get_prices).

billing_status() -> damage_billing:status().

%% NFT sales require upward rounding.
-spec damage_to_sats_quote(number(), pos_integer()) ->
    {ok, map()} | {error, term()}.
damage_to_sats_quote(Damage, MaxAgeMs) when
    is_number(Damage),
    Damage > 0,
    is_integer(MaxAgeMs),
    MaxAgeMs > 0
->
    quote(Damage, MaxAgeMs, up, 1);
damage_to_sats_quote(_Damage, _MaxAgeMs) ->
    {error, invalid_quote_arguments}.

%% L402 invoices historically round to the nearest sat. Allow one missed
%% polling interval before taking the execution quote service out of readiness.
execution_quote(Damage, MinSats) when
    is_integer(Damage), Damage >= 0, is_integer(MinSats), MinSats >= 0
->
    MaxAgeMs = ?QUOTE_MAX_AGE,
    case quote(Damage, MaxAgeMs, nearest, MinSats) of
        {ok, Quote} ->
            {ok, Quote#{
                damage_rounding => <<"up_to_whole_damage">>,
                sats_rounding => <<"nearest_sat">>,
                minimum_sats => MinSats
            }};
        Error -> Error
    end;
execution_quote(_, _) ->
    {error, invalid_quote_arguments}.

quote(Damage, MaxAgeMs, Rounding, Min) ->
    try
        case damage_billing:source() of
            {fixed, P} -> damage_billing:quote(Damage, P, Rounding, Min);
            spot ->
                case fresh_spot(MaxAgeMs) of
                    {ok, #{damage_usdt := D, btc_usdt := B} = Data} ->
                        V = Damage * D / B * 1.0e8,
                        Sats = case Rounding of up -> ceil(V); nearest -> round(V) end,
                        {ok, Data#{damage_amount => Damage, sats => max(Min, Sats)}};
                    Error -> Error
                end;
            Error -> Error
        end
    catch _:_ -> {error, invalid_quote_arguments} end.

%% Paper diagnostics can compare with a clean same-venue ticker without
%% turning an operator billing tariff into a synthetic market price.
spot_reference() ->
    case fresh_spot(?QUOTE_MAX_AGE) of
        {ok, #{damage_usdt := D}} -> D;
        _ -> null
    end.

fresh_spot(MaxAgeMs) ->
    try get_prices() of
        {ok, #{btc_usdt := BTCUSDT, damage_usdt := DamageUSDT, updated_ms := UpdatedMs}} when
            is_number(BTCUSDT),
            BTCUSDT > 0,
            is_number(DamageUSDT),
            DamageUSDT > 0,
            is_integer(UpdatedMs),
            UpdatedMs > 0
        ->
            NowMs = erlang:system_time(millisecond),
            AgeMs = NowMs - UpdatedMs,
            case AgeMs >= 0 andalso AgeMs =< MaxAgeMs of
                true ->
                    Proof = try
                        Pid = whereis(?MODULE),
                        Pid = ets:info(?OBSERVATIONS, owner),
                        ets:lookup_element(?OBSERVATIONS, billing_proof, 2)
                    catch _:_ -> none end,
                    case damage_billing:verify(UpdatedMs, Proof) of
                        ok -> {ok, #{source => <<"coinstore">>, price_side => <<"ask">>,
                                    btc_usdt => BTCUSDT, damage_usdt => DamageUSDT,
                                    max_age_ms => MaxAgeMs, price_updated_ms => UpdatedMs,
                                    quoted_at_ms => NowMs, price_age_ms => AgeMs}};
                        Error -> Error
                    end;
                false ->
                    {error, {stale_price_feed, #{age_ms => AgeMs, max_age_ms => MaxAgeMs}}}
            end;
        {ok, Prices} ->
            {error, {invalid_price_feed, Prices}};
        {error, _} = Error ->
            Error;
        Other ->
            {error, {unexpected_price_feed_response, Other}}
    catch
        exit:Reason -> {error, {price_feed_unavailable, Reason}};
        Class:Reason -> {error, {price_feed_failed, Class, Reason}}
    end.

damage_to_sats(Damage0) ->
    try
        Amount = damage_billing:amount(Damage0),
        case damage_billing:source() of
            {fixed, P} ->
                {ok, #{sats := Sats}} = damage_billing:quote(Damage0, P, nearest, 0),
                Sats;
            spot ->
                case quote(Amount / damage_mm_math:scale(), ?QUOTE_MAX_AGE, nearest, 0) of
                    {ok, #{sats := Sats}} -> Sats;
                    Error -> Error
                end;
            Error -> Error
        end
    catch _:_ -> {error, invalid_quote_arguments} end.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init([]) ->
    self() ! fetch,
    {ok, #state{}}.

handle_info(fetch, State) ->
    Started = (observations(State))#{
        last_attempt_ms => erlang:system_time(millisecond), refreshing => true
    },
    publish(Started),
    Before = damage_billing:stamp(),
    Reply = try fetch_coinstore_prices() catch _:_ -> {error, fetch_failed} end,
    {NewState, Finished} = finish_refresh(Reply, erlang:system_time(millisecond), State, Started),
    publish(Finished),
    case maps:get(history, Finished) of
        [#{outcome := <<"success">>} | _] ->
            Proof = case damage_billing:stamp() of
                Before -> {maps:get(last_success_ms, Finished), Before};
                _ -> changed
            end,
            try
                true = ets:info(?OBSERVATIONS, owner) =:= self(),
                ets:insert(?OBSERVATIONS, {billing_proof, Proof})
            catch _:_ -> ok end;
        _ -> ok
    end,
    erlang:send_after(?INTERVAL, self(), fetch),
    {noreply, NewState};
handle_info(_, State) ->
    {noreply, State}.

handle_call(get_prices, _From, State) ->
    Reply =
        case {State#state.btc_usdt, State#state.damage_usdt} of
            {B, D} when is_float(B), is_float(D) ->
                {ok, #{btc_usdt => B, damage_usdt => D, updated_ms => State#state.updated_ms}};
            _ ->
                {error, not_ready}
        end,
    {reply, Reply, State};
handle_call(_, _From, State) ->
    {reply, ok, State}.

handle_cast(_, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    %% A hot upgrade can occur between fetches. Keep the known cache time,
    %% leaving pre-upgrade attempts unknown rather than inventing a history.
    case whereis(?MODULE) =:= self() of
        true -> publish(observations(State));
        false -> ok
    end,
    {ok, State}.

%% Keep the original server state layout. A single protected ETS row belongs
%% to this feed process and disappears when it exits. Reads do not wait behind
%% the exchange HTTP call and cannot cause a refresh, quote or invoice.
operations_snapshot() ->
    snapshot(observations(#state{}), erlang:system_time(millisecond)).

observations(State) ->
    try
        Pid = whereis(?MODULE),
        true = is_pid(Pid),
        Tid = ets:whereis(?OBSERVATIONS),
        Pid = ets:info(Tid, owner),
        ets:lookup_element(Tid, latest, 2)
    catch _:_ ->
        Updated = cached_time(State),
        #{price_updated_ms => Updated, last_success_ms => Updated,
          last_failure_ms => null, last_attempt_ms => null, refreshing => false, history => []}
    end.

publish(Info) ->
    %% Diagnostic storage must never interfere with pricing.
    try
        Table = case ets:whereis(?OBSERVATIONS) of
            undefined -> ets:new(?OBSERVATIONS, [named_table, protected, set]);
            Tid -> Tid
        end,
        case ets:info(Table, owner) =:= self() of
            true -> ets:insert(Table, {latest, Info});
            false -> ok
        end
    catch error:badarg -> ok
    end.

cached_time(#state{btc_usdt = B, damage_usdt = D, updated_ms = Time})
  when is_float(B), B > 0, is_float(D), D > 0, is_integer(Time), Time > 0 -> Time;
cached_time(_) -> null.

finish_refresh(Reply, Now, State, Started) ->
    {Next, Outcome, Stamp} = case Reply of
        {ok, #{btc_usdt := B, damage_usdt := D}} when is_float(B), B > 0, is_float(D), D > 0 ->
            {State#state{btc_usdt = B, damage_usdt = D, updated_ms = Now},
             <<"success">>, last_success_ms};
        {ok, #{btc_usdt := B, damage_usdt := D}} ->
            %% Preserve the existing rejection of non-positive price pairs.
            ?LOG_WARNING("Invalid Coinstore price pair"),
            {State#state{btc_usdt = B, damage_usdt = D}, <<"failure">>, last_failure_ms};
        _ ->
            ?LOG_WARNING("Failed to fetch Coinstore prices"),
            {State, <<"failure">>, last_failure_ms}
    end,
    Entry = #{started_ms => maps:get(last_attempt_ms, Started), finished_ms => Now, outcome => Outcome},
    History = lists:sublist([Entry | maps:get(history, Started)], ?HISTORY_SIZE),
    {Next, Started#{Stamp => Now, price_updated_ms => cached_time(Next),
                    refreshing => false, history => History}}.

snapshot(Info, Now) ->
    {Status, Age} = case maps:get(price_updated_ms, Info) of
        T when is_integer(T), Now >= T, Now - T =< ?QUOTE_MAX_AGE -> {<<"fresh">>, Now - T};
        T when is_integer(T), Now >= T -> {<<"stale">>, Now - T};
        _ -> {<<"unavailable">>, null}
    end,
    Info#{status => Status, price_age_ms => Age, interval_ms => ?INTERVAL,
          max_age_ms => ?QUOTE_MAX_AGE}.

-spec fetch_coinstore_prices() ->
    {ok, #{btc_usdt := float(), damage_usdt := float()}} | {error, term()}.
fetch_coinstore_prices() ->
    Host = "api.coinstore.com",
    Path = "/api/v1/market/tickers?symbol=btcusdt,damageusdt",
    Timeout = 30000,

    Opts = #{
        transport => tls,
        tls_opts => damage_gun:tls_opts(Host),
        connect_timeout => Timeout
    },

    case damage_gun:open(Host, 443, Opts, none) of
        {ok, ConnPid} ->
            try
                case damage_gun:await_up(ConnPid, Timeout) of
                    {ok, _Protocol} ->
                        Headers = [
                            {<<"accept">>, <<"application/json">>},
                            {<<"user-agent">>, <<"damagebdd/price-feed">>}
                        ],
                        StreamRef = gun:get(ConnPid, Path, Headers),
                        await_coinstore_response(ConnPid, StreamRef, Timeout);
                    Error ->
                        Error
                end
            after
                damage_otp_compat:catch_value(fun() -> gun:close(ConnPid) end)
            end;
        Error ->
            Error
    end.

await_coinstore_response(ConnPid, StreamRef, Timeout) ->
    case gun:await(ConnPid, StreamRef, Timeout) of
        {response, nofin, Status, _Headers} ->
            case gun:await_body(ConnPid, StreamRef, Timeout) of
                {ok, Body} when Status >= 200, Status < 300 ->
                    decode_coinstore_price_body(Body);
                {ok, Body} ->
                    {error, {http_status, Status, Body}};
                {error, Reason} ->
                    {error, Reason}
            end;
        {response, fin, Status, _Headers} ->
            {error, {empty_response, Status}};
        {error, Reason} ->
            {error, Reason};
        Other ->
            {error, {unexpected_gun_response, Other}}
    end.
decode_coinstore_price_body(Body) ->
    case damage_otp_compat:catch_value(fun() -> jsx:decode(Body, [return_maps]) end) of
        #{<<"code">> := 0, <<"data">> := Data} when is_list(Data) ->
            %% Data items look like: #{<<"symbol">> := <<"btcusdt">>, <<"price">> := <<"400">>}
            case {find_price(<<"BTCUSDT">>, Data), find_price(<<"DAMAGEUSDT">>, Data)} of
                {{ok, BTCUSDT}, {ok, DamageUSDT}} ->
                    {ok, #{btc_usdt => BTCUSDT, damage_usdt => DamageUSDT}};
                Other ->
                    {error, {missing_prices, Other}}
            end;
        Other ->
            {error, {bad_json, Other}}
    end.

find_price(Symbol, Items) ->
    case
        lists:filter(
            fun
                (#{<<"symbol">> := S}) when is_binary(S) -> S =:= Symbol;
                (_) -> false
            end,
            Items
        )
    of
        [#{<<"ask">> := P0} | _] ->
            try
                {ok, binary_to_float(P0)}
            catch
                _:_ ->
                    %% fallback: integer string (e.g. <<"123">>)
                    try
                        {ok, float(binary_to_integer(P0))}
                    catch
                        _:_ ->
                            {error, {bad_price, Symbol, P0}}
                    end
            end;
        [] ->
            {error, {not_found, Symbol}}
    end.
sats_to_damage(Sats) when is_integer(Sats), Sats > 0 ->
    Result = case damage_billing:source() of
        {fixed, P} -> damage_billing:inverse(Sats, P);
        spot ->
            case fresh_spot(?QUOTE_MAX_AGE) of
                {ok, #{btc_usdt := BTC, damage_usdt := D}} ->
                    try round(Sats / 1.0e8 * BTC / D)
                    catch _:_ -> {error, invalid_quote_arguments} end;
                Error -> Error
            end;
        Error -> Error
    end,
    case Result of 0 -> {error, below_one_damage}; _ -> Result end;
sats_to_damage(_) -> {error, invalid_quote_arguments}.
