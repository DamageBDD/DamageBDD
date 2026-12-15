-module(erm_wx_cleanup_tests).
-include_lib("eunit/include/eunit.hrl").

helper_has_no_hard_wx_dependency_test() ->
    lists:foreach(fun(Module) ->
        {ok, {Module, [{imports, Imports}]}} =
            beam_lib:chunks(code:which(Module), [imports]),
        ?assertEqual([], [Import || Import = {wx, _, _} <- Imports])
    end, [erm_otp_compat, erm_app]).

missing_backend_is_not_loaded_test() ->
    ?assertEqual(false, code:is_loaded(wx)),
    ?assertEqual(ok, erm_otp_compat:destroy_wx()),
    ?assertEqual(false, code:is_loaded(wx)).

application_stop_without_wx_test() ->
    ?assertEqual(false, code:is_loaded(wx)),
    persistent_term:put(erm_wx_env, unused_environment),
    ?assertEqual(ok, erm_app:stop(undefined)),
    ?assertEqual(undefined, persistent_term:get(erm_wx_env, undefined)),
    ?assertEqual(false, code:is_loaded(wx)).

missing_environment_is_not_destroyed_test() -> with_wx(fun() ->
    put(wx_test_environment, missing),
    ?assertEqual(ok, erm_otp_compat:destroy_wx()),
    ?assertEqual(undefined, get(wx_test_destroyed))
end).

empty_environment_is_not_destroyed_test() -> with_wx(fun() ->
    lists:foreach(fun(Env) ->
        put(wx_test_environment, Env),
        ?assertEqual(ok, erm_otp_compat:destroy_wx()),
        ?assertEqual(undefined, get(wx_test_destroyed))
    end, [undefined, false])
end).

existing_environment_uses_zero_arity_destroy_test() -> with_wx(fun() ->
    put(wx_test_environment, existing_environment),
    ?assertEqual(ok, erm_otp_compat:destroy_wx()),
    ?assertEqual(true, get(wx_test_destroyed))
end).

stale_environment_shutdown_is_best_effort_test() -> with_wx(fun() ->
    put(wx_test_environment, existing_environment),
    put(wx_test_destroy_error, true),
    ?assertEqual(ok, erm_otp_compat:destroy_wx()),
    ?assertEqual(true, get(wx_test_destroyed))
end).

catch_value_semantics_are_preserved_test() ->
    ?assertEqual(result, erm_otp_compat:catch_value(fun() -> result end)),
    ?assertEqual(thrown, erm_otp_compat:catch_value(fun() -> throw(thrown) end)),
    ?assertEqual({'EXIT', stopped}, erm_otp_compat:catch_value(fun() -> exit(stopped) end)),
    ?assertMatch({'EXIT', {badarg, [_|_]}},
        erm_otp_compat:catch_value(fun() -> error(badarg) end)).

with_wx(Fun) ->
    Fixture = filename:join([os:getenv("ERM_WX_TEST_TMP"), "fixture", "wx"]),
    {module, wx} = code:load_abs(Fixture),
    try Fun()
    after
        code:delete(wx), code:purge(wx),
        lists:foreach(fun erase/1,
            [wx_test_environment, wx_test_destroyed, wx_test_destroy_error])
    end.
