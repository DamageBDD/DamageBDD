%% Native Cowboy handler mounted on the existing Damage listener, not a proxy.
-module(damage_ntfy_http).
-license("Apache-2.0").
-export([trails/0,init/2,info/3,terminate/3,
    websocket_init/1,websocket_handle/2,websocket_info/2]).

%% Some Cowlib/Gun decoders reject the registered 1012/1013 close codes.
%% Use interoperable codes: 1001 (going away), 1011 (cannot serve subscription).
-define(WS_GOING_AWAY,1001).
-define(WS_UNAVAILABLE,1011).

trails() ->
    [trails:trail(Path,?MODULE,#{route => Route},#{}) || {Path,Route} <- [
        {"/ntfy",root},{"/ntfy/",root},{"/ntfy/v1/health",health},
        {"/ntfy/v1/version",version},{"/ntfy/:topics/:mode",stream},
        {"/ntfy/:topics",topic}]].

init(Req,State0) ->
    %% Capture before reading credentials; configuration apply replaces this PID.
    State = State0#{broker_pid => whereis(damage_ntfy)},
    try
        case damage_ntfy_config:enabled() of false -> fail(503,disabled,Req); true -> ok end,
        case damage_ntfy_auth:rate(Req) of
            ok -> ok;
            {error,rate_limited} -> fail(429,rate_limited,Req);
            {error,_} -> fail(503,rate_limiter_unavailable,Req)
        end,
        route(cowboy_req:method(Req),maps:get(route,State),Req,State)
    catch
        throw:{http,Code,Reason,R} -> error_reply(Code,Reason,R,State);
        _:_ -> error_reply(500,internal_error,Req,State)
    end.

