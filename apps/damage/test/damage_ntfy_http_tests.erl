-module(damage_ntfy_http_tests).
-include_lib("eunit/include/eunit.hrl").
-export([rate/1]).

rate(_) -> application:get_env(damage,ntfy_test_rate,ok).
with_http(Fun) ->
    {ok,_} = application:ensure_all_started(crypto),
    #{token := Token,sha256 := Hash} = damage_ntfy_auth:new_token(),
    C = #{keepalive_ms => 1000,rate_limiter => {?MODULE,rate,[]},
        tokens => [#{sha256 => Hash,subject => <<"test">>,
            read => [<<"test">>],write => [<<"test">>,<<"damage-system">>]}]},
    damage_ntfy_tests:with_service(C,fun() ->
        {ok,_} = application:ensure_all_started(cowboy),
        {ok,_} = application:ensure_all_started(gun),
        {ok,_} = application:ensure_all_started(inets),
        Dispatch = trails:single_host_compile(damage_ntfy_http:trails()),
        {ok,_} = cowboy:start_clear(damage_ntfy_http_test_listener,
            #{num_acceptors => 1,socket_opts => [{ip,{127,0,0,1}},{port,0}]},
            #{env => #{dispatch => Dispatch}}),
        Port = ranch:get_port(damage_ntfy_http_test_listener),
        try Fun(Port,Token)
        after cowboy:stop_listener(damage_ntfy_http_test_listener),
            application:unset_env(damage,ntfy_test_rate) end
    end).
headers(Token) -> [{"authorization","Bearer "++binary_to_list(Token)}].
request(Port,Method,Path,Headers,Body) ->
    URL = "http://127.0.0.1:"++integer_to_list(Port)++Path,
    Req = case Method of get -> {URL,Headers}; _ -> {URL,Headers,"text/plain",Body} end,
    {ok,{{_,Code,_},_,Data}} = httpc:request(Method,Req,[{timeout,5000}],[{body_format,binary}]),
    {Code,Data}.
get(Port,Path,T) -> request(Port,get,Path,headers(T),<<>>).
put(Port,Path,T,B) -> request(Port,put,Path,headers(T),B).
lines(<<>>) -> [];
lines(B) -> [jsx:decode(L,[return_maps]) || L <- binary:split(B,<<"\n">>,[global]),L =/= <<>>].

http_auth_and_acl_test() -> with_http(fun(P,T) ->
    ?assertMatch({401,_},request(P,get,"/ntfy/test/json?poll=1",[],<<>>)),
    ?assertMatch({401,_},request(P,get,"/ntfy/test/auth",[{"cookie","sessionid=anything"}],<<>>)),
    ?assertMatch({200,_},get(P,"/ntfy/test/auth",T)),
    ?assertMatch({403,_},get(P,"/ntfy/test,private/json?poll=1",T)),
    ?assertMatch({403,_},put(P,"/ntfy/damage-system",T,<<"forged system event">>)),
    Basic = binary_to_list(base64:encode(<<"ntfy:",T/binary>>)),
    ?assertMatch({200,_},request(P,get,"/ntfy/test/auth",[{"authorization","Basic "++Basic}],<<>>))
end).

android_query_publish_and_poll_test() -> with_http(fun(P,T) ->
    {200,B} = put(P,"/ntfy/test?title=Hello&priority=high&tags=warning,robot",T,<<"phone">>),
    E = jsx:decode(B,[return_maps]),
    ?assertEqual(<<"Hello">>,maps:get(<<"title">>,E)),
    ?assertEqual(4,maps:get(<<"priority">>,E)),
    {200,Replay} = get(P,"/ntfy/test/json?poll=1",T),
    ?assertEqual([E],lines(Replay)),
    ID = binary_to_list(maps:get(<<"id">>,E)),
    {200,Empty} = get(P,"/ntfy/test/json?poll=1&since="++ID,T),
    ?assertEqual(<<>>,Empty)
end).

json_publish_test() -> with_http(fun(P,T) ->
    Input = jsx:encode(#{topic => <<"test">>,message => <<"JSON">>,
        actions => [#{action => <<"view">>,label => <<"Status">>,url => <<"https://example.invalid/status">>}]}),
    ?assertMatch({200,_},request(P,post,"/ntfy",headers(T),Input)),
    ?assertMatch({400,_},request(P,post,"/ntfy",headers(T),<<"{broken">>)),
    ?assertMatch({400,_},request(P,post,"/ntfy",headers(T),jsx:encode(#{topic => <<"test">>,id => <<"forged">>})))
end).

bad_requests_test() -> with_http(fun(P,T) ->
    ?assertMatch({400,_},put(P,"/ntfy/test?priority=9",T,<<"bad">>)),
    ?assertMatch({400,_},put(P,"/ntfy/test?delay=1h",T,<<"bad">>)),
    ?assertMatch({400,_},get(P,"/ntfy/test/json?poll=1&poll=0",T)),
    ?assertMatch({400,_},put(P,"/ntfy/test",T,<<255>>)),
    ?assertMatch({413,_},put(P,"/ntfy/test",T,binary:copy(<<"x">>,17000))),
    ?assertMatch({400,_},get(P,"/ntfy/test/json?since=bad!",T))
end).

rate_limit_test() -> with_http(fun(P,T) ->
    application:set_env(damage,ntfy_test_rate,{ok,9,1000}),
    ?assertMatch({200,_},get(P,"/ntfy/test/auth",T)),
    application:set_env(damage,ntfy_test_rate,{limit_exceeded,10,0}),
    ?assertMatch({429,_},get(P,"/ntfy/test/auth",T)),
    application:set_env(damage,ntfy_test_rate,{error,not_started}),
    ?assertMatch({503,_},get(P,"/ntfy/test/auth",T))
end).

websocket_delivery_and_revocation_test() -> with_http(fun(P,T) ->
    {ok,Conn} = gun:open("127.0.0.1",P,#{protocols => [http]}),
    try
        {ok,http} = gun:await_up(Conn),
        Ref = gun:ws_upgrade(Conn,"/ntfy/test/ws?since=none",[{<<"authorization">>,<<"Bearer ",T/binary>>}]),
        receive {gun_upgrade,Conn,Ref,[<<"websocket">>],_} -> ok after 2000 -> error(no_upgrade) end,
        Open = ws_message(Conn,Ref), ?assertEqual(<<"open">>,maps:get(<<"event">>,Open)),
        {200,B} = put(P,"/ntfy/test",T,<<"live">>),
        E = jsx:decode(B,[return_maps]),
        ?assertEqual(E,ws_message(Conn,Ref)),
        C = damage_ntfy_config:get(),application:set_env(damage,ntfy,C#{tokens := []}),
        receive {gun_ws,Conn,Ref,{close,1008,_}} -> ok after 3000 -> error(not_revoked) end
    after gun:close(Conn) end
end).
ws_message(Conn,Ref) ->
    receive
        {gun_ws,Conn,Ref,{text,B}} ->
            E = jsx:decode(B,[return_maps]),
            case maps:get(<<"event">>,E) of <<"keepalive">> -> ws_message(Conn,Ref); _ -> E end;
        {gun_ws,Conn,Ref,{ping,_}} -> ws_message(Conn,Ref)
    after 2000 -> error(no_websocket_message) end.

ndjson_stream_test() -> with_http(fun(P,T) ->
    {ok,Conn} = gun:open("127.0.0.1",P,#{protocols => [http]}),
    try
        {ok,http} = gun:await_up(Conn),
        Ref = gun:get(Conn,"/ntfy/test/json?since=none",[{<<"authorization">>,<<"Bearer ",T/binary>>}]),
        {response,nofin,200,_} = gun:await(Conn,Ref,2000),
        {Open,Rest} = stream_event(Conn,Ref,<<>>),
        ?assertEqual(<<"open">>,maps:get(<<"event">>,Open)),
        {200,B} = put(P,"/ntfy/test",T,<<"streamed">>),
        {E,_} = stream_event(Conn,Ref,Rest),
        ?assertEqual(jsx:decode(B,[return_maps]),E)
    after gun:close(Conn) end
end).

%% A TCP/HTTP data chunk is not necessarily a complete NDJSON record.
stream_event(Conn,Ref,Buffer) ->
    case binary:split(Buffer,<<"\n">>) of
        [Line,Rest] ->
            E = jsx:decode(Line,[return_maps]),
            case maps:get(<<"event">>,E) of
                <<"keepalive">> -> stream_event(Conn,Ref,Rest);
                _ -> {E,Rest}
            end;
        [_] ->
            {data,nofin,More} = gun:await(Conn,Ref,2000),
            stream_event(Conn,Ref,<<Buffer/binary,More/binary>>)
    end.

sse_replay_cursor_test() -> with_http(fun(P,T) ->
    {200,First} = put(P,"/ntfy/test",T,<<"old">>),
    ID = maps:get(<<"id">>,jsx:decode(First,[return_maps])),
    {200,Second} = put(P,"/ntfy/test",T,<<"new">>),
    Next = maps:get(<<"id">>,jsx:decode(Second,[return_maps])),
    H = [{"last-event-id",binary_to_list(ID)}|headers(T)],
    {200,Data} = request(P,get,"/ntfy/test/sse?poll=1",H,<<>>),
    ?assertEqual(nomatch,binary:match(Data,<<"id: ",ID/binary>>)),
    ?assertMatch({0,_},binary:match(Data,<<"id: ",Next/binary,"\ndata: ">>))
end).

unsupported_update_header_test() -> with_http(fun(P,T) ->
    H = [{"x-sequence-id","must-not-create-an-unintended-new-message"}|headers(T)],
    ?assertMatch({400,_},request(P,put,"/ntfy/test",H,<<"update">>)),
    {200,Empty} = get(P,"/ntfy/test/json?poll=1",T),
    ?assertEqual(<<>>,Empty)
end).

websocket_broker_exit_test() -> with_http(fun(P,T) ->
    with_websocket(P,T,fun(Conn,Ref) ->
        _ = ws_message(Conn,Ref),
        ok = gen_server:stop(damage_ntfy),
        ?assertEqual({1001,<<"Notification service restarting">>},ws_close(Conn,Ref))
    end)
end).

%% kill bypasses terminate/2: the broker monitor must still close the socket.
websocket_broker_killed_test() -> with_http(fun(P,T) ->
    with_websocket(P,T,fun(Conn,Ref) ->
        _ = ws_message(Conn,Ref),
        Broker = whereis(damage_ntfy),
        Mon = erlang:monitor(process,Broker),
        try
            exit(Broker,kill),
            receive {'DOWN',Mon,process,Broker,killed} -> ok
            after 2000 -> error(broker_did_not_exit) end,
            ?assertEqual({1001,<<"Notification service restarting">>},ws_close(Conn,Ref))
        after erlang:demonitor(Mon,[flush]) end
    end)
end).

%% The HTTP upgrade can succeed while the broker is unavailable. The first
%% WebSocket frame must then be a decodable close, never a protocol error.
websocket_subscription_unavailable_test() -> with_http(fun(P,T) ->
    ok = gen_server:stop(damage_ntfy),
    with_websocket(P,T,fun(Conn,Ref) ->
        ?assertEqual({1011,<<"Subscription unavailable">>},ws_close(Conn,Ref))
    end)
end).

websocket_slow_consumer_close_test() -> with_http(fun(P,T) ->
    with_websocket(P,T,fun(Conn,Ref) ->
        _ = ws_message(Conn,Ref),
        %% Deterministically fill the subscription's delivery budget. This
        %% exercises real broker fanout without racing the WebSocket's ACKs.
        _ = sys:replace_state(damage_ntfy,fun(S) ->
            Max = maps:get(max_pending_per_subscriber,maps:get(c,S)),
            Subs = maps:get(subs,S),
            ?assertEqual(1,map_size(Subs)),
            S#{subs := maps:map(fun(_,Sub) -> Sub#{pending := Max} end,Subs)}
        end),
        {200,B} = put(P,"/ntfy/test",T,<<"retained for reconnect">>),
        ?assertEqual({1011,<<"Reconnect to replay retained messages">>},ws_close(Conn,Ref)),
        ?assertMatch(#{subscribers := 0},damage_ntfy:status()),
        {200,Replay} = get(P,"/ntfy/test/json?poll=1&since=all",T),
        ?assertEqual([jsx:decode(B,[return_maps])],lines(Replay))
    end)
end).

%% Validate actual handler replies through the linked Cowlib decoder, not just
%% tuple shapes: frame/2 may encode codes that parse_payload/9 later rejects.
websocket_close_frames_roundtrip_test() ->
    damage_ntfy_tests:with_service(#{},fun() ->
        Ref = make_ref(), Mon = make_ref(),
        S = #{ref => Ref,broker_monitor => Mon},
        assert_close_frame(1001,<<"Notification service restarting">>,
            damage_ntfy_http:websocket_info({'DOWN',Mon,process,self(),normal},S)),
        assert_close_frame(1011,<<"Reconnect to replay retained messages">>,
            damage_ntfy_http:websocket_info({ntfy_close,Ref,slow_consumer},S)),
        assert_close_frame(1008,<<"Publish over HTTP">>,
            damage_ntfy_http:websocket_handle({text,<<"not allowed">>},S)),
        assert_close_frame(1008,<<"Publish over HTTP">>,
            damage_ntfy_http:websocket_handle({binary,<<0>>},S)),
        %% An unrelated monitor must not disconnect this subscription.
        ?assertEqual({ok,S},damage_ntfy_http:websocket_info(
            {'DOWN',make_ref(),process,self(),normal},S)),
        ok = gen_server:stop(damage_ntfy),
        Init = #{topics => [<<"test">>],subject => <<"test">>,
            options => (damage_ntfy_tests:options(none))#{poll := false}},
        assert_close_frame(1011,<<"Subscription unavailable">>,
            damage_ntfy_http:websocket_init(Init))
    end).

assert_close_frame(Code,Reason,{reply,Frame,_}) ->
    ?assertEqual({close,Code,Reason},Frame),
    Wire = iolist_to_binary(cow_ws:frame(Frame,#{})),
    {close,FragState,Rsv,Len,Mask,Payload} = cow_ws:parse_header(Wire,#{},undefined),
    ?assertEqual(undefined,Mask),
    ?assertEqual({ok,Code,Reason,0,<<>>},
        cow_ws:parse_payload(Payload,Mask,0,0,close,Len,FragState,#{},Rsv)).

with_websocket(Port,Token,Fun) ->
    {ok,Conn} = gun:open("127.0.0.1",Port,#{protocols => [http],retry => 0}),
    try
        {ok,http} = gun:await_up(Conn),
        Ref = gun:ws_upgrade(Conn,"/ntfy/test/ws?since=none",
            [{<<"authorization">>,<<"Bearer ",Token/binary>>}]),
        receive {gun_upgrade,Conn,Ref,[<<"websocket">>],_} -> ok
        after 2000 -> error(no_upgrade) end,
        Fun(Conn,Ref)
    after gun:close(Conn) end.

ws_close(Conn,Ref) ->
    ws_close(Conn,Ref,erlang:monotonic_time(millisecond)+2000).
ws_close(Conn,Ref,Deadline) ->
    Left = max(0,Deadline-erlang:monotonic_time(millisecond)),
    receive
        {gun_ws,Conn,Ref,{close,Code,Reason}} -> {Code,Reason};
        {gun_ws,Conn,Ref,close} -> error(close_without_status);
        {gun_ws,Conn,Ref,{text,B}} ->
            E = jsx:decode(B,[return_maps]),
            ?assertEqual(<<"keepalive">>,maps:get(<<"event">>,E)),
            ws_close(Conn,Ref,Deadline);
        {gun_ws,Conn,Ref,ping} -> ws_close(Conn,Ref,Deadline);
        {gun_ws,Conn,Ref,pong} -> ws_close(Conn,Ref,Deadline);
        {gun_ws,Conn,Ref,{ping,_}} -> ws_close(Conn,Ref,Deadline);
        {gun_ws,Conn,Ref,{pong,_}} -> ws_close(Conn,Ref,Deadline);
        {gun_error,Conn,Ref,Why} -> error({websocket_error_before_close,Why});
        {gun_error,Conn,Why} -> error({connection_error_before_close,Why});
        {gun_down,Conn,_,Why,_} -> error({connection_down_before_close,Why});
        {gun_down,Conn,_,Why,_,_} -> error({connection_down_before_close,Why})
    after Left -> error(no_close_frame) end.
