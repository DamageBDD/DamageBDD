-module(ecai_bitcoin_l2_http_tests).
-include_lib("eunit/include/eunit.hrl").

snapshot() -> #{schema => 1, updated_at => 1000, state => running,
    registration => #{node_id => <<"test">>, seed => <<"not-for-browser">>},
    link => #{interface => <<"eth0">>, carrier => true},
    bitcoin => #{height => 42, rpc_password => <<"not-for-browser">>},
    peers => [#{remote_height => 45, private_key => <<"not-for-browser">>}],
    metrics => #{submitted_blocks => 4}}.

fresh_and_redacted_test() ->
    Status = ecai_bitcoin_l2_http:decode_status(jsx:encode(snapshot()), 1005),
    ?assertEqual(true, maps:get(fresh, Status)),
    ?assertEqual(42, maps:get(<<"height">>, maps:get(bitcoin, Status))),
    ?assertEqual(nomatch, binary:match(jsx:encode(Status), <<"not-for-browser">>)).

stale_and_future_test() ->
    Bin = jsx:encode(snapshot()),
    lists:foreach(fun(Now) ->
        ?assertMatch(#{state := <<"stale_status">>, fresh := false},
            ecai_bitcoin_l2_http:decode_status(Bin, Now))
    end, [1016, 994]).

invalid_and_oversized_test() ->
    lists:foreach(fun(Bin) ->
        ?assertMatch(#{state := invalid_status, fresh := false},
            ecai_bitcoin_l2_http:decode_status(Bin, 1000))
    end, [<<"not JSON">>, binary:copy(<<"x">>, 65537),
           jsx:encode((snapshot())#{peers => lists:duplicate(9, #{})})]).

admin_policy_test() ->
    Old = application:get_env(damage, node_admins),
    Admin = <<"test-admin">>,
    Auth = #{authenticated => true, node_admin => true, public_key => Admin, auth_mode => custodial},
    try
        application:set_env(damage, node_admins, [Admin]),
        ?assert(ecai_bitcoin_l2_http:authorize(Auth)),
        ?assertNot(ecai_bitcoin_l2_http:authorize(Auth#{auth_mode => wallet})),
        ?assertNot(ecai_bitcoin_l2_http:authorize(Auth#{public_key => <<"other">>})),
        ?assertNot(ecai_bitcoin_l2_http:authorize(Auth#{node_admin => false})),
        ?assertNot(ecai_bitcoin_l2_http:authorize(#{}))
    after
        case Old of undefined -> application:unset_env(damage, node_admins);
                    {ok, Value} -> application:set_env(damage, node_admins, Value) end
    end.
