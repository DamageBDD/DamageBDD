-module(ecai_autonomy_command_tests).
-include_lib("eunit/include/eunit.hrl").

argv_is_literal_test() ->
    {ok, <<"$(touch /tmp/ecai-do-not-create); x">>} =
        ecai_autonomy_command:run("/usr/bin/printf", ["%s", "$(touch /tmp/ecai-do-not-create); x"], #{}).

clears_inherited_credentials_test() ->
    os:putenv("ECAI_COMMAND_TEST_SECRET", "not-for-child"),
    try
        {ok, Out} = ecai_autonomy_command:run("/usr/bin/env", [], #{}),
        ?assertEqual(nomatch,binary:match(Out,<<"ECAI_COMMAND_TEST_SECRET">>))
    after os:unsetenv("ECAI_COMMAND_TEST_SECRET") end.

absolute_deadline_test() ->
    Start=erlang:monotonic_time(millisecond),
    ?assertEqual({error,timeout},ecai_autonomy_command:run("/usr/bin/sleep",["2"],#{timeout_ms=>40})),
    ?assert(erlang:monotonic_time(millisecond)-Start < 500).

output_limit_test() ->
    ?assertEqual({error,output_limit},ecai_autonomy_command:run("/usr/bin/printf",["123456"],#{max_output_bytes=>3})).

exit_status_test() ->
    ?assertMatch({error,{exit_status,1,_}},ecai_autonomy_command:run("/usr/bin/false",[],#{})).
