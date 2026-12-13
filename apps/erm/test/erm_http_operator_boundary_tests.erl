-module(erm_http_operator_boundary_tests).
-include_lib("eunit/include/eunit.hrl").

existing_public_adapters_only_show_test() -> fixture(fun() ->
    [?assertEqual(#{<<"status">> => <<"ok">>}, response(App, <<"show">>))
        || App <- [<<"chat">>, <<"dose">>]],
    ?assertEqual(1, meck:num_calls(erm_chat, show, [])),
    ?assertEqual(1, meck:num_calls(erm_dose, show, [])),
    ?assertMatch({405, #{<<"error">> := <<"only_show_is_supported">>}},
        response(<<"chat">>, <<"close">>)),
    ?assertEqual(1, meck:num_calls(erm_chat, show, []))
end).

owner_and_configuration_apps_are_not_public_test() -> fixture(fun() ->
    Apps = [<<"autonomy">>, <<"ecai_operator">>, <<"ecai_operator_ui">>,
        <<"maintenance_agent">>, <<"config">>, <<"launcher">>, <<"sup">>],
    [?assertMatch({403, #{<<"error">> := <<"app_not_public">>}}, response(App, <<"show">>))
        || App <- Apps],
    ?assertEqual(0, meck:num_calls(erm_chat, show, [])),
    ?assertEqual(0, meck:num_calls(erm_dose, show, []))
end).

unknown_request_text_never_creates_atoms_test() -> fixture(fun() ->
    %% Test unique input names directly: unrelated lazy OTP module loading can
    %% change the VM's total atom_count without indicating unsafe conversion.
    Nonce = integer_to_binary(erlang:unique_integer([positive, monotonic])),
    Unknown = <<"ecai_operator_unknown_", Nonce/binary>>,
    Module = <<"erm_", Unknown/binary>>,
    Action = <<"owner_mutation_", Nonce/binary>>,
    ?assertError(badarg, binary_to_existing_atom(Module, utf8)),
    ?assertError(badarg, binary_to_existing_atom(Action, utf8)),
    ?assertMatch({403, _}, response(Unknown, Action)),
    ?assertMatch({405, _}, response(<<"chat">>, Action)),
    ?assertError(badarg, binary_to_existing_atom(Module, utf8)),
    ?assertError(badarg, binary_to_existing_atom(Action, utf8))
end).

correct_action_binding_and_missing_app_test() -> fixture(fun() ->
    ?assertMatch({400, #{<<"error">> := <<"app_required">>}}, response(undefined, <<"show">>)),
    Req = #{bindings => #{app => <<"chat">>, action => <<"install">>, function => <<"show">>}},
    {stop, Replied, _} = erm_http:to_json(Req, #{action => app}),
    ?assertEqual(405, maps:get(response_status, Replied)),
    ?assertEqual(0, meck:num_calls(erm_chat, show, []))
end).

public_adapter_failure_is_redacted_test() -> fixture(fun() ->
    ok = meck:expect(erm_chat, show, fun() -> error({private, <<"credential-value">>}) end),
    ?assertEqual({503, #{<<"error">> => <<"app_unavailable">>}}, response(<<"chat">>, <<"show">>))
end).

response(App, Action) ->
    Req = #{bindings => #{app => App, action => Action}},
    case erm_http:to_json(Req, #{action => app}) of
        {Body, Req, _} when is_binary(Body) -> jsx:decode(Body, [return_maps]);
        {stop, Replied, _} ->
            {maps:get(response_status, Replied), jsx:decode(maps:get(response_body, Replied), [return_maps])}
    end.

fixture(F) ->
    Modules = [cowboy_req, erm_chat, erm_dose],
    [ok = meck:new(M, [non_strict, no_link]) || M <- Modules],
    try
        ok = meck:expect(cowboy_req, binding,
            fun(Key, Req) -> maps:get(Key, maps:get(bindings, Req), undefined) end),
        ok = meck:expect(cowboy_req, binding,
            fun(Key, Req, Default) -> maps:get(Key, maps:get(bindings, Req), Default) end),
        ok = meck:expect(cowboy_req, reply,
            fun(Code, Headers, Body, Req) ->
                Req#{response_status => Code, response_headers => Headers, response_body => Body}
            end),
        ok = meck:expect(erm_chat, show, fun() -> ok end),
        ok = meck:expect(erm_dose, show, fun() -> {ok, self()} end),
        F()
    after [meck:unload(M) || M <- lists:reverse(Modules)] end.
