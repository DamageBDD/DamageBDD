%% Read-only discovery for the wallet UI. Does not connect, reserve or fund.
%% One getinfo, one listchannels and at most one listnodes call per request.
%% Legacy tuple-based automation/ranking APIs are deliberately unchanged.
-module(damage_cln_peer_discovery).
-export([run/2, response/1, query_amount/1]).

query_amount(Qs) ->
    case [K || {K, _} <- Qs, K =:= <<"amount_sats">> orelse K =:= <<"amount_msat">>] of
        [] -> {ok, undefined};
        _ -> damage_node_wallet_channel:query_amount(Qs)
    end.

run(Amount, Rpc) when is_function(Rpc, 2) ->
    Info = observe(getinfo, Rpc),
    Graph = observe(listchannels, Rpc),
    Sources0 = #{getinfo => Info, listchannels => Graph},
    case good(Info) andalso good(Graph) of
        false -> failed(Sources0);
        true ->
            Nodes = observe(listnodes, Rpc),
            Sources = Sources0#{listnodes => Nodes},
            Data = maps:get(data, Info),
            Rows = value(channels, maps:get(data, Graph), []),
            {Peers0, Ignored, Active} = rank(Rows, value(id, Data, <<>>)),
            Aliases = aliases(Nodes),
            Peers = [P#{alias => maps:get(maps:get(node_id, P), Aliases, <<>>)} || P <- lists:sublist(Peers0, 5)],
            State = case {Rows, Peers, Ignored, good(Nodes)} of
                {[], _, _, _} -> gossip_empty;
                {_, [], N, _} when N =:= length(Rows) -> invalid_graph;
                {_, [], _, _} -> no_candidates;
                {_, _, 0, true} -> ready;
                _ -> partial
            end,
            Issues = damage_cln_read_health:issues(Sources),
            #{ok => State =/= invalid_graph, discovery_state => State,
                amount_sats => nullable(Amount),
                amount_msat => case Amount of undefined -> null; _ -> Amount * 1000 end,
                best_peers => Peers, message => message(State), issues => Issues,
                sources => maps:map(fun(_, P) -> public(P) end, Sources),
                diagnostics => #{connected_peers => value(num_peers, Data, null),
                    gossip_channel_directions => length(Rows), active_channel_directions => Active,
                    ignored_channel_rows => Ignored, candidate_count => length(Peers0),
                    returned_candidates => length(Peers), known_nodes => node_count(Nodes)},
                observed_at_unix => erlang:system_time(second),
                capacity_kind => <<"advertised_network_capacity_not_liquidity">>,
                ranking => <<"active advertised capacity, then public channel count; acceptance of the proposed amount is not verified">>}
    end.

