%% Read-only node-admin view of the packaged Bitcoin transport. No privileged
%% execution, Bitcoin RPC access, registration mutation or secret reads from BEAM.
-module(ecai_bitcoin_l2_http).
-export([trails/0, init/2, decode_status/2, authorize/1]).
-define(MAX_STATUS, 65536).
-define(DEFAULT_PATH, "/run/ecai-bitcoin-l2/status.json").

trails() ->
    [trails:trail("/ecai/admin/bitcoin-l2", ?MODULE, #{},
        #{get => #{tags => ["ECAI Bitcoin L2"], produces => ["application/json"]}})].

init(Req, State) ->
    try
        case {cowboy_req:method(Req), cowboy_req:header(<<"sec-fetch-site">>, Req, <<>>)} of
            {<<"GET">>, <<"cross-site">>} -> reply(403, #{error => cross_origin_rejected}, Req, State);
            {<<"GET">>, _} ->
                case authenticate(Req) of
                    {ok, Auth} ->
                        case authorize(Auth) of
                            true -> reply(200, read_status(), Req, State);
                            false -> reply(403, #{error => node_admin_required}, Req, State)
                        end;
                    _ -> reply(401, #{error => authentication_required}, Req, State)
                end;
            _ -> reply(405, #{error => method_not_allowed},
                cowboy_req:set_resp_header(<<"allow">>, <<"GET">>, Req), State)
        end
    catch _:_ -> reply(503, #{error => bitcoin_l2_status_unavailable}, Req, State) end.

authenticate(Req) ->
    case cowboy_req:header(<<"authorization">>, Req, <<>>) of
        <<"Bearer ", Token/binary>> when byte_size(Token) >= 10, byte_size(Token) =< 8192 ->
            damage_auth:resolve_oauth(Token, #{});
        <<>> -> damage_auth:authenticate(Req, #{});
        _ -> {error, invalid_bearer}
    end.

authorize(Auth) -> ecai_node_admin:session_is_node_admin(Auth).

read_status() ->
    Path = application:get_env(ecai, bitcoin_l2_status_path, ?DEFAULT_PATH),
    case file:open(Path, [read, raw, binary]) of
        {ok, Fd} ->
            try
                case file:read(Fd, ?MAX_STATUS + 1) of
                    {ok, Bin} -> decode_status(Bin, erlang:system_time(second));
                    _ -> #{state => status_unavailable, fresh => false}
                end
            after file:close(Fd) end;
        {error, enoent} -> #{state => service_not_reporting, fresh => false};
        _ -> #{state => status_unavailable, fresh => false}
    end.

decode_status(Bin, Now) when is_binary(Bin), byte_size(Bin) =< ?MAX_STATUS, is_integer(Now) ->
    try
        #{<<"schema">> := 1, <<"updated_at">> := Updated, <<"state">> := State,
          <<"registration">> := Registration, <<"link">> := Link, <<"bitcoin">> := Bitcoin,
          <<"peers">> := Peers, <<"metrics">> := Metrics} = jsx:decode(Bin, [return_maps]),
        true = is_integer(Updated) andalso Updated > 0,
        true = is_binary(State) andalso byte_size(State) =< 64,
        true = is_list(Peers) andalso length(Peers) =< 8,
        Fresh = Updated =< Now + 5 andalso Updated >= Now - 15,
        #{schema => 1, state => case Fresh of true -> State; false -> <<"stale_status">> end,
          fresh => Fresh, updated_at => Updated, transport => <<"ecai-btc-ethernet-v1">>,
          ethertype => <<"0x88B6">>,
          registration => project(Registration, [<<"schema">>, <<"protocol">>, <<"node_id">>, <<"public_key">>, <<"realm">>, <<"network">>, <<"mac">>]),
          link => project(Link, [<<"interface">>, <<"mac">>, <<"mtu">>, <<"admin_up">>, <<"carrier">>]),
          bitcoin => project(Bitcoin, [<<"state">>, <<"network">>, <<"height">>, <<"headers">>, <<"tip">>, <<"ibd">>, <<"pruned">>, <<"checked_at">>]),
          peers => [project(P, [<<"node_id">>, <<"public_key">>, <<"mac">>, <<"state">>, <<"last_seen">>, <<"last_inbound">>, <<"last_round">>, <<"remote_height">>, <<"remote_tip">>, <<"remote_chainwork">>, <<"submitted">>, <<"last_submitted_height">>, <<"error">>]) || P <- Peers],
          metrics => project(Metrics, [<<"submitted_blocks">>, <<"received_block_bytes">>, <<"served_replies">>])}
    catch _:_ -> #{state => invalid_status, fresh => false} end;
decode_status(_, _) -> #{state => invalid_status, fresh => false}.

%% Nested objects and unknown keys never leave the status boundary.
project(Map, Keys) when is_map(Map) ->
    maps:filter(fun(K,V) -> lists:member(K,Keys) andalso scalar(V) end, Map).
scalar(V) when is_binary(V) -> byte_size(V) =< 256;
scalar(V) when is_integer(V) -> V >= 0 andalso V =< 9007199254740991;
scalar(true) -> true;
scalar(false) -> true;
scalar(_) -> false.

reply(Code, Body, Req, State) ->
    Headers = #{<<"content-type">> => <<"application/json; charset=utf-8">>,
                <<"cache-control">> => <<"no-store">>, <<"pragma">> => <<"no-cache">>,
                <<"x-content-type-options">> => <<"nosniff">>, <<"vary">> => <<"Authorization, Cookie">>},
    {ok, cowboy_req:reply(Code, Headers, jsx:encode(Body), Req), State}.
