-module(damage_nwc_listener).

-author("OpenAI").
-license("Apache-2.0").

-behaviour(gen_server).

-ifdef(TEST).
-export([test_state/2, handle_ws_message/2, retry_state/2]).
-endif.

-include_lib("kernel/include/logger.hrl").

-export([
    start_link/0,
    start_link/1,
    publish_info/0,
    supported_methods/0,
    get_state/0,
    state_summary/0,
    add_relays/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).
-export([restart/0]).
-export([handle_continue/2]).

-define(DEFAULT_RECONNECT_MS, 5000).
-define(DEFAULT_MAX_RECONNECT_MS, 60000).
-define(DEFAULT_HEALTHCHECK_MS, 30000).
-define(DEFAULT_MIN_CONNECTED_RELAYS, 2).
-define(DEFAULT_CIRCUIT_OPEN_MS, 900000).
-define(MAX_NWC_RELAYS, 5).
-define(OPEN_TIMEOUT_MS, 25000).
-define(CONFIRM_TIMEOUT_MS, 15000).
-define(INFO_KIND, 13194).
-define(REQUEST_KIND, 23194).
-define(RESPONSE_KIND, 23195).

-record(state, {
    relays = [],
    relay_index = 1,

    %% legacy primary connection
    conn_pid = undefined,
    stream_ref = undefined,
    relay_path = "/",

    %% new fanout connections

    %% Url => #{relay := Relay, conn_pid := Pid, stream_ref := Ref}
    conns = #{},

    reconnect_ms = ?DEFAULT_RECONNECT_MS,
    service_pubkey = undefined,
    sub_id = undefined,
    seen = #{},
    crypto_handler = damage_nostr,

    %% Non-terminal reconnect state. Public relays drop periodically; the
    %% listener must keep trying and never enter a permanent non-listening state.
    reconnect_attempt = 0,
    reconnect_timer = undefined,
    max_reconnect_ms = ?DEFAULT_MAX_RECONNECT_MS,
    healthcheck_ms = ?DEFAULT_HEALTHCHECK_MS,
    health_timer = undefined,

    %% Kept for hot-upgrade compatibility with older state records. Do not use
    %% this as a terminal state.
    retry_count = 0,
    max_retries = 8,
    stopped = false,

    %% Per-relay retry/circuit state. Url => #{attempt, circuit_until_ms, disabled, last_reason}.
    relay_failures = #{},
    min_connected_relays = ?DEFAULT_MIN_CONNECTED_RELAYS,
    circuit_open_ms = ?DEFAULT_CIRCUIT_OPEN_MS,
    health_status = starting
}).
-ifdef(TEST).
test_state(Wallet, Sink) ->
    #state{service_pubkey = Wallet, conns = #{
        <<"fixture">> => #{conn_pid => Sink, stream_ref => fixture,
                           sub_id => <<"relay">>, subscribed => true}
    }}.
-endif.

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

start_link(Opts) when is_list(Opts) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Opts, []).

publish_info() ->
    gen_server:cast(?MODULE, publish_info).

supported_methods() ->
    damage_nwc_request_handler:supported_methods().

%% Keep NWC listener/probe relays bounded and predictable. A large relay list
%% makes the gen_server spend time connecting to bad relays while ephemeral
%% 23194/23195 events are being exchanged.
nwc_relay_allowlist() ->
    damage_nwc_relay_policy:allowlist().

sanitize_nwc_relays(Relays0) ->
    Relays1 = damage_nostr:normalize_relays(Relays0),
    Allowed = maps:from_list([{canonical_url(U), true} || U <- nwc_relay_allowlist()]),
    Relays2 =
        [
            R#{url => canonical_url(maps:get(url, R)), proxy => direct}
         || R <- Relays1,
            maps:is_key(canonical_url(maps:get(url, R)), Allowed)
        ],
    %% Never silently replace an explicitly configured relay set with the
    %% whole allowlist. An invalid/empty configuration must remain empty so it
    %% can be diagnosed instead of creating surprise outbound connections.
    take_unique_relays(?MAX_NWC_RELAYS, Relays2).

canonical_url(Url0) ->
    Url1 = damage_utils:to_bin(Url0),
    Url2 =
        case byte_size(Url1) of
            0 ->
                Url1;
            N ->
                case binary:at(Url1, N - 1) of
                    $/ -> binary:part(Url1, 0, N - 1);
                    _ -> Url1
                end
        end,
    list_to_binary(string:lowercase(binary_to_list(Url2))).

