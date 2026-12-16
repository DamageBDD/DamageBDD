%% Verify the production stream chain with loopback HTTP and local responses.
%% No feature runner, wallet, invoice or public endpoint is involved.
-module(damage_lodgeit_http_tests).

-include_lib("eunit/include/eunit.hrl").

-export([init/2, on_stop/4]).

stream_accounting_test_() ->
    {timeout, 25, fun stream_accounting/0}.

stream_accounting() ->
    {ok, _} = application:ensure_all_started(prometheus_cowboy),
    {ok, _} = application:ensure_all_started(cowboy_telemetry),
    ok = damage_metrics:init(),
    Ref = make_ref(),
    Stops = atomics:new(1, []),
    Paths = [
        {"/metrics", 200, metrics},
        {"/api/version", 200, other},
        {"/execute_feature", 402, execute_feature},
        {"/execute_feature", 402, execute_feature},
        {"/execute_feature", 200, execute_feature},
        {"/api/nwc/mint", 400, nwc_mint},
        {"/api/nwc/mint", 503, nwc_mint},
        {"/api/nwc/mint", 402, nwc_mint},
        {"/api/nwc/mint", 200, nwc_mint}
    ],
    Routes = lists:usort([{Path, ?MODULE, []} || {Path, _, _} <- Paths]),
    Dispatch = cowboy_router:compile([{'_', Routes}]),
    Stream = maps:with([metrics_callback, stream_handlers], damage_http_listener:protocol_options()),
    Protocol = Stream#{env => #{dispatch => Dispatch}},
    Transport = #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
    ok = telemetry:attach(Ref, [cowboy, request, stop], fun ?MODULE:on_stop/4, {Ref, Stops}),
    try
        {ok, _} = cowboy:start_clear(Ref, Transport, Protocol),
        try
            Port = ranch:get_port(Ref),
            lists:foreach(fun({Path, Code, Route}) ->
                Labels = [Route, integer_to_list(Code)],
                Before = prometheus_counter:value(damage_http_requests_total, Labels),
                request(Port, Path, Code),
                ?assertEqual(Before + 1, prometheus_counter:value(damage_http_requests_total, Labels))
            end, Paths),
            ?assertEqual(length(Paths), atomics:get(Stops, 1))
        after
            cowboy:stop_listener(Ref)
        end
    after
        telemetry:detach(Ref)
    end.

on_stop(_, _, #{ref := Ref}, {Ref, Stops}) -> atomics:add(Stops, 1, 1);
on_stop(_, _, _, _) -> ok.

init(Req, []) ->
    Code = binary_to_integer(cowboy_req:header(<<"x-fixture-status">>, Req)),
    {ok, cowboy_req:reply(Code, #{}, <<"fixture">>, Req), Code}.

request(Port, Path, Code) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 3000),
    try
        Method = case Path of "/metrics" -> "GET"; "/api/version" -> "GET"; _ -> "POST" end,
        ok = gen_tcp:send(S, [Method, " ", Path, " HTTP/1.1\r\nHost: localhost\r\n",
            "X-Fixture-Status: ", integer_to_binary(Code), "\r\n",
            "Content-Length: 0\r\nConnection: close\r\n\r\n"]),
        %% Waiting for the connection to close also waits for stream termination.
        Reply = read_until_close(S, <<>>),
        ?assertMatch({0, _}, binary:match(Reply, <<"HTTP/1.1 ", (integer_to_binary(Code))/binary, " ">>))
    after
        gen_tcp:close(S)
    end.

read_until_close(S, Acc) ->
    case gen_tcp:recv(S, 0, 3000) of
        {ok, Part} -> read_until_close(S, <<Acc/binary, Part/binary>>);
        {error, closed} -> Acc
    end.
