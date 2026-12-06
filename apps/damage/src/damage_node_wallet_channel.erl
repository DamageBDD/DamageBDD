%% Pure boundary adapters and conservative channel-funding estimates.
%% Never change cln's tuple-based ranking API; JSON conversion belongs here.
-module(damage_node_wallet_channel).
-export([query_amount/1, peer_response/2, input/1, plan/2, peer_id/1]).

-define(MAX_CHANNEL_SATS, 16777215).

query_amount(Qs) ->
    Sats = [V || {<<"amount_sats">>, V} <- Qs],
    Msat = [V || {<<"amount_msat">>, V} <- Qs],
    case {Sats, Msat} of
        {[], []} -> {ok, 200000};
        {[V], []} -> bounded(V, 1, ?MAX_CHANNEL_SATS);
        {[], [V]} ->
            case bounded(V, 1000, ?MAX_CHANNEL_SATS * 1000) of
                {ok, N} when N rem 1000 =:= 0 -> {ok, N div 1000};
                _ -> {error, invalid_amount}
            end;
        _ -> {error, ambiguous_amount}
    end.

peer_response(Sats, {ok, Value}) -> peer_response(Sats, Value);
peer_response(Sats, Rows) when is_list(Rows) ->
    try [peer(Row) || Row <- Rows] of
        Peers -> {200, #{ok => true, amount_sats => Sats, amount_msat => Sats * 1000,
            best_peers => Peers, capacity_kind => <<"advertised_network_capacity_not_liquidity">>}}
    catch
        _:_ -> {502, #{ok => false, error => <<"invalid_peer_response">>,
            message => <<"Peer discovery returned an unsupported record. No funding was attempted.">>}}
    end;
peer_response(_Sats, _Error) ->
    {503, #{ok => false, error => <<"peer_discovery_unavailable">>,
        message => <<"Peer discovery is unavailable. Check the CLN service and read permissions; no funding was attempted.">>}}.

peer({NodeId, Alias, Score, Capacity}) when
    is_number(Score), is_integer(Capacity), Capacity >= 0 ->
    {ok, Id} = peer_id(text(NodeId)),
    #{node_id => Id, alias => text(Alias), score => Score,
        network_capacity_msat => integer_to_binary(Capacity)};
peer(#{node_id := Id, alias := Alias, score := Score, network_capacity_msat := Capacity}) ->
    {ok, N} = bounded(Capacity, 0, 2100000000000000000),
    peer({Id, Alias, Score, N});
peer(#{<<"node_id">> := Id, <<"alias">> := Alias, <<"score">> := Score,
        <<"network_capacity_msat">> := Capacity}) ->
    peer(#{node_id => Id, alias => Alias, score => Score, network_capacity_msat => Capacity});
peer(_) -> error(invalid_peer_record).

text(B) when is_binary(B) ->
    case unicode:characters_to_binary(B, utf8, utf8) of
        Valid when is_binary(Valid) -> Valid;
        _ -> error(invalid_text)
    end;
text(L) when is_list(L) ->
    case unicode:characters_to_binary(L) of
        Valid when is_binary(Valid) -> Valid;
        _ -> error(invalid_text)
    end;
text(_) -> error(invalid_text).

peer_id(Peer) when is_binary(Peer), byte_size(Peer) =< 330 ->
    case re:run(Peer, <<"^(0[23][0-9a-fA-F]{64})(?:@[^\\s]{1,255})?$">>,
            [{capture, [1], binary}]) of
        {match, [Id]} -> {ok, string:lowercase(Id)};
        _ -> {error, invalid_peer}
    end;
peer_id(_) -> {error, invalid_peer}.

%% Integers only: no float truncation, signs, exponent notation, or silent defaults.
bounded(N, Min, Max) when is_integer(N), N >= Min, N =< Max -> {ok, N};
bounded(B, Min, Max) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 22 ->
    case re:run(B, <<"^[0-9]+$">>, [{capture, none}]) of
        match -> bounded(binary_to_integer(B), Min, Max);
        _ -> {error, invalid_amount}
    end;
bounded(_, _, _) -> {error, invalid_amount}.

input(Data) when is_map(Data) ->
    Peer = maps:get(<<"peer">>, Data, <<>>),
    FeeRate = maps:get(<<"feerate">>, Data, <<"normal">>),
    Announce = maps:get(<<"announce">>, Data, false),
    case {peer_id(Peer),
        bounded(maps:get(<<"amount_sats">>, Data, undefined), 546, ?MAX_CHANNEL_SATS),
        bounded(maps:get(<<"holdback_sats">>, Data, undefined), 0, 2100000000000000),
        bounded(maps:get(<<"fee_allowance_sats">>, Data, undefined), 1, 10000000),
        lists:member(FeeRate, [<<"normal">>, <<"slow">>, <<"urgent">>]), is_boolean(Announce)} of
        {{ok, Id}, {ok, Amount}, {ok, Holdback}, {ok, Fee}, true, true} ->
            {ok, #{peer => Peer, node_id => Id, amount_sats => Amount,
                holdback_sats => Holdback, fee_allowance_sats => Fee,
                feerate => FeeRate, announce => Announce, minconf => 1}};
        _ -> {error, invalid_channel_request}
    end;
input(_) -> {error, invalid_channel_request}.

plan(Params, Summary) ->
    Sources = maps:get(sources, Summary, #{}),
    Funds = maps:get(listfunds, Sources, #{}),
    Peers = maps:get(listpeerchannels, Sources, #{}),
    Bal = maps:get(onchain, maps:get(balances, Summary, #{}), #{}),
    Available = maps:get(confirmed_spendable_sats, Bal, null),
    Rows = value(channels, maps:get(data, Peers, #{}), invalid),
    SourcesOk = maps:get(ok, Funds, false) =:= true andalso
        maps:get(ok, Peers, false) =:= true andalso is_list(Rows) andalso
        is_integer(Available) andalso Available >= 0,
    Safe = maps:get(send_onchain, maps:get(capabilities, Summary, #{}), false) =:= true,
    Existing = is_list(Rows) andalso lists:any(fun(C) ->
        value(peer_id, C, undefined) =:= maps:get(node_id, Params)
    end, case is_list(Rows) of true -> Rows; false -> [] end),
    Hold = maps:get(holdback_sats, Params),
    Fee = maps:get(fee_allowance_sats, Params),
    Amount = maps:get(amount_sats, Params),
    Max = case SourcesOk of true -> max(0, Available - Hold - Fee); false -> null end,
    Reason = if
        not SourcesOk -> <<"Required wallet/channel observations are unavailable.">>;
        not Safe -> <<"Funding is disabled while the node is unavailable, syncing, or has no confirmed funds.">>;
        Existing -> <<"A channel or opening already exists with this peer. Inspect it before funding again.">>;
        Amount > Max -> <<"Amount exceeds confirmed funds after the selected holdback and fee allowance.">>;
        true -> null
    end,
    Params#{ok => true, affordable_estimate => Reason =:= null, blocking_reason => Reason,
        confirmed_available_sats => case SourcesOk of true -> Available; false -> null end,
        max_channel_sats_estimate => Max, estimated_remaining_sats =>
            case SourcesOk of true -> Available - Amount - Fee; false -> null end,
        estimate_only => true,
        warning => <<"Fee allowance is an estimate, not a fee cap. CLN enforces its own emergency reserve and peer/channel constraints; acceptance is not guaranteed.">>}.

value(Key, Map, Default) when is_map(Map) ->
    maps:get(Key, Map, maps:get(atom_to_binary(Key, utf8), Map, Default));
value(_, _, Default) -> Default.
