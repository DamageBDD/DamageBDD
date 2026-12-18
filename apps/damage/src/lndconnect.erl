-module(lndconnect).

-behaviour(gen_server).

%% API Functions

-export(
    [
        start_link/0,
        init/1,
        handle_call/3,
        handle_cast/2,
        handle_info/2,
        terminate/2,
        code_change/3
    ]
).
-export([getinfo/0]).
-export([subscribe_invoice/2]).

-ifdef(TEST).
-export([handle_event/1]).
-endif.

-include_lib("kernel/include/logger.hrl").
-include_lib("damage.hrl").

-record(state, {
    conn_pid = undefined,
    streamref = undefined,
    lnd_host = undefined,
    lnd_port = undefined,
    lnd_wspath = undefined,
    lnd_certfile = undefined,
    lnd_keyfile = undefined,
    macaroon = undefined,
    heartbeat_timer = undefined
}).

%% API Functions

start_link() -> gen_server:start_link(?MODULE, [], []).

init([]) ->
    ?LOG_INFO("lndconnect started"),
    {ok, Host} = application:get_env(damage, lnd_host),
    {ok, Port} = application:get_env(damage, lnd_port),
    {ok, Path} = application:get_env(damage, lnd_wspath),
    {ok, CertFile} = application:get_env(damage, lnd_certfile),
    {ok, KeyFile} = application:get_env(damage, lnd_keyfile),
    case secrets:retrieve_decrypt(lnd_macaroon) of
        {ok, Macaroon} ->
            State =
                #state{
                    lnd_host = Host,
                    lnd_port = Port,
                    lnd_wspath = Path,
                    lnd_certfile = CertFile,
                    lnd_keyfile = KeyFile,
                    macaroon = Macaroon
                },
            ?LOG_DEBUG("State ~p ", [State]),
            % https://github.com/lightningnetwork/lnd/blob/master/docs/rest/websockets.md
            ProtocolString = <<"Grpc-Metadata-Macaroon+", Macaroon/binary>>,

            {ok, ConnPid} = damage_gun:open(Host, Port),
            gproc:reg_other({n, l, {?MODULE, lnd}}, self()),
            StreamRef =
                gun:ws_upgrade(
                    ConnPid,
                    Path,
                    [
                        {<<"Grpc-Metadata-Macaroon">>, Macaroon},
                        {<<"sec-websocket-protocol">>, ProtocolString}
                    ]
                ),
            %gun:ws_send(ConnPid, StreamRef, {text, "{}"}),
            ?LOG_DEBUG("lnd websocket upgrade successfull ~p", [ConnPid]),
            HeartbeatTimer = erlang:send_after(10000, self(), heartbeat),
            {
                ok,
                #state{
                    conn_pid = ConnPid,
                    streamref = StreamRef,
                    heartbeat_timer = HeartbeatTimer
                }
            };
        _ ->
            ?LOG_WARNING("!!!! LNDconnect Integration disabled, set `lnd_macaroon` secret."),
            #state{}
    end.

