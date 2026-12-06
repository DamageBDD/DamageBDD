%% Offline tests only. No node bootstrap, real keys or exchange requests.
-module(damage_mm_auth_tests).
-include_lib("eunit/include/eunit.hrl").

path() -> <<"/api/spot/accountList">>.
credentials() -> #{api_key => <<"fixture-key">>, api_secret => <<"fixture-secret">>}.
response(Status, J) -> {ok, #{status => Status, body => jsx:encode(J)}}.
decode(R) -> damage_mm_coinstore:decode_response(R, post, path(), direct, []).

signing_reference_test() ->
    ?assertEqual(<<"a8520df0d928eda51af16170a9f07cf8a8ca2c3bc7e522e83544e1ee0bd6face">>,
        damage_mm_coinstore:sign(<<"test-only-secret">>, 1700000000000,
                                 <<"symbol=DAMAGEUSDT">>)).

empty_post_signs_exact_body_test() ->
    T = 1700000000000, C = credentials(),
    {Path, H, Body} = damage_mm_coinstore:prepare_request(C, post, path(), #{}, T),
    ?assertEqual(path(), Path), ?assertEqual(<<"{}">>, Body),
    ?assertEqual(integer_to_binary(T), proplists:get_value(<<"x-cs-expires">>, H)),
    ?assertEqual(damage_mm_coinstore:sign(maps:get(api_secret, C), T, Body),
                 proplists:get_value(<<"x-cs-sign">>, H)).

get_signs_exact_query_test() ->
    T = 1700000000000, C = credentials(),
    {Target, H, <<>>} = damage_mm_coinstore:prepare_request(C, get, path(),
        [{<<"symbol">>, <<"DAMAGEUSDT">>}, {<<"clOrdId">>, <<"x y+&?">>}], T),
    [_Path, Query] = binary:split(Target, <<"?">>),
    ?assertEqual(damage_mm_coinstore:sign(maps:get(api_secret, C), T, Query),
                 proplists:get_value(<<"x-cs-sign">>, H)),
    ?assertNotEqual(damage_mm_coinstore:sign(maps:get(api_secret, C), T, <<>>),
                    proplists:get_value(<<"x-cs-sign">>, H)).

public_request_has_no_auth_test() ->
    {_, H, <<>>} = damage_mm_coinstore:prepare_request(public, get, path(), [], 0),
    ?assertEqual(undefined, proplists:get_value(<<"x-cs-apikey">>, H)),
    ?assertEqual(undefined, proplists:get_value(<<"x-cs-sign">>, H)).

success_numeric_and_string_codes_test() ->
    lists:foreach(fun(Code) ->
        ?assertEqual({ok, []}, decode(response(200, #{code => Code, data => []})))
    end, [0, <<"0">>]).

application_1401_retains_details_test() ->
    R = response(200, #{code => 1401, message => <<"Request IP is not in the IP whitelist">>}),
    {error, {exchange_rejected, <<"1401">>, D}} = decode(R),
    ?assertEqual(path(), maps:get(endpoint, D)),
    ?assertEqual(post, maps:get(method, D)),
    ?assertEqual(200, maps:get(http_status, D)),
    ?assertEqual(direct, maps:get(proxy, D)),
    ?assertEqual(<<"Request IP is not in the IP whitelist">>, maps:get(message, D)).

msg_alias_test() ->
    R = response(200, #{code => <<"1401">>, msg => <<"Signature failure">>}),
    ?assertMatch({error, {exchange_rejected, <<"1401">>, #{message := <<"Signature failure">>}}}, decode(R)).

http_403_is_not_fabricated_1401_test() ->
    R = {ok, #{status => 403, body => <<"<html>Forbidden</html>">>}},
    ?assertMatch({error, {exchange_http_error, 403, #{http_status := 403, message := <<>>}}}, decode(R)).

http_403_with_app_code_retains_both_test() ->
    R = response(403, #{code => 1401, message => <<"Signature failure">>}),
    ?assertMatch({error, {exchange_rejected, <<"1401">>, #{http_status := 403}}}, decode(R)).

non_200_success_body_is_not_success_test() ->
    ?assertMatch({error, {exchange_http_error, 500, _}},
        decode(response(500, #{code => 0, data => []}))).

malformed_json_test() ->
    ?assertEqual({error, invalid_exchange_response},
        decode({ok, #{status => 200, body => <<"not-json">>}})),
    ?assertEqual({error, invalid_exchange_response}, decode(response(200, #{code => 0}))),
    ?assertEqual({error, invalid_exchange_response}, decode(response(200, [1, 2]))).

oversized_response_test() ->
    ?assertEqual({error, invalid_exchange_response},
        decode({ok, #{status => 200, body => binary:copy(<<" ">>, 2000001)}})).

redaction_before_truncation_test() ->
    K = <<"short-key">>, S = <<"short-secret">>, Sig = binary:copy(<<"a">>, 64),
    Message = <<K/binary, " ", S/binary, " ", Sig/binary, "\r\nSignature failure">>,
    R = response(200, #{code => 1401, message => Message}),
    {error, {exchange_rejected, _, D}} =
        damage_mm_coinstore:decode_response(R, post, path(), socks5, [K, S, Sig]),
    M = maps:get(message, D),
    lists:foreach(fun(Secret) -> ?assertEqual(nomatch, binary:match(M, Secret)) end, [K,S,Sig]),
    ?assertEqual(nomatch, binary:match(M, <<"\n">>)),
    Long = <<(binary:copy(<<"word ">>, 47))/binary, S/binary>>,
    Cut = damage_mm_coinstore:safe_message(Long, [S]),
    ?assert(byte_size(Cut) =< 240),
    ?assertEqual(nomatch, binary:match(Cut, <<"short">>)).

safe_reason_retains_only_public_details_test() ->
    D = #{method => post, endpoint => path(), http_status => 200, proxy => direct,
          message => <<"Signature failure">>, api_secret => <<"must-not-escape">>},
    {exchange_rejected, <<"1401">>, Safe} =
        damage_mm_cycle:safe_reason({exchange_rejected, <<"1401">>, D}),
    ?assertEqual(5, map_size(Safe)),
    ?assertNot(maps:is_key(api_secret, Safe)),
    ?assertEqual(market_maker_cycle_failed,
        damage_mm_cycle:safe_reason({some_exception, #{api_secret => <<"must-not-escape">>}})).

read_diagnostics_do_not_stop_after_first_error_test() ->
    Self = self(),
    Read = fun(Stage, _C, _Symbol) ->
        Self ! {read_diagnostic, Stage},
        case Stage of
            balances -> error({exchange_rejected, <<"1401">>});
            active_orders -> #{decoded => true, count => 0};
            market -> #{decoded => true}
        end
    end,
    R = damage_mm_coinstore:diagnose_checks(<<"DAMAGEUSDT">>, credentials(),
                                           #{mode => read_only}, Read),
    ?assertMatch({error, {exchange_rejected, <<"1401">>}}, maps:get(balances, R)),
    ?assertMatch({ok, _}, maps:get(active_orders, R)),
    ?assertMatch({ok, _}, maps:get(market, R)),
    lists:foreach(fun(Stage) ->
        receive {read_diagnostic, Stage} -> ok after 100 -> error(missing_read) end
    end, [balances, active_orders, market]),
    receive {read_diagnostic, _} -> error(unexpected_read) after 0 -> ok end.

proxy_override_is_explicit_test() ->
    Old = application:get_env(damage, mm_coinstore_proxy),
    try
        application:set_env(damage, mm_coinstore_proxy, direct),
        ?assertEqual(direct, damage_mm_coinstore:proxy_option()),
        application:set_env(damage, mm_coinstore_proxy, {socks5, "127.0.0.1", 9050}),
        ?assertEqual(socks5, damage_mm_coinstore:proxy_kind(damage_mm_coinstore:proxy_option())),
        application:set_env(damage, mm_coinstore_proxy, invalid),
        ?assertError(invalid_coinstore_proxy, damage_mm_coinstore:proxy_option())
    after
        case Old of
            {ok, V} -> application:set_env(damage, mm_coinstore_proxy, V);
            undefined -> application:unset_env(damage, mm_coinstore_proxy)
        end
    end.

ambiguous_placement_stays_unknown_test() ->
    ?assertMatch({unknown, _}, damage_mm_coinstore:placement_error(<<"3111">>)),
    ?assertMatch({unknown, _}, damage_mm_coinstore:placement_error(<<"500">>)),
    ?assertMatch({rejected, <<"1401">>}, damage_mm_coinstore:placement_error(<<"1401">>)).