route(<<"OPTIONS">>,_,Req,S) ->
    {ok,cowboy_req:reply(204,#{<<"allow">> => <<"GET, POST, PUT, OPTIONS">>},<<>>,Req),S};
route(<<"GET">>,health,Req,S) ->
    case damage_ntfy:status() of
        #{ready := true} -> reply(200,#{healthy => true},Req,S);
        _ -> reply(503,#{healthy => false},Req,S)
    end;
route(<<"GET">>,version,Req,S) ->
    reply(200,#{version => <<"damagebdd-ntfy/1">>},Req,S);
route(<<"GET">>,root,Req,S) ->
    reply(200,#{service => <<"DamageBDD ntfy-compatible API">>,base_path => <<"/ntfy">>,
        subscriptions => [<<"json">>,<<"sse">>,<<"raw">>,<<"ws">>],
        note => <<"Use this server URL in the ntfy Android app; no web UI is hosted here.">>},Req,S);
route(Method,root,Req,S) when Method =:= <<"POST">>; Method =:= <<"PUT">> ->
    P = principal(Req),
    case map_size(query(Req)) of 0 -> ok; _ -> fail(400,unsupported_query,Req) end,
    {Body,Req1} = body(Req),
    Data = try jsx:decode(Body,[return_maps]) catch _:_ -> fail(400,invalid_json,Req1) end,
    case Data of
        #{<<"topic">> := T} when is_binary(T) ->
            require_topic(T,Req1), authorize(P,[T],write,Req1), publish(T,Data,Req1,S);
        _ -> fail(400,topic_required,Req1)
    end;
route(Method,topic,Req,S) when Method =:= <<"POST">>; Method =:= <<"PUT">> ->
    T = cowboy_req:binding(topics,Req), require_topic(T,Req),
    P = principal(Req), authorize(P,[T],write,Req),
    {Body,Req1} = body(Req),
    Data = publish_options(Req1,Body), publish(T,Data,Req1,S);
route(<<"GET">>,stream,Req,S) ->
    Ts = topic_list(Req), P = principal(Req), authorize(P,Ts,read,Req),
    case cowboy_req:binding(mode,Req) of
        <<"auth">> -> reply(200,#{success => true},Req,S);
        Mode ->
            Fmt = format(Mode,Req), Q = query(Req),
            Opts = case damage_ntfy_protocol:options(Q,cowboy_req:header(<<"last-event-id">>,Req),erlang:system_time(second)) of
                {ok,V} -> V; {error,R} -> fail(400,R,Req)
            end,
            C = damage_ntfy_config:get(),
            St = S#{topics => Ts,options => Opts,subject => maps:get(subject,P),format => Fmt,
                auth_req => Req,keepalive_ms => maps:get(keepalive_ms,C)},
            case Fmt of
                ws ->
                    case {cowboy_req:header(<<"upgrade">>,Req),maps:get(poll,Opts)} of
                        {<<"websocket">>,false} ->
                            {cowboy_websocket,Req,St,#{idle_timeout => maps:get(keepalive_ms,C)*3,
                                max_frame_size => 1024}};
                        _ -> fail(400,websocket_upgrade_required_and_poll_not_supported,Req)
                    end;
                _ -> http_subscribe(Req,St)
            end
    end;
route(<<"GET">>,topic,Req,S) ->
    Ts = topic_list(Req), P = principal(Req), authorize(P,Ts,read,Req),
    reply(200,#{topics => Ts,subscribe => <<"Append /json, /sse, /raw or /ws">>},Req,S);
route(_,_,Req,S) ->
    R = cowboy_req:set_resp_header(<<"allow">>,<<"GET, POST, PUT, OPTIONS">>,Req),
    error_reply(405,method_not_allowed,R,S).

principal(Req) ->
    case damage_ntfy_auth:authenticate(Req) of {ok,P} -> P; _ -> fail(401,unauthorized,Req) end.
authorize(P,Ts,Op,Req) ->
    case damage_ntfy_auth:authorize(P,Ts,Op) of true -> ok; false -> fail(403,forbidden,Req) end.
require_topic(T,Req) ->
    case damage_ntfy_protocol:valid_topic(T) of true -> ok; false -> fail(400,invalid_topic,Req) end.
topic_list(Req) ->
    C = damage_ntfy_config:get(),
    case damage_ntfy_protocol:topics(cowboy_req:binding(topics,Req),maps:get(max_topics_per_subscription,C)) of
        {ok,Ts} -> Ts; {error,R} -> fail(400,R,Req)
    end.
format(<<"json">>,_) -> json;
format(<<"sse">>,_) -> sse;
format(<<"raw">>,_) -> raw;
format(<<"ws">>,_) -> ws;
format(_,Req) -> fail(404,not_found,Req).

publish(T,Data,Req,S) ->
    case damage_ntfy:publish(T,Data,maps:get(broker_pid,S,undefined)) of
        {ok,E} -> reply(200,E,Req,S);
        {error,overloaded} -> error_reply(429,overloaded,Req,S);
        {error,R} when R =:= unavailable; R =:= disabled; R =:= storage_unavailable ->
            error_reply(503,R,Req,S);
        {error,R} -> error_reply(400,R,Req,S)
    end.

query(Req) ->
    case byte_size(cowboy_req:qs(Req)) =< 8192 of false -> fail(414,query_too_large,Req); true -> ok end,
    try lists:foldl(fun({K,V},Acc) ->
        case maps:is_key(K,Acc) of true -> fail(400,duplicate_query_parameter,Req); false -> Acc#{K => V} end
    end,#{},cowboy_req:parse_qs(Req))
    catch throw:E -> throw(E); _:_ -> fail(400,invalid_query,Req) end.

publish_options(Req,Body) ->
    Q = query(Req),
    Fields = [<<"message">>,<<"title">>,<<"priority">>,<<"tags">>,<<"click">>,<<"icon">>,
        <<"attach">>,<<"cache">>,<<"markdown">>],
    case lists:all(fun(K) -> lists:member(K,Fields) end,maps:keys(Q)) of
        false -> fail(400,unsupported_publish_option,Req); true -> ok
    end,
    Unsupported = [<<"delay">>,<<"at">>,<<"in">>,<<"email">>,<<"call">>,<<"filename">>,
        <<"actions">>,<<"unifiedpush">>,<<"encoding">>,<<"sequence-id">>,<<"sequence_id">>,
        <<"sid">>,<<"template">>,<<"tpl">>,<<"poll-id">>],
    lists:foreach(fun(K) ->
        case header(K,Req) of undefined -> ok; _ -> fail(400,unsupported_publish_header,Req) end
    end,Unsupported),
    %% Canonical headers override canonical query parameters. Android uses query parameters.
    lists:foldl(fun(K,Acc) ->
        case header(K,Req) of undefined -> Acc; V -> Acc#{K => V} end
    end,maps:merge(#{<<"message">> => Body},Q),Fields).
header(K,Req) ->
    case cowboy_req:header(K,Req) of
        undefined -> cowboy_req:header(<<"x-",K/binary>>,Req);
        V -> V
    end.

body(Req) ->
    Max = maps:get(max_body_bytes,damage_ntfy_config:get()),
    case cowboy_req:body_length(Req) of
        N when is_integer(N),N > Max -> fail(413,body_too_large,Req);
        _ -> ok
    end,
    read_body(Req,Max,0,[],erlang:monotonic_time(millisecond)+10000).
read_body(Req,Max,N,Acc,Deadline) ->
    Left = Deadline-erlang:monotonic_time(millisecond),
    case Left > 0 of false -> fail(408,body_timeout,Req); true -> ok end,
    {Tag,Chunk,R} = try cowboy_req:read_body(Req,#{length => min(8192,Max-N+1),
        period => min(3000,Left),timeout => Left})
    catch exit:timeout -> fail(408,body_timeout,Req) end,
    Size = N+byte_size(Chunk),
    case Size =< Max of false -> fail(413,body_too_large,R); true -> ok end,
    case Tag of
        ok -> {iolist_to_binary(lists:reverse([Chunk|Acc])),R};
        more -> read_body(R,Max,Size,[Chunk|Acc],Deadline)
    end.

http_subscribe(Req,S) ->
    case subscribe(S) of
        {ok,Ref,Replay,Broker} ->
            Fmt = maps:get(format,S),
            Headers = #{<<"content-type">> => damage_ntfy_protocol:content_type(Fmt),
                <<"cache-control">> => <<"no-store">>,<<"x-accel-buffering">> => <<"no">>},
            case maps:get(poll,maps:get(options,S)) of
                true ->
                    Data = [damage_ntfy_protocol:frame(Fmt,E) || E <- Replay],
                    {ok,cowboy_req:reply(200,Headers,Data,Req),S};
                false ->
                    Mon = erlang:monitor(process,Broker),
                    cowboy_req:cast({set_options,#{idle_timeout => infinity}},Req),
                    R = cowboy_req:stream_reply(200,Headers,Req),
                    Open = damage_ntfy_protocol:control(<<"open">>,maps:get(topics,S)),
                    ok = cowboy_req:stream_body([damage_ntfy_protocol:frame(Fmt,E) || E <- [Open|Replay]],nofin,R),
                    {cowboy_loop,R,arm(S#{ref => Ref,broker_monitor => Mon}),hibernate}
            end;
        {error,R} -> error_reply(subscription_code(R),R,Req,S)
    end.
subscribe(S) -> damage_ntfy:subscribe(maps:get(topics,S),maps:get(options,S),
    maps:get(subject,S),maps:get(broker_pid,S,undefined)).
subscription_code(too_many_subscribers) -> 429;
subscription_code(overloaded) -> 429;
subscription_code(_) -> 503.
arm(S) -> S#{timer => erlang:send_after(maps:get(keepalive_ms,S),self(),ntfy_tick)}.
alive(S) ->
    Req = maps:get(auth_req,S),
    damage_ntfy_config:enabled() andalso
    case damage_ntfy_auth:authenticate(Req) of
        {ok,P} -> maps:get(subject,P) =:= maps:get(subject,S) andalso
            damage_ntfy_auth:authorize(P,maps:get(topics,S),read);
        _ -> false
    end.

info({ntfy_message,Ref,E},Req,#{ref := Ref}=S) ->
    ok = cowboy_req:stream_body(damage_ntfy_protocol:frame(maps:get(format,S),E),nofin,Req),
    damage_ntfy:ack(Ref), {ok,Req,S,hibernate};
info(ntfy_tick,Req,S) ->
    case alive(S) of
        true ->
            E = damage_ntfy_protocol:control(<<"keepalive">>,maps:get(topics,S)),
            ok = cowboy_req:stream_body(damage_ntfy_protocol:frame(maps:get(format,S),E),nofin,Req),
            {ok,Req,arm(S),hibernate};
        false -> finish(Req,S)
    end;
info({ntfy_close,Ref,_},Req,#{ref := Ref}=S) -> finish(Req,S);
info({'DOWN',Mon,process,_,_},Req,#{broker_monitor := Mon}=S) -> finish(Req,S);
info(_,Req,S) -> {ok,Req,S,hibernate}.
finish(Req,S) ->
    try cowboy_req:stream_body(<<>>,fin,Req) catch _:_ -> ok end,
    {stop,Req,S}.

%% Cowboy changes process for WebSockets. Register here, never in init/2.
websocket_init(S) ->
    case subscribe(S) of
        {ok,Ref,Replay,Broker} ->
            Mon = erlang:monitor(process,Broker),
            Open = damage_ntfy_protocol:control(<<"open">>,maps:get(topics,S)),
            {reply,[damage_ntfy_protocol:frame(ws,E) || E <- [Open|Replay]],
                arm(S#{ref => Ref,broker_monitor => Mon})};
        _ -> {reply,{close,?WS_UNAVAILABLE,<<"Subscription unavailable">>},S}
    end.
websocket_handle({text,_},S) -> {reply,{close,1008,<<"Publish over HTTP">>},S};
websocket_handle({binary,_},S) -> {reply,{close,1008,<<"Publish over HTTP">>},S};
websocket_handle(_,S) -> {ok,S}.
websocket_info({ntfy_message,Ref,E},#{ref := Ref}=S) ->
    damage_ntfy:ack(Ref), {reply,damage_ntfy_protocol:frame(ws,E),S};
websocket_info(ntfy_tick,S) ->
    case alive(S) of
        true ->
            E = damage_ntfy_protocol:control(<<"keepalive">>,maps:get(topics,S)),
            {reply,[ping,damage_ntfy_protocol:frame(ws,E)],arm(S)};
        false -> {reply,{close,1008,<<"Authorization expired or revoked">>},S}
    end;
websocket_info({ntfy_close,Ref,_},#{ref := Ref}=S) ->
    {reply,{close,?WS_UNAVAILABLE,<<"Reconnect to replay retained messages">>},S};
websocket_info({'DOWN',Mon,process,_,_},#{broker_monitor := Mon}=S) ->
    {reply,{close,?WS_GOING_AWAY,<<"Notification service restarting">>},S};
websocket_info(_,S) -> {ok,S}.

terminate(_,_,S) ->
    case maps:get(timer,S,undefined) of undefined -> ok; T -> erlang:cancel_timer(T) end,
    case maps:get(broker_monitor,S,undefined) of undefined -> ok; M -> erlang:demonitor(M,[flush]) end,
    damage_ntfy:unsubscribe(maps:get(ref,S,undefined)), ok.
fail(Code,Reason,Req) -> throw({http,Code,Reason,Req}).
reply(Code,Data,Req,S) ->
    {ok,cowboy_req:reply(Code,#{<<"content-type">> => <<"application/json">>,
        <<"cache-control">> => <<"no-store">>},jsx:encode(Data),Req),S}.
error_reply(Code,Reason,Req,S) ->
    R = case Code of
        401 -> cowboy_req:set_resp_header(<<"www-authenticate">>,<<"Basic realm=\"DamageBDD ntfy\"">>,Req);
        429 -> cowboy_req:set_resp_header(<<"retry-after">>,<<"30">>,Req);
        _ -> Req
    end,
    reply(Code,#{code => Code*100+1,http => Code,error => atom_to_binary(Reason,utf8)},R,S).
