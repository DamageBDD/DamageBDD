%% Exercise the real HTTP transport on a disposable, explicitly granted origin.
-module(damage_linkcheck_http_tests).
-include_lib("eunit/include/eunit.hrl").

recursive_http_test_() ->
    {timeout, 30, fun() -> check_site(404), check_site(200) end}.

check_site(Status) ->
    {ok, _} = application:ensure_all_started(gun),
    {ok, Listen} = gen_tcp:listen(0, [
        binary, {ip, {127,0,0,1}}, {packet, line}, {active, false}
    ]),
    {ok, Port} = inet:port(Listen),
    Authority = <<"127.0.0.1:", (integer_to_binary(Port))/binary>>,
    Base = <<"http://", Authority/binary>>,
    Owner = <<"ak_linkcheck_fixture">>,
    Previous = application:get_env(damage, monitor_private_targets),
    Parent = self(),
    Pid = spawn(fun() -> serve(Listen, Status, Parent) end),
    try
        ok = application:set_env(damage, monitor_private_targets, [{Owner, Base}]),
        Context = steps_http:step([], #{public_key => Owner}, <<"Given">>, 1,
            ["I am using server", binary_to_list(Base)], []),
        Headers = [{<<"authorization">>, <<"Bearer fixture-secret">>},
                   {<<"cookie">>, <<"session=fixture-secret">>},
                   {<<"x-api-key">>, <<"fixture-secret">>}],
        Parts = ["I recursively check links from", "/", "to depth", "2",
                 "with at most", "12", "requests"],
        C = steps_linkcheck:step([], Context#{headers => Headers}, <<"When">>, 2, Parts, []),
        ?assertMatch(#{link_check := #{requests := 5, redirects := 1, complete := true}}, C),
        Unit = steps_utils:step_dry([], #{}, <<"When">>, 2, Parts, []),
        ?assertEqual(5 * maps:get(step_spend, Unit), maps:get(step_spend, C)),
        Paths = [request(Pid, Authority) || _ <- lists:seq(1, 5)],
        ?assertEqual([<<"/">>, <<"/docs/">>, <<"/docs/item">>, <<"/final">>, <<"/go">>],
                     lists:sort(Paths)),
        Result = steps_linkcheck:step([], C, <<"Then">>, 3, ["there should be no broken links"], []),
        case Status of
            404 ->
                ?assertMatch(#{link_check := #{broken := [#{reason := 404}]}}, Result),
                Failure = maps:get(fail, Result),
                ?assertMatch({_, _}, binary:match(Failure, <<"404">>)),
                ?assertMatch({_, _}, binary:match(Failure, <<"/docs/item">>));
            200 -> ?assertNot(maps:is_key(fail, Result))
        end
    after
        gen_tcp:close(Listen),
        exit(Pid, kill),
        case Previous of
            undefined -> application:unset_env(damage, monitor_private_targets);
            {ok, Value} -> application:set_env(damage, monitor_private_targets, Value)
        end
    end.

request(Pid, Authority) ->
    receive
        {Pid, Path, Headers} ->
            ?assertEqual(Authority, maps:get(<<"host">>, Headers)),
            ?assertEqual(#{}, maps:with([<<"authorization">>, <<"cookie">>, <<"x-api-key">>], Headers)),
            Path
    after 1000 -> error(missing_fixture_request)
    end.

serve(Listen, Status, Parent) ->
    case gen_tcp:accept(Listen) of
        {error, closed} -> ok;
        {ok, Socket} ->
            {ok, Line} = gen_tcp:recv(Socket, 0, 2000),
            [<<"GET">>, Path, _] = binary:split(Line, <<" ">>, [global]),
            Parent ! {self(), Path, headers(Socket, #{})},
            {Code, Extra, Body} = route(Path, Status),
            ok = gen_tcp:send(Socket, [
                "HTTP/1.1 ", integer_to_binary(Code), " Fixture\r\n", Extra,
                "Content-Type: text/html\r\nSet-Cookie: key=fixture-secret\r\n",
                "Connection: close\r\nContent-Length: ", integer_to_binary(byte_size(Body)),
                "\r\n\r\n", Body
            ]),
            gen_tcp:close(Socket),
            serve(Listen, Status, Parent)
    end.

headers(Socket, Acc) ->
    case gen_tcp:recv(Socket, 0, 2000) of
        {ok, <<"\r\n">>} -> Acc;
        {ok, Line} ->
            [K, V] = binary:split(Line, <<":">>),
            headers(Socket, Acc#{string:lowercase(K) => string:trim(V)})
    end.

route(<<"/">>, _) ->
    {200, [], <<"<a href='docs/'>docs</a><a href='/docs/#dup'>dup</a><a href='/go'>go</a>">>};
route(<<"/docs/">>, _) ->
    {200, [], <<"<a href='../'>home</a><a href='item'>item</a>">>};
route(<<"/docs/item">>, Status) -> {Status, [], <<"Item">>};
route(<<"/go">>, _) -> {302, "Location: ./final\r\n", <<>>};
route(<<"/final">>, _) -> {200, [], <<"OK">>};
route(_, _) -> {500, [], <<"Unexpected path">>}.