response(#{ok := true} = Report) -> {200, Report};
response(#{ok := false} = Report) -> {503, Report};
response(_) -> {503, #{ok => false, discovery_state => unavailable, best_peers => [],
    message => <<"Peer discovery could not start. Check CLN configuration and cln_readonly_rune. No connection or funding was attempted.">>,
    issues => [], sources => #{}}}.

failed(Sources) ->
    Issues = damage_cln_read_health:issues(Sources),
    #{ok => false, discovery_state => unavailable, best_peers => [],
        message => damage_cln_read_health:reason(Issues), issues => Issues,
        sources => maps:map(fun(_, P) -> public(P) end, Sources)}.

observe(Name, Rpc) ->
    try normalized(Rpc(Name, #{})) of
        {ok, Data} ->
            case valid(Name, Data) of
                true -> #{ok => true, data => Data};
                false -> #{ok => false, kind => invalid_response}
            end;
        {error, Kind, Error} -> #{ok => false, kind => Kind, error => Error}
    catch
        _:_ -> #{ok => false, kind => transport}
    end.

normalized({ok, V}) -> normalized(V);
normalized({error, _}) -> {error, transport, #{}};
normalized(M) when is_map(M) ->
    case {value(code, M, undefined), value(message, M, undefined)} of
        {Code, _} when is_integer(Code) -> {error, rpc, #{code => Code}};
        _ -> case value(error, M, undefined) of
            Error when is_map(Error) -> normalized(Error);
            undefined -> {ok, M};
            _ -> {error, rpc, #{}}
        end
    end;
normalized(_) -> {error, invalid_response, #{}}.

valid(getinfo, M) -> valid_id(value(id, M, undefined));
valid(listchannels, M) -> is_list(value(channels, M, invalid));
valid(listnodes, M) -> is_list(value(nodes, M, invalid)).
good(#{ok := true}) -> true;
good(_) -> false.
public(P) -> maps:with([ok, kind, error], P).
nullable(undefined) -> null;
nullable(N) -> N.
node_count(#{ok := true, data := M}) -> length(value(nodes, M, []));
node_count(_) -> null.

%% Count each advertised channel once per endpoint, not once per direction.
%% Capacity is a topology heuristic, NEVER a peer's opening minimum or liquidity.
rank(Rows, Self0) ->
    Self = string:lowercase(Self0),
    {Edges, Ignored, Active} = lists:foldl(fun row/2, {#{}, 0, 0}, Rows),
    Totals = maps:fold(fun({Node, _Scid}, Capacity, Acc) ->
        case Node =:= Self of
            true -> Acc;
            false ->
                {Old, Count} = maps:get(Node, Acc, {0, 0}),
                Acc#{Node => {Old + Capacity, Count + 1}}
        end
    end, #{}, Edges),
    Sorted = lists:sort(fun({A, {CA, NA}}, {B, {CB, NB}}) ->
        {CA, NA} > {CB, NB} orelse ({CA, NA} =:= {CB, NB} andalso A < B)
    end, maps:to_list(Totals)),
    Peers = [#{node_id => Id, score => Count, public_channel_count => Count,
        network_capacity_msat => integer_to_binary(Capacity),
        min_channel_sats => null, acceptance_verified => false} || {Id, {Capacity, Count}} <- Sorted],
    {Peers, Ignored, Active}.

row(M, {Edges, Ignored, Active}) when is_map(M) ->
    Src = value(source, M, undefined), Dst = value(destination, M, undefined),
    Scid = value(short_channel_id, M, undefined),
    Capacity = msat(value(amount_msat, M, undefined)),
    Enabled = value(active, M, undefined),
    case valid_id(Src) andalso valid_id(Dst) andalso Src =/= Dst andalso
        is_binary(Scid) andalso byte_size(Scid) > 0 andalso
        is_integer(Capacity) andalso Capacity > 0 andalso is_boolean(Enabled) of
        false -> {Edges, Ignored + 1, Active};
        true when Enabled =:= false -> {Edges, Ignored, Active};
        true ->
            case value(public, M, true) of
                false -> {Edges, Ignored, Active};
                _ ->
                    New = lists:foldl(fun(Node0, Acc) ->
                        Key = {string:lowercase(Node0), Scid},
                        %% Opposite directions should agree. Retain the lower figure if not.
                        Acc#{Key => min(Capacity, maps:get(Key, Acc, Capacity))}
                    end, Edges, [Src, Dst]),
                    {New, Ignored, Active + 1}
            end
    end;
row(_, {E, I, A}) -> {E, I + 1, A}.

aliases(#{ok := true, data := M}) ->
    lists:foldl(fun(N, Acc) ->
        Id = value(nodeid, N, undefined), Alias = value(alias, N, <<>>),
        case valid_id(Id) andalso valid_text(Alias) of
            true -> Acc#{string:lowercase(Id) => Alias};
            false -> Acc
        end
    end, #{}, value(nodes, M, []));
aliases(_) -> #{}.
valid_text(B) when is_binary(B), byte_size(B) =< 256 ->
    is_binary(unicode:characters_to_binary(B, utf8, utf8));
valid_text(_) -> false.
valid_id(B) when is_binary(B) ->
    re:run(B, <<"^0[23][0-9a-fA-F]{64}$">>, [{capture, none}]) =:= match;
valid_id(_) -> false.
msat(N) when is_integer(N), N >= 0, N =< 2100000000000000000 -> N;
msat(B) when is_binary(B), byte_size(B) =< 26 ->
    case re:run(B, <<"^([0-9]+)(?:msat)?$">>, [{capture, [1], binary}]) of
        {match, [N]} -> msat(binary_to_integer(N));
        _ -> invalid
    end;
msat(_) -> invalid.
value(K, M, Default) when is_map(M) -> maps:get(K, M, maps:get(atom_to_binary(K, utf8), M, Default));
value(_, _, Default) -> Default.

message(ready) -> <<"Discovery complete. Candidates are ranked from local gossip, not verified small-channel offers. Select a peer and connect before reviewing funding.">>;
message(partial) -> <<"Discovery returned candidates with incomplete metadata. Review the diagnostics; peer acceptance of your amount is unknown.">>;
message(gossip_empty) -> <<"CLN returned zero channel announcements in its local gossip graph. Connect to a known peer using its full nodeid@host:port, allow gossip to arrive, then retry discovery. Connecting alone does not fund a channel.">>;
message(no_candidates) -> <<"The local gossip graph contains no eligible active peer candidates. Check peer connectivity and gossip; no funding was attempted.">>;
message(invalid_graph) -> <<"CLN returned channel records, but none had the fields required for ranking. Check the API response/version; this is not an empty gossip graph.">>.