take_unique_relays(Max, Relays) ->
    take_unique_relays(Max, Relays, #{}, []).

take_unique_relays(0, _Relays, _Seen, Acc) ->
    lists:reverse(Acc);
take_unique_relays(_Max, [], _Seen, Acc) ->
    lists:reverse(Acc);
take_unique_relays(Max, [#{url := Url} = R | Rest], Seen, Acc) ->
    case maps:is_key(Url, Seen) of
        true -> take_unique_relays(Max, Rest, Seen, Acc);
        false -> take_unique_relays(Max - 1, Rest, Seen#{Url => true}, [R | Acc])
    end.

init(Opts0) ->
    process_flag(trap_exit, true),
    logger:update_process_metadata(#{domain => [damage, nwc]}),

    Opts =
        case Opts0 of
            [Conn] when is_map(Conn) ->
                [{relays, nwc_relays(Conn)}];
            L when is_list(L) ->
                L;
            Conn when is_map(Conn) ->
                [{relays, nwc_relays(Conn)}]
        end,

    Relays = relays(Opts),
    ReconnectMs = proplists:get_value(reconnect_ms, Opts, ?DEFAULT_RECONNECT_MS),
    MaxReconnectMs = proplists:get_value(max_reconnect_ms, Opts, ?DEFAULT_MAX_RECONNECT_MS),
    HealthcheckMs = proplists:get_value(healthcheck_ms, Opts, ?DEFAULT_HEALTHCHECK_MS),
    MinConnectedRelays = proplists:get_value(
        min_connected_relays,
        Opts,
        app_env_int(nwc_min_connected_relays, ?DEFAULT_MIN_CONNECTED_RELAYS)
    ),
    MaxRetries = proplists:get_value(
        max_retries, Opts, app_env_int(nwc_relay_max_retries, 8)
    ),
    CircuitOpenMs = proplists:get_value(
        circuit_open_ms, Opts, app_env_int(nwc_relay_circuit_open_ms, ?DEFAULT_CIRCUIT_OPEN_MS)
    ),
    CryptoHandler = proplists:get_value(crypto_handler, Opts, damage_nostr),
    ServicePubKey = resolve_service_pubkey(CryptoHandler),

    State0 = #state{
        relays = Relays,
        reconnect_ms = ReconnectMs,
        max_reconnect_ms = MaxReconnectMs,
        healthcheck_ms = HealthcheckMs,
        crypto_handler = CryptoHandler,
        service_pubkey = ServicePubKey,
        min_connected_relays = max(0, MinConnectedRelays),
        max_retries = max(1, MaxRetries),
        circuit_open_ms = max(1000, CircuitOpenMs)
    },

    case Relays of
        [] ->
            ?LOG_ERROR(
                "NWC listener has no valid configured relays; listener remains idle until relays are added",
                []
            );
        _ ->
            ok
    end,
    {ok, State0, {continue, connect}}.

get_state() ->
    gen_server:call(?MODULE, get_state).

state_summary() ->
    gen_server:call(?MODULE, state_summary).

add_relays(Relays) ->
    gen_server:cast(?MODULE, {add_relays, Relays}).

handle_continue(connect, State) ->
    {noreply, maybe_connect(ensure_healthcheck(State))}.

handle_call(get_state, _From, State) ->
    {reply, State, State};
handle_call(state_summary, _From, State) ->
    {reply, summarize_state(State), State};
handle_call(_Call, _From, State) ->
    {reply, ok, State}.

handle_cast({wallet_request, Event}, State) ->
    %% The general Nostr reader can arrive before the dedicated sockets.
    %% Keep this id eligible for a direct EVENT if no reply path exists yet.
    case connected_relay_count(State) of
        0 -> {noreply, State};
        _ -> {noreply, handle_request_event(Event, State)}
    end;
handle_cast({add_relays, NewRelays0}, State = #state{relays = Relays0}) ->
    NewRelays = sanitize_nwc_relays(NewRelays0),
    Relays = sanitize_nwc_relays(Relays0 ++ NewRelays),
    ?LOG_INFO("NWC listener relay count=~p", [length(Relays)]),
    {noreply, maybe_connect(State#state{relays = Relays, stopped = false})};
handle_cast(restart, State) ->
    close_all_conns(State),
    State0 = cancel_health_timer(cancel_reconnect_timer(State)),
    CleanRelays = sanitize_nwc_relays(State0#state.relays),
    {noreply,
        maybe_connect(
            ensure_healthcheck(State0#state{
                relays = CleanRelays,
                stopped = false,
                retry_count = 0,
                reconnect_attempt = 0,
                reconnect_timer = undefined,
                health_timer = undefined,
                conn_pid = undefined,
                stream_ref = undefined,
                sub_id = undefined,
                conns = #{},
                seen = #{},
                relay_failures = #{},
                health_status = starting
            })
        )};
handle_cast(publish_info, State) ->
    {noreply, publish_info_event(State)};
handle_cast(_Cast, State) ->
    {noreply, State}.
handle_info({timeout, Ref, connect}, State = #state{reconnect_timer = Ref}) ->
    {noreply, maybe_connect(State#state{reconnect_timer = undefined})};
handle_info({timeout, _, connect}, State) ->
    {noreply, State};
handle_info(connect, State) ->
    {noreply, maybe_connect(cancel_reconnect_timer(State))};
handle_info(healthcheck, State0) ->
    State1 = ensure_healthcheck(State0#state{health_timer = undefined}),
    State2 = log_health_transition(State1),
    {noreply, maybe_connect(State2)};
handle_info({relay_opened, Url, Owner, Pid, Ref}, #state{conns = Conns} = State) ->
    case maps:get(Url, Conns, undefined) of
        #{opening := Timer, owner := Owner} = Entry ->
            erlang:cancel_timer(Timer),
            Open = maps:remove(opening, Entry#{conn_pid => Pid, stream_ref => Ref}),
            Next = select_primary(State#state{conns = Conns#{Url => Open}}),
            {noreply, subscribe_requests_for(Pid, Ref, Next)};
        _ ->
            %% The old owner was stopped during restart or timeout.
            {noreply, State}
    end;
handle_info({open_timeout, Url, Owner}, #state{conns = Conns} = State) ->
    case maps:get(Url, Conns, undefined) of
        #{opening := _, owner := Owner} ->
            {noreply, relay_lost(Url, timeout, State)};
        _ -> {noreply, State}
    end;
handle_info({subscription_timeout, Url, SubId}, #state{conns = Conns} = State) ->
    case maps:get(Url, Conns, undefined) of
        #{sub_id := SubId, subscribed := false} ->
            {noreply, relay_lost(Url, confirmation_timeout, State)};
        _ -> {noreply, State}
    end;
handle_info({gun_response, ConnPid, StreamRef, _Fin, Status, Headers}, State) ->
    case conn_known(ConnPid, StreamRef, State) of
        true ->
            ?LOG_DEBUG(
                "NWC relay HTTP response before WS upgrade conn=~p stream=~p status=~p headers_count=~p",
                [
                    ConnPid, StreamRef, Status, safe_len(Headers)
                ]
            ),
            State1 = record_conn_failure(
                ConnPid, {websocket_upgrade_rejected, StreamRef, Status}, State
            ),
            {noreply, maybe_schedule_reconnect(State1)};
        false ->
            ?LOG_DEBUG("Ignoring gun_response from unknown conn=~p stream=~p status=~p", [
                ConnPid, StreamRef, Status
            ]),
            {noreply, State}
    end;
handle_info({gun_data, ConnPid, StreamRef, _Fin, Data}, State) ->
    case conn_known(ConnPid, StreamRef, State) of
        true ->
            ?LOG_DEBUG(
                "NWC relay HTTP body before/without WS upgrade conn=~p stream=~p bytes=~p",
                [ConnPid, StreamRef, bin_len(Data)]
            ),
            State1 = record_conn_failure(ConnPid, {unexpected_http_body, StreamRef}, State),
            {noreply, maybe_schedule_reconnect(State1)};
        false ->
            ?LOG_DEBUG("Ignoring gun_data from unknown conn=~p stream=~p bytes=~p", [
                ConnPid, StreamRef, bin_len(Data)
            ]),
            {noreply, State}
    end;
handle_info({gun_error, ConnPid, StreamRef, Reason}, State) ->
    case conn_known(ConnPid, StreamRef, State) of
        true ->
            ?LOG_DEBUG("NWC relay gun_error conn=~p stream=~p reason=~p", [
                ConnPid, StreamRef, Reason
            ]),
            State1 = record_conn_failure(ConnPid, {gun_error, Reason}, State),
            {noreply, maybe_schedule_reconnect(State1)};
        false ->
            ?LOG_DEBUG("Ignoring gun_error from unknown relay conn=~p stream=~p reason=~p", [
                ConnPid, StreamRef, Reason
            ]),
            {noreply, State}
    end;
handle_info({gun_error, ConnPid, Reason}, State) ->
    case conn_known_pid(ConnPid, State) of
        true ->
            ?LOG_DEBUG("NWC relay gun_error conn=~p reason=~p", [ConnPid, Reason]),
            State1 = record_conn_failure(ConnPid, {gun_error, Reason}, State),
            {noreply, maybe_schedule_reconnect(State1)};
        false ->
            ?LOG_DEBUG("Ignoring gun_error from unknown relay conn=~p reason=~p", [
                ConnPid, Reason
            ]),
            {noreply, State}
    end;
handle_info({gun_ws, ConnPid, StreamRef, {text, Msg}}, State) ->
    case connection(ConnPid, StreamRef, State) of
        {Url, #{sub_id := Id} = Entry} when is_binary(Id) ->
            {noreply, handle_frame(Msg, Url, Entry, State)};
        _ -> {noreply, State}
    end;
handle_info({gun_ws, ConnPid, StreamRef, close}, State) ->
    handle_info({gun_ws, ConnPid, StreamRef, {close, 0, <<>>}}, State);
handle_info({gun_ws, ConnPid, StreamRef, {close, _, _}}, State) ->
    case connection(ConnPid, StreamRef, State) of
        {Url, _} -> {noreply, relay_lost(Url, websocket_closed, State)};
        _ -> {noreply, State}
    end;
handle_info({gun_down, ConnPid, Protocol, Reason, KilledStreams}, State) ->
    case conn_known_pid(ConnPid, State) of
        true ->
            ?LOG_DEBUG(
                "NWC relay connection down conn=~p protocol=~p reason=~p killed_streams=~p",
                [ConnPid, Protocol, Reason, safe_len(KilledStreams)]
            ),
            State1 = record_conn_failure(
                ConnPid, {gun_down, Protocol, Reason, KilledStreams}, State
            ),
            {noreply, maybe_schedule_reconnect(State1)};
        false ->
            ?LOG_DEBUG("Ignoring gun_down from unknown relay conn=~p reason=~p", [
                ConnPid, Reason
            ]),
            {noreply, State}
    end;
handle_info({gun_down, ConnPid, Protocol, Reason, KilledStreams, Unprocessed}, State) ->
    case conn_known_pid(ConnPid, State) of
        true ->
            ?LOG_DEBUG(
                "NWC relay connection down conn=~p protocol=~p reason=~p killed_streams=~p unprocessed=~p",
                [ConnPid, Protocol, Reason, safe_len(KilledStreams), safe_len(Unprocessed)]
            ),
            State1 = record_conn_failure(
                ConnPid, {gun_down, Protocol, Reason, KilledStreams, Unprocessed}, State
            ),
            {noreply, maybe_schedule_reconnect(State1)};
        false ->
            ?LOG_DEBUG("Ignoring gun_down from unknown relay conn=~p reason=~p", [
                ConnPid, Reason
            ]),
            {noreply, State}
    end;
handle_info({'EXIT', Pid, Reason}, #state{conns = Conns} = State) ->
    case [U || {U, #{owner := P}} <- maps:to_list(Conns), P =:= Pid] of
        [Url] -> {noreply, relay_lost(Url, Reason, State)};
        [] ->
            %% Also accept EXIT from a pre-upgrade directly linked Gun pid.
            case conn_known_pid(Pid, State) of
                true -> {noreply, maybe_schedule_reconnect(record_conn_failure(Pid, closed, State))};
                false -> {noreply, State}
            end
    end;
handle_info(Info, State) ->
    ?LOG_DEBUG("Ignoring unhandled info shape=~p", [term_shape(Info)]),
    {noreply, State}.

terminate(_Reason, State) ->
    close_all_conns(State),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

relays(Opts) ->
    case proplists:get_value(relays, Opts, undefined) of
        undefined ->
            Configured =
                case application:get_env(damage, nwc_relays) of
                    {ok, Rs} when is_list(Rs) -> Rs;
                    _ -> damage_nostr:configured_relays()
                end,
            sanitize_nwc_relays(Configured);
        Relays when is_list(Relays) ->
            sanitize_nwc_relays(Relays)
    end.

resolve_service_pubkey(CryptoHandler) ->
    case damage_otp_compat:catch_value(fun() -> apply(CryptoHandler, service_pubkey_hex, []) end) of
        PubKey when is_binary(PubKey) ->
            PubKey;
        _ ->
            case
                damage_otp_compat:catch_value(fun() -> apply(CryptoHandler, public_key_hex, []) end)
            of
                PubKey when is_binary(PubKey) ->
                    PubKey;
                _ ->
                    undefined
            end
    end.

maybe_connect(State0 = #state{relays = Relays0}) ->
    State = ensure_service_pubkey(State0#state{stopped = false}),
    Relays = sanitize_nwc_relays(Relays0),
    State1 = lists:foldl(fun ensure_relay_connected/2, State#state{relays = Relays}, Relays),
    maybe_schedule_reconnect(State1).

restart() ->
    gen_server:cast(?MODULE, restart).

%% Keep Gun ownership in one linked worker per configured URL. A timeout
%% opening one relay must not block inbound requests or state_summary/0.
relay_owner(Listener, Relay = #{url := Url}) ->
    case damage_nostr:open_relay_ws(Relay, #{connect_timeout => 5000, proxy => direct}) of
        {ok, Pid, Ref} ->
            Monitor = erlang:monitor(process, Pid),
            Listener ! {relay_opened, Url, self(), Pid, Ref},
            forward_frames(Listener, Pid, Monitor);
        {error, Reason} ->
            exit({connect_failed, Reason})
    end.

forward_frames(Listener, Pid, Monitor) ->
    receive
        {'DOWN', Monitor, process, Pid, _} -> exit(closed);
        Msg when is_tuple(Msg), tuple_size(Msg) >= 2, element(2, Msg) =:= Pid ->
            Listener ! Msg,
            forward_frames(Listener, Pid, Monitor);
        _ -> forward_frames(Listener, Pid, Monitor)
    end.

schedule_reconnect(#state{reconnect_timer = Timer} = State) when is_reference(Timer) ->
    State;
schedule_reconnect(
    #state{reconnect_ms = BaseMs, max_reconnect_ms = MaxMs, reconnect_attempt = Attempt} = State
) ->
    DelayMs = backoff_ms(BaseMs, MaxMs, Attempt),
    Timer = erlang:start_timer(DelayMs, self(), connect),
    ?LOG_DEBUG(
        "NWC listener reconnect scheduled delay_ms=~p attempt=~p missing_relays=~p connected=~p", [
            DelayMs, Attempt + 1, missing_relay_count(State), connected_relay_count(State)
        ]
    ),
    State#state{
        reconnect_timer = Timer,
        reconnect_attempt = Attempt + 1,
        retry_count = Attempt + 1,
        stopped = false
    }.

backoff_ms(BaseMs, MaxMs, Attempt) ->
    min(MaxMs, BaseMs bsl min(Attempt, 6)).

cancel_reconnect_timer(#state{reconnect_timer = Timer} = State) when is_reference(Timer) ->
    erlang:cancel_timer(Timer),
    State#state{reconnect_timer = undefined};
cancel_reconnect_timer(State) ->
    State.

ensure_healthcheck(#state{health_timer = Timer} = State) when is_reference(Timer) ->
    State;
ensure_healthcheck(#state{healthcheck_ms = Ms} = State) when is_integer(Ms), Ms > 0 ->
    Timer = erlang:send_after(Ms, self(), healthcheck),
    State#state{health_timer = Timer};
ensure_healthcheck(State) ->
    State.

cancel_health_timer(#state{health_timer = Timer} = State) when is_reference(Timer) ->
    erlang:cancel_timer(Timer),
    State#state{health_timer = undefined};
cancel_health_timer(State) ->
    State.

publish_info_event(#state{conns = Conns} = State) when map_size(Conns) =:= 0 ->
    State;
publish_info_event(#state{service_pubkey = undefined} = State) ->
    State;
publish_info_event(#state{conns = Conns} = State) ->
    case create_info_event_msg(State) of
        {ok, Msg, EventId} ->
            case fanout_ws_text(Conns, Msg) of
                {ok, OkUrls, Results} ->
                    ?LOG_INFO(
                        "Published NWC info event id=~p ok_relays=~p results=~p",
                        [EventId, OkUrls, Results]
                    ),
                    State;
                {error, Results} ->
                    ?LOG_WARNING(
                        "Failed to publish NWC info event to any relay results=~p",
                        [Results]
                    ),
                    State
            end;
        {error, Reason} ->
            ?LOG_WARNING("Failed to build NWC info event: ~p", [Reason]),
            State
    end.

publish_info_event_to_conn(_ConnPid, _StreamRef, #state{service_pubkey = undefined} = State) ->
    State;
publish_info_event_to_conn(ConnPid, StreamRef, State) ->
    case create_info_event_msg(State) of
        {ok, Msg, EventId} ->
            case safe_send_ws_text(ConnPid, StreamRef, Msg) of
                ok ->
                    ?LOG_INFO(
                        "Published NWC info event id=~p conn=~p stream=~p",
                        [EventId, ConnPid, StreamRef]
                    ),
                    State;
                Error ->
                    ?LOG_WARNING(
                        "Failed to publish NWC info event id=~p conn=~p stream=~p error=~p",
                        [EventId, ConnPid, StreamRef, Error]
                    ),
                    State
            end;
        {error, Reason} ->
            ?LOG_WARNING("Failed to build NWC info event: ~p", [Reason]),
            State
    end.

create_info_event_msg(#state{crypto_handler = CryptoHandler}) ->
    Content = iolist_to_binary(string:join([binary_to_list(M) || M <- supported_methods()], " ")),
    Tags = [[<<"encryption">>, <<"nip04">>]],
    case create_signed_event(CryptoHandler, ?INFO_KIND, Content, Tags) of
        {ok, Event} ->
            EventId = maps:get(<<"id">>, Event, maps:get(id, Event, undefined)),
            {ok, jsx:encode([<<"EVENT">>, Event]), EventId};
        Error ->
            Error
    end.

-ifdef(TEST).
handle_ws_message(Msg, State = #state{conns = #{<<"fixture">> := Entry}}) ->
    handle_frame(Msg, <<"fixture">>, Entry, State).
-endif.

%% A local send only queues the REQ. Accept evidence from its specific
%% socket, stream and subscription. Never reflect relay-supplied text.
handle_frame(Msg, Url, Entry = #{sub_id := SubId}, State) ->
    try jsx:decode(Msg, [return_maps]) of
        [<<"EVENT">>, SubId, Event] when is_map(Event) ->
            handle_request_event(Event, State, {Url, Entry});
        [<<"OK">>, Id, Accepted, Message] when is_binary(Id), byte_size(Id) =:= 64,
                                               is_boolean(Accepted), is_binary(Message) ->
            Tracker = damage_nwc_reply_observations:ack(maps:get(replies, Entry, #{}),
                Id, Accepted, erlang:monotonic_time(millisecond)),
            State#state{conns = (State#state.conns)#{Url => Entry#{replies => Tracker}}};
        [<<"EOSE">>, SubId] ->
            confirm_subscription(Url, Entry, State);
        [<<"CLOSED">>, SubId, _ | _] ->
            relay_lost(Url, subscription_closed, State);
        _ -> State
    catch
        _:_ -> State
    end.

handle_request_event(Event, State) ->
    handle_request_event(Event, State, none).

handle_request_event(Event, #state{seen = Seen, service_pubkey = Wallet} = State, Source)
    when is_map(Event) ->
    EventId = maps:get(<<"id">>, Event, maps:get(id, Event, undefined)),
    case maps:is_key(EventId, Seen) of
        true -> State;
        false ->
            case damage_nwc_request_event:verify(Event, Wallet) of
                {ok, #{id := EventId} = Verified} ->
                    Wire = maps:from_list([{atom_to_binary(K), V} || {K, V} <- maps:to_list(Verified)]),
                    Next = case Source of
                        {Url, Entry} -> confirm_subscription(Url, Entry, State);
                        none -> State
                    end,
                    handle_new_request_event(Wire, Next#state{seen = maps:put(EventId, true, Seen)});
                {error, _} -> State
            end
    end;
handle_request_event(_, State, _) ->
    State.

handle_new_request_event(Event, #state{crypto_handler = CryptoHandler} = State) ->
    case decode_request(CryptoHandler, Event) of
        {ok, RequestCtx} ->
            Method = case maps:get(<<"method">>, RequestCtx, undefined) of
                M when is_binary(M), byte_size(M) =< 64 -> M;
                _ -> <<"unknown">>
            end,
            ClientPub = maps:get(<<"pubkey">>, Event, undefined),
            RequestId = maps:get(<<"id">>, Event, undefined),
            ResponsePayload =
                case damage_nwc_request_handler:handle_nip47_request(RequestCtx) of
                    {ok, Response0} ->
                        nwc_success_payload(Method, Response0);
                    {error, Error0} ->
                        nwc_error_payload(Method, Error0);
                    Response0 when is_map(Response0) ->
                        nwc_success_payload(Method, Response0);
                    Other ->
                        nwc_error_payload(
                            Method,
                            #{<<"code">> => <<"INTERNAL">>, <<"message">> => to_binary(Other)}
                        )
                end,
            log_response_payload(Method, ClientPub, RequestId, ResponsePayload),
            {Res, Updated} = send_response(Event, ResponsePayload, State),
            ?LOG_DEBUG("Send NIP-47 response result=~p payload_summary=~p", [
                Res, response_payload_summary(ResponsePayload)
            ]),
            Updated;
        {error, Reason} ->
            %% Do not respond when decrypt/parse failed. We cannot know the
            %% correct client/session semantics, and strict clients may treat a
            %% bogus encrypted error as a wallet response.
            ?LOG_WARNING("Ignoring undecodable NIP-47 request reason=~p event=~p", [
                nwc_error_summary(Reason), event_summary(Event)
            ]),
            State
    end.
nwc_success_payload(Method, Result0) ->
    Result = normalize_nwc_result(Method, Result0),
    #{
        <<"result_type">> => Method,
        <<"error">> => null,
        <<"result">> => Result,
        %% Compatibility alias for clients/probes that still look for response.
        <<"response">> => Result
    }.

nwc_error_payload(Method, Error0) ->
    Error = normalize_nwc_error(Error0),
    #{
        <<"result_type">> => Method,
        <<"error">> => Error,
        <<"result">> => null,
        <<"response">> => null
    }.

normalize_nwc_result(<<"get_balance">>, Result0) ->
    Result = normalize_map(Result0),
    #{<<"balance">> => maps:get(<<"balance">>, Result, 0)};
normalize_nwc_result(_Method, Result0) ->
    normalize_map(Result0).

normalize_nwc_error(#{error := E}) ->
    normalize_nwc_error(E);
normalize_nwc_error(#{<<"error">> := E}) ->
    normalize_nwc_error(E);
normalize_nwc_error(#{code := Code, message := Message}) ->
    #{<<"code">> => to_binary(Code), <<"message">> => to_binary(Message)};
normalize_nwc_error(#{<<"code">> := Code, <<"message">> := Message}) ->
    #{<<"code">> => to_binary(Code), <<"message">> => to_binary(Message)};
normalize_nwc_error(Other) ->
    #{<<"code">> => <<"INTERNAL">>, <<"message">> => to_binary(Other)}.

log_response_payload(Method, ClientPub, RequestId, #{<<"error">> := null}) ->
    ?LOG_INFO("NIP-47 response ok method=~p client=~p request_id=~p", [
        Method, short_bin(ClientPub), short_bin(RequestId)
    ]);
log_response_payload(Method, ClientPub, RequestId, #{<<"error">> := Error}) ->
    ?LOG_WARNING("NIP-47 response error method=~p client=~p request_id=~p error=~p", [
        Method, short_bin(ClientPub), short_bin(RequestId), Error
    ]).

response_payload_summary(Payload) when is_map(Payload) ->
    #{
        result_type => maps:get(<<"result_type">>, Payload, undefined),
        error => term_shape(maps:get(<<"error">>, Payload, undefined)),
        result => term_shape(maps:get(<<"result">>, Payload, undefined)),
        response => term_shape(maps:get(<<"response">>, Payload, undefined))
    }.

nwc_error_summary(invalid_request_json) -> invalid_request_json;
nwc_error_summary({request_decrypt_failed, _}) -> decryption_failed;
nwc_error_summary(_) -> request_failed.

decode_request(CryptoHandler, Event) ->
    ClientPub = maps:get(<<"pubkey">>, Event, undefined),
    case
        damage_otp_compat:catch_value(fun() -> apply(CryptoHandler, nwc_decode_request, [Event]) end)
    of
        {ok, #{<<"method">> := Method} = Req0} when is_binary(Method), byte_size(Method) =< 64 ->
            {ok, ensure_client_pubkey(Req0, ClientPub)};
        {ok, _} ->
            {error, invalid_request_json};
        {'EXIT', Reason} ->
            {error, Reason};
        Error ->
            {error, Error}
    end.

ensure_client_pubkey(Req, ClientPub) ->
    %% Only the verified envelope identifies the requesting client.
    maps:put(<<"client_pubkey">>, ClientPub, maps:remove(client_pubkey, Req)).

send_response(_Event, _Payload, #state{conns = Conns} = State) when map_size(Conns) =:= 0 ->
    {publication_failed, State};
send_response(Event, Payload, State = #state{crypto_handler = CryptoHandler, conns = Conns}) ->
    case encode_response(CryptoHandler, Event, Payload) of
        {ok, ResponseEvent} ->
            ResponseId = maps:get(<<"id">>, ResponseEvent, undefined),
            Msg = jsx:encode([<<"EVENT">>, ResponseEvent]),
            {Status, Sent} = case fanout_ws_text(Conns, Msg) of
                {ok, _, Results} -> {queued, Results};
                {error, Results} ->
                    ?LOG_WARNING("NWC response could not be queued on any relay results=~p",
                                 [compact_term(Results)]),
                    {publication_failed, Results}
            end,
            Now = erlang:monotonic_time(millisecond),
            Updated = lists:foldl(fun({Url, Result}, Acc) ->
                Entry = maps:get(Url, Acc),
                Tracker = damage_nwc_reply_observations:sent(maps:get(replies, Entry, #{}),
                    ResponseId, Result, Now),
                Acc#{Url => Entry#{replies => Tracker}}
            end, Conns, Sent),
            {Status, State#state{conns = Updated}};
        {error, _} ->
            ?LOG_WARNING("Failed to encode NIP-47 response"),
            {publication_failed, State}
    end.

encode_response(CryptoHandler, Event, Payload) ->
    case
        damage_otp_compat:catch_value(fun() ->
            apply(CryptoHandler, nwc_encode_response, [Event, Payload, ?RESPONSE_KIND])
        end)
    of
        {ok, _Event} = Ok ->
            Ok;
        {'EXIT', Reason} ->
            {error, Reason};
        Error ->
            {error, Error}
    end.

create_signed_event(CryptoHandler, Kind, Content, Tags) ->
    case
        damage_otp_compat:catch_value(fun() ->
            apply(CryptoHandler, create_signed_event, [Kind, Content, Tags])
        end)
    of
        {ok, _Event} = Ok ->
            Ok;
        {'EXIT', Reason} ->
            {error, Reason};
        Error ->
            {error, Error}
    end.

fanout_ws_text(Conns, Msg) ->
    Results =
        maps:fold(
            fun
                (Url, #{conn_pid := Pid, stream_ref := Ref, subscribed := true}, Acc) ->
                    [{Url, safe_send_ws_text(Pid, Ref, Msg)} | Acc];
                (_, _, Acc) ->
                    Acc
            end,
            [],
            Conns
        ),
    OkUrls = [Url || {Url, ok} <- Results],
    case OkUrls of
        [] -> {error, Results};
        _ -> {ok, OkUrls, Results}
    end.

safe_send_ws_text(ConnPid, StreamRef, Msg) ->
    try send_ws_text(ConnPid, StreamRef, Msg) of
        ok -> ok;
        Other -> {error, Other}
    catch
        Class:Reason ->
            {error, {Class, Reason}}
    end.
send_ws_text(ConnPid, StreamRef, Msg) ->
    ?LOG_DEBUG("send_ws_text conn=~p stream=~p bytes=~p", [ConnPid, StreamRef, bin_len(Msg)]),
    gun:ws_send(ConnPid, StreamRef, {text, Msg}).

subscription_id() ->
    iolist_to_binary(io_lib:format("nwc-~p", [erlang:unique_integer([positive])])).

to_binary(Bin) when is_binary(Bin) ->
    Bin;
to_binary(List) when is_list(List) ->
    unicode:characters_to_binary(List);
to_binary(Atom) when is_atom(Atom) ->
    atom_to_binary(Atom, utf8);
to_binary(Int) when is_integer(Int) ->
    integer_to_binary(Int);
to_binary(Other) ->
    iolist_to_binary(io_lib:format("~p", [Other])).

normalize_map(Map) when is_map(Map) ->
    maps:from_list([{to_binary(K), normalize_value(V)} || {K, V} <- maps:to_list(Map)]).

normalize_value(V) when is_map(V) ->
    normalize_map(V);
normalize_value([]) -> [];
normalize_value(V) when is_list(V) ->
    case io_lib:printable_list(V) of
        true -> to_binary(V);
        false -> [normalize_value(I) || I <- V]
    end;
normalize_value(V) ->
    V.
nwc_relays(Conn) ->
    Relays0 =
        case Conn of
            #{relays := Rs} when is_list(Rs), Rs =/= [] ->
                Rs;
            #{<<"relays">> := Rs} when is_list(Rs), Rs =/= [] ->
                Rs;
            #{relay := R} ->
                [R];
            #{<<"relay">> := R} ->
                [R];
            _ ->
                damage_nostr:configured_relays()
        end,
    sanitize_nwc_relays(Relays0).

ensure_relay_connected(Relay, State = #state{conns = Conns}) ->
    Url = maps:get(url, Relay),
    case relay_retry_action(Url, State) of
        try_connect when is_reference(State#state.reconnect_timer),
                         is_map_key(Url, State#state.relay_failures) ->
            %% A health tick or add_relays cast must not bypass backoff.
            State;
        try_connect ->
            ensure_relay_connected_now(Relay, Url, Conns, State);
        _ -> State
    end.

ensure_relay_connected_now(Relay, Url, Conns, State) ->
    case maps:get(Url, Conns, undefined) of
        #{opening := _} -> State;
        #{conn_pid := Pid, stream_ref := Ref} = Entry ->
            case live(Entry) of
                false -> relay_lost(Url, closed, State);
                true when is_map_key(sub_id, Entry) -> State;
                true -> subscribe_requests_for(Pid, Ref, State)
            end;
        undefined ->
            Listener = self(),
            Owner = spawn_link(fun() -> relay_owner(Listener, Relay) end),
            Timer = erlang:send_after(?OPEN_TIMEOUT_MS, self(), {open_timeout, Url, Owner}),
            Entry = #{relay => Relay, owner => Owner, opening => Timer, subscribed => false},
            State#state{conns = Conns#{Url => Entry}}
    end.

subscribe_requests_for(_ConnPid, _StreamRef, #state{service_pubkey = undefined} = State) ->
    ?LOG_WARNING("NWC listener has no service pubkey, skipping subscription.", []),
    State;
subscribe_requests_for(ConnPid, StreamRef, #state{service_pubkey = PubKey} = State) ->
    SubId = subscription_id(),
    Filter = #{
        <<"kinds">> => [?REQUEST_KIND],
        <<"#p">> => [PubKey]
    },
    Msg = jsx:encode([<<"REQ">>, SubId, Filter]),
    {Url, Entry} = connection(ConnPid, StreamRef, State),
    case safe_send_ws_text(ConnPid, StreamRef, Msg) of
        ok ->
            Timer = erlang:send_after(?CONFIRM_TIMEOUT_MS, self(), {subscription_timeout, Url, SubId}),
            Conns = (State#state.conns)#{Url => Entry#{sub_id => SubId, confirming => Timer}},
            State#state{conns = Conns, sub_id = SubId};
        _ ->
            relay_lost(Url, subscribe_failed, State)
    end.

confirm_subscription(_, #{subscribed := true}, State) -> State;
confirm_subscription(Url, Entry = #{conn_pid := Pid, stream_ref := Ref, confirming := Timer}, State) ->
    erlang:cancel_timer(Timer),
    Active = maps:remove(confirming, Entry#{subscribed => true,
        subscribed_at_ms => erlang:system_time(millisecond)}),
    Conns = (State#state.conns)#{Url => Active},
    Next = clear_relay_failure(Url, State#state{conns = Conns}),
    publish_info_event_to_conn(Pid, Ref, maybe_schedule_reconnect(Next)).

connection(Pid, Ref, #state{conns = Conns}) ->
    case [{U, E} || {U, #{conn_pid := P, stream_ref := R} = E} <- maps:to_list(Conns),
                    Pid =:= P, Ref =:= R] of
        [Match] -> Match;
        [] -> undefined
    end.

conn_known(Pid, Ref, State) ->
    connection(Pid, Ref, State) =/= undefined.

live(#{conn_pid := Pid} = Entry) when is_pid(Pid) ->
    is_process_alive(Pid) andalso is_process_alive(maps:get(owner, Entry, Pid));
live(_) -> false.

subscribed(#{subscribed := true} = Entry) -> live(Entry);
subscribed(_) -> false.

select_primary(State = #state{conns = Conns, conn_pid = Current}) ->
    case [E || #{conn_pid := _} = E <- maps:values(Conns)] of
        [] -> State#state{conn_pid = undefined, stream_ref = undefined, relay_path = "/"};
        [#{conn_pid := P, stream_ref := R} | _] ->
            case conn_known_pid(Current, State) of
                true -> State;
                %% All approved URLs use the root path. damage_gun handles TLS.
                false -> State#state{conn_pid = P, stream_ref = R, relay_path = "/"}
            end
    end.

close_entry(Entry) ->
    [erlang:cancel_timer(T) || Key <- [opening, confirming],
                               T <- [maps:get(Key, Entry, undefined)], is_reference(T)],
    case Entry of
        #{conn_pid := Pid} -> damage_otp_compat:catch_value(fun() -> gun:close(Pid) end);
        _ -> ok
    end,
    case Entry of
        #{owner := Owner} -> exit(Owner, shutdown);
        _ -> ok
    end.

close_all_conns(#state{conns = Conns}) ->
    lists:foreach(fun close_entry/1, maps:values(Conns)).

summarize_state(
    #state{
        relays = Relays,
        service_pubkey = ServicePubKey,
        sub_id = SubId,
        conns = Conns,
        stopped = Stopped,
        retry_count = RetryCount,
        max_retries = MaxRetries,
        reconnect_attempt = Attempt,
        reconnect_timer = ReconnectTimer,
        health_timer = HealthTimer,
        min_connected_relays = MinConnected,
        relay_failures = RelayFailures
    } = State
) ->
    #{
        relays => Relays,
        service_pubkey => ServicePubKey,
        sub_id => SubId,
        stopped => Stopped,
        retry_count => RetryCount,
        max_retries => MaxRetries,
        reconnect_attempt => Attempt,
        reconnect_timer_active => is_reference(ReconnectTimer),
        health_timer_active => is_reference(HealthTimer),
        health_status => relay_health(State),
        relay_health => [relay_status(Url, State) || #{url := Url} <- Relays],
        min_connected_relays => MinConnected,
        relay_failures => RelayFailures,
        missing_relay_count => missing_relay_count(State),
        connected_count => connected_relay_count(State),
        connected_relays =>
            [
                #{
                    url => Url,
                    subscribed => subscribed(Entry),
                    pending => maps:is_key(confirming, Entry),
                    subscribed_at_ms => maps:get(subscribed_at_ms, Entry, undefined),
                    sub_id => maps:get(sub_id, Entry, undefined),
                    conn_pid => maps:get(conn_pid, Entry, undefined),
                    stream_ref => maps:get(stream_ref, Entry, undefined)
                }
             || {Url, #{conn_pid := _} = Entry} <- maps:to_list(Conns)
            ]
    }.

relay_status(Url, State = #state{conns = Conns, relay_failures = Failures}) ->
    Entry = maps:get(Url, Conns, #{}),
    Failure = maps:get(Url, Failures, #{}),
    Now = erlang:monotonic_time(millisecond),
    {Phase, Delay} = case {subscribed(Entry), Entry, retry_state(Failure, Now)} of
        {true, _, _} -> {subscribed, 0};
        {_, #{opening := _}, _} -> {pending, 0};
        {_, #{confirming := _}, _} -> {pending, 0};
        {_, _, disabled} -> {disabled, 0};
        {_, _, wait} -> {cooldown, maps:get(circuit_until_ms, Failure) - Now};
        _ when map_size(Failure) > 0 ->
            Time = case State#state.reconnect_timer of
                T when is_reference(T) -> erlang:read_timer(T);
                _ -> false
            end,
            {retrying, case Time of false -> 0; _ -> Time end};
        _ -> {disconnected, 0}
    end,
    #{url => Url, state => Phase, attempts => maps:get(attempt, Failure, 0),
      retry_after_ms => Delay, subscribed_at_ms => maps:get(subscribed_at_ms, Entry, undefined),
      replies => case Phase of
          subscribed -> damage_nwc_reply_observations:summary(maps:get(replies, Entry, #{}), Now);
          _ -> null
      end,
      last_failure => failure_kind(maps:get(last_reason, Failure, none))}.

failure_kind({connect_failed, Why}) -> failure_kind(Why);
failure_kind({websocket_upgrade_rejected, _, S}) -> failure_kind({upgrade_failed, S, []});
failure_kind({upgrade_failed, 429, _}) -> rate_limited;
failure_kind({upgrade_failed, S, _}) when S =:= 401; S =:= 403 -> access_denied;
failure_kind(Reason) when Reason =:= subscription_closed; Reason =:= websocket_closed;
                          Reason =:= confirmation_timeout; Reason =:= none;
                          Reason =:= rate_limited; Reason =:= access_denied -> Reason;
failure_kind(_) -> connection_failed.

ensure_service_pubkey(#state{service_pubkey = undefined, crypto_handler = CryptoHandler} = State) ->
    case resolve_service_pubkey(CryptoHandler) of
        PubKey when is_binary(PubKey) ->
            ?LOG_INFO("NWC listener resolved service pubkey ~p", [PubKey]),
            State#state{service_pubkey = PubKey};
        _ ->
            State
    end;
ensure_service_pubkey(State) ->
    State.
missing_relay_count(#state{relays = Relays, conns = Conns}) ->
    length([U || #{url := U} <- Relays, not subscribed(maps:get(U, Conns, #{}))]).

record_conn_failure(Pid, Reason, #state{conns = Conns} = State) ->
    case [U || {U, #{conn_pid := P}} <- maps:to_list(Conns), P =:= Pid] of
        [Url] -> remove_failed(Url, Reason, State);
        [] -> State
    end.

remove_failed(Url, Reason, State = #state{conns = Conns}) ->
    {Entry, Rest} = maps:take(Url, Conns),
    close_entry(Entry),
    Clean = select_primary(State#state{conns = Rest}),
    record_relay_failure(maps:get(relay, Entry), Reason, Clean).

relay_lost(Url, Reason, State) ->
    maybe_schedule_reconnect(remove_failed(Url, Reason, State)).

maybe_schedule_reconnect(State0) ->
    State = log_health_transition(State0),
    case has_retryable_missing_relays(State) of
        true -> schedule_reconnect(State);
        false -> cancel_reconnect_timer(State#state{reconnect_attempt = 0, retry_count = 0})
    end.

connected_relay_count(#state{conns = Conns}) ->
    length([ok || Entry <- maps:values(Conns), subscribed(Entry)]).

required_connected_relays(#state{min_connected_relays = Min}) ->
    Min.

relay_health(#state{relays = []}) -> no_relays;
relay_health(State) ->
    Required = required_connected_relays(State),
    Connected = connected_relay_count(State),
    case Required of
        0 -> no_relays;
        _ when Connected >= Required -> healthy;
        _ -> degraded
    end.

log_health_transition(State = #state{health_status = Old}) ->
    New = relay_health(State),
    case {Old, New} of
        {New, New} ->
            State;
        {_, healthy} ->
            ?LOG_INFO(
                "NWC listener relay health recovered connected=~p required=~p missing_relays=~p",
                [
                    connected_relay_count(State),
                    required_connected_relays(State),
                    missing_relay_count(State)
                ]
            ),
            State#state{health_status = healthy};
        {_, degraded} ->
            ?LOG_WARNING(
                "NWC listener relay health degraded connected=~p required=~p missing_relays=~p",
                [
                    connected_relay_count(State),
                    required_connected_relays(State),
                    missing_relay_count(State)
                ]
            ),
            State#state{health_status = degraded};
        {_, no_relays} ->
            State#state{health_status = no_relays}
    end.

relay_retry_action(Url, #state{relay_failures = Failures}) ->
    retry_state(maps:get(Url, Failures, #{}), erlang:monotonic_time(millisecond)).

%% Older listener states store 0 for no circuit. Monotonic time frequently
%% starts negative on BEAM, so comparing that sentinel would suppress retries.
retry_state(#{disabled := true}, _) -> disabled;
retry_state(#{circuit_until_ms := Until}, Now) when is_integer(Until), Until =/= 0, Until > Now -> wait;
retry_state(_, _) -> try_connect.

record_relay_failure(
    Relay,
    Reason,
    State = #state{
        relay_failures = Failures0,
        max_retries = MaxRetries,
        circuit_open_ms = CircuitOpenMs
    }
) ->
    Url = maps:get(url, Relay),
    Prev = maps:get(Url, Failures0, #{}),
    SafeReason = failure_kind(Reason),
    case classify_relay_failure(Reason) of
        permanent ->
            case maps:get(disabled, Prev, false) of
                true ->
                    ok;
                false ->
                    ?LOG_ERROR(
                        "NWC relay disabled after unrecoverable failure relay=~p reason=~p",
                        [relay_summary(Relay), SafeReason]
                    )
            end,
            Failures = maps:put(
                Url,
                Prev#{disabled => true, last_reason => SafeReason,
                      attempt => maps:get(attempt, Prev, 0) + 1},
                Failures0
            ),
            State#state{relay_failures = Failures};
        retryable ->
            Attempt = maps:get(attempt, Prev, 0) + 1,
            Now = erlang:monotonic_time(millisecond),
            case Attempt >= MaxRetries of
                true ->
                    Until = Now + CircuitOpenMs,
                    ?LOG_WARNING(
                        "NWC relay circuit opened relay=~p failures=~p cooldown_ms=~p reason=~p",
                        [relay_summary(Relay), Attempt, CircuitOpenMs, SafeReason]
                    ),
                    Failures = maps:put(
                        Url,
                        Prev#{
                            attempt => Attempt,
                            circuit_until_ms => Until,
                            disabled => false,
                            last_reason => SafeReason
                        },
                        Failures0
                    ),
                    State#state{relay_failures = Failures};
                false ->
                    ?LOG_DEBUG(
                        "NWC relay connect failed relay=~p attempt=~p reason=~p",
                        [relay_summary(Relay), Attempt, SafeReason]
                    ),
                    Failures = maps:put(
                        Url,
                        Prev#{
                            attempt => Attempt,
                            circuit_until_ms => undefined,
                            disabled => false,
                            last_reason => SafeReason
                        },
                        Failures0
                    ),
                    State#state{relay_failures = Failures}
            end
    end.

clear_relay_failure(Url, State = #state{relay_failures = Failures0}) ->
    case maps:take(Url, Failures0) of
        {Prev, Failures} ->
            ?LOG_INFO(
                "NWC relay recovered relay=~p previous_failures=~p",
                [Url, maps:get(attempt, Prev, 0)]
            ),
            State#state{relay_failures = Failures};
        error ->
            State
    end.

has_retryable_missing_relays(State = #state{relays = Relays, conns = Conns}) ->
    lists:any(
        fun(Relay) ->
            Url = maps:get(url, Relay),
            Entry = maps:get(Url, Conns, #{}),
            not subscribed(Entry) andalso relay_retry_action(Url, State) =/= disabled
        end,
        Relays
    ).

classify_relay_failure({connect_failed, Reason}) ->
    classify_relay_failure(Reason);
classify_relay_failure({await_up_failed, Reason}) ->
    classify_relay_failure(Reason);
classify_relay_failure({await_up_exit, Reason}) ->
    classify_relay_failure(Reason);
classify_relay_failure({gun_error, Reason}) ->
    classify_relay_failure(Reason);
classify_relay_failure({connection_exit, Reason}) ->
    classify_relay_failure(Reason);
classify_relay_failure(timeout) ->
    retryable;
classify_relay_failure(closed) ->
    retryable;
classify_relay_failure(econnrefused) ->
    retryable;
classify_relay_failure(econnreset) ->
    retryable;
classify_relay_failure(enetunreach) ->
    retryable;
classify_relay_failure(ehostunreach) ->
    retryable;
classify_relay_failure({websocket_upgrade_rejected, _, Status}) when Status =:= 408; Status =:= 429 ->
    retryable;
classify_relay_failure({websocket_upgrade_rejected, _, Status}) when Status >= 500 -> retryable;
classify_relay_failure({upgrade_failed, Status, _}) when Status =:= 408; Status =:= 429 -> retryable;
classify_relay_failure({upgrade_failed, Status, _}) when Status >= 500 -> retryable;
classify_relay_failure({websocket_upgrade_rejected, _, Status}) when Status >= 400, Status < 500 ->
    permanent;
classify_relay_failure({upgrade_failed, Status, _}) when Status >= 400, Status < 500 -> permanent;
classify_relay_failure({invalid_ws_protocol, _}) ->
    permanent;
classify_relay_failure({unsupported_scheme, _}) ->
    permanent;
classify_relay_failure({bad_relay_url, _}) ->
    permanent;
classify_relay_failure(_) ->
    retryable.

app_env_int(Key, Default) ->
    case application:get_env(damage, Key) of
        {ok, V} when is_integer(V) -> V;
        {ok, V} when is_binary(V) ->
            try
                binary_to_integer(V)
            catch
                _:_ -> Default
            end;
        {ok, V} when is_list(V) ->
            try
                list_to_integer(V)
            catch
                _:_ -> Default
            end;
        _ ->
            Default
    end.

conn_known_pid(ConnPid, #state{conns = Conns}) when is_pid(ConnPid) ->
    lists:any(
        fun
            (#{conn_pid := P}) -> P =:= ConnPid;
            (_) -> false
        end,
        maps:values(Conns)
    );
conn_known_pid(_, _) ->
    false.

%% --- compact/safe logging helpers ---

event_summary(Event) when is_map(Event) ->
    Content = maps:get(<<"content">>, Event, <<>>),
    Tags = maps:get(<<"tags">>, Event, []),
    #{
        id => short_bin(maps:get(<<"id">>, Event, undefined)),
        kind => maps:get(<<"kind">>, Event, undefined),
        pubkey => short_bin(maps:get(<<"pubkey">>, Event, undefined)),
        p_tags => [short_bin(V) || V <- tag_values(<<"p">>, Tags)],
        tag_names => tag_names(Tags),
        encryption => encryption_tag(Tags),
        tags_count => safe_len(Tags),
        content_bytes => bin_len(Content)
    };
event_summary(Other) ->
    term_shape(Other).

tag_values(Name, Tags) when is_list(Tags) ->
    [V || [N, V | _] <- Tags, N =:= Name];
tag_values(_, _) ->
    [].

tag_names(Tags) when is_list(Tags) ->
    [N || [N | _] <- Tags];
tag_names(_) ->
    [].

encryption_tag(Tags) when is_list(Tags) ->
    case [V || [<<"encryption">>, V | _] <- Tags] of
        [V | _] -> V;
        [] -> nip04_implicit
    end;
encryption_tag(_) ->
    nip04_implicit.

short_bin(undefined) ->
    undefined;
short_bin(Bin) when is_binary(Bin), byte_size(Bin) > 8 ->
    <<Prefix:8/binary, _/binary>> = Bin,
    <<Prefix/binary, "...">>;
short_bin(Bin) when is_binary(Bin) ->
    Bin;
short_bin(Other) ->
    Other.

bin_len(Bin) when is_binary(Bin) -> byte_size(Bin);
bin_len(_) -> 0.

safe_len(L) when is_list(L) -> length(L);
safe_len(_) -> 0.

term_shape(null) ->
    null;
term_shape(Term) when is_map(Term) ->
    #{type => map, size => map_size(Term), keys => maps:keys(Term)};
term_shape(Term) when is_list(Term) ->
    #{type => list, length => length(Term)};
term_shape(Term) when is_tuple(Term), tuple_size(Term) > 0 ->
    #{type => tuple, size => tuple_size(Term), tag => element(1, Term)};
term_shape(Term) when is_tuple(Term) ->
    #{type => tuple, size => 0};
term_shape(Term) when is_binary(Term), byte_size(Term) > 96 ->
    #{type => binary, bytes => byte_size(Term)};
term_shape(Term) when is_binary(Term) ->
    Term;
term_shape(Term) ->
    Term.

compact_term(Term) when is_map(Term), map_size(Term) =< 8 ->
    maps:map(fun(_K, V) -> compact_term(V) end, Term);
compact_term(Term) when is_map(Term) ->
    term_shape(Term);
compact_term(Term) when is_list(Term), length(Term) =< 8 ->
    [compact_term(V) || V <- Term];
compact_term(Term) when is_list(Term) ->
    term_shape(Term);
compact_term(Term) when is_tuple(Term), tuple_size(Term) =< 8 ->
    list_to_tuple([compact_term(V) || V <- tuple_to_list(Term)]);
compact_term(Term) when is_tuple(Term) ->
    term_shape(Term);
compact_term(Term) when is_binary(Term), byte_size(Term) > 96 ->
    term_shape(Term);
compact_term(Term) ->
    Term.

relay_summary(#{url := Url} = Relay) ->
    #{
        url => Url,
        profile => maps:get(profile, Relay, undefined),
        proxy => maps:get(proxy, Relay, undefined)
    };
relay_summary(Other) ->
    Other.