handle_call(
    {subscribe_invoice, AddIndex, SettleIndex},
    _From,
    #state{conn_pid = ConnPid, streamref = StreamRef} = State
) ->
    ok =
        gun:ws_send(
            ConnPid,
            StreamRef,
            {text, jsx:encode(#{add_index => AddIndex, settle_index => SettleIndex})}
        ),
    {reply, ok, State};
handle_call(
    getinfo,
    _From,
    #state{conn_pid = ConnPid, streamref = StreamRef} = State
) ->
    ok = gun:ws_send(ConnPid, StreamRef, {text, "{}"}),
    {reply, ok, State};
handle_call(Request, From, State) ->
    ?LOG_ERROR(
        "got unknown on gun websocket Call ~p, From ~p, State ~p",
        [Request, From, State]
    ),
    {reply, err, State}.

handle_cast(Msg, State) ->
    ?LOG_DEBUG("got unknown on gun websocket cast ~p,  State ~p", [Msg, State]),
    {noreply, State}.

handle_info({gun_upgrade, ConnPid, StreamRef, [<<"websocket">>], _}, State) when
    StreamRef == State#state.streamref
->
    ?LOG_DEBUG("upgraded ~p ", [StreamRef]),
    {noreply, State#state{conn_pid = ConnPid}};
handle_info(
    {gun_response, ConnPid, _, _, Status, Headers},
    State = #state{conn_pid = ConnPid}
) ->
    ?LOG_DEBUG(
        "got message on gun websocket ConnPid ~p, \nStatus ~p Headers ~p",
        [ConnPid, Status, Headers]
    ),
    {noreply, State};
handle_info({gun_error, ConnPid, StreamRef, Reason}, State) ->
    ?LOG_ERROR(
        "got error on gun websocket ConnPid ~p, StreamRef ~p, \nReason ~p",
        [ConnPid, StreamRef, Reason]
    ),
    {noreply, State};
handle_info(heartbeat, State) ->
    %% Send a ping message to check the connection
    ok = gun:ws_send(State#state.conn_pid, State#state.streamref, {ping, <<>>}),
    %% Reset the heartbeat timer
    HeartbeatTimer = erlang:send_after(10000, self(), heartbeat),
    {noreply, State#state{heartbeat_timer = HeartbeatTimer}};
handle_info({gun_down, ConnPid, _Reason}, State) when
    ConnPid =:= State#state.conn_pid
->
    io:format("Connection closed~n"),
    erlang:cancel_timer(State#state.heartbeat_timer),
    {stop, normal, State};
handle_info({gun_ws, _, _, {text, Message0}}, State) ->
    Message = jsx:decode(Message0, [return_maps, {labels, atom}]),
    ok = handle_event(Message),
    {noreply, State};
handle_info(Info, State) ->
    ?LOG_DEBUG("got unknown on gun websocket Info ~p, State ~p", [Info, State]),
    {noreply, State}.

handle_event(#{result := #{state := <<"SETTLED">>} = Invoice}) ->
    Paid = maps:get(amt_paid_sat, Invoice, undefined),
    Memo = maps:get(memo, Invoice, undefined),
    case damage_invoicing:with_credit_units(Paid, fun(Units) -> credit_paid(Memo, Units) end) of
        {ok, AeAccount} -> notify_sale(AeAccount);
        {error, Reason} ->
            ?LOG_ERROR("Settled LND invoice needs credit review settle_index=~p reason=~p",
                [maps:get(settle_index, Invoice, undefined), Reason])
    end,
    ok;
handle_event(_) ->
    ok.

credit_paid(Memo, Units) when is_binary(Memo) ->
    try
        case string:split(Memo, " ", trailing) of
            [_, <<"ak_", _/binary>> = AeAccount] ->
                case damage_ae:transfer_damage_tokens(AeAccount, Units) of
                    #{"return_type" := "ok"} -> {ok, AeAccount};
                    _ -> {error, transfer_unconfirmed}
                end;
            _ -> {error, invalid_memo}
        end
    catch
        _:_ -> {error, credit_unconfirmed}
    end;
credit_paid(_, _) ->
    {error, invalid_memo}.

notify_sale(AeAccount) ->
    case application:get_env(damage, sale_webhook) of
        {ok, SaleWebhook} ->
            try
                damage_webhooks:trigger_webhook(
                    SaleWebhook,
                    #{content => <<"Damage Tokens purchased by ">>, public_key => AeAccount}
                )
            catch
                _:_ -> ?LOG_WARNING("LND credit confirmed but its sale notification failed")
            end;
        undefined -> ok
    end.

terminate(Reason, State) ->
    maybe_close_gun(State#state.conn_pid),
    erlang:cancel_timer(State#state.heartbeat_timer),
    ?LOG_ERROR("Terminating lndconnect ~p", [Reason]),
    ok.
maybe_close_gun(Conn) when is_pid(Conn) ->
    damage_otp_compat:catch_value(fun() -> gun:close(Conn) end),
    ok;
maybe_close_gun(_) ->
    ok.

code_change(_OldVsn, State, _Extra) -> {ok, State}.

getinfo() -> gen_server:call(gproc:lookup_local_name({?MODULE, lnd}), getinfo).

subscribe_invoice(AddIndex, SettleIndex) ->
    gen_server:call(
        gproc:lookup_local_name({?MODULE, lnd}),
        {subscribe_invoice, AddIndex, SettleIndex}
    ).
