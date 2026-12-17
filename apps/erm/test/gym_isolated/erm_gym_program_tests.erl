-module(erm_gym_program_tests).
-include_lib("eunit/include/eunit.hrl").

with_file(Fun) ->
    Name = "erm-gym-program-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Path = filename:join(os:getenv("TMPDIR", "/tmp"), Name),
    try Fun(Path) after file:delete(Path) end.

fixture() ->
    Row = #{name => <<"Band row">>, sets => <<"2">>, reps => <<"10-12">>,
            load => <<"Blue">>, result => <<"10,11">>, rpe => <<"7">>},
    Day = #{week => 1, day => 1, variant => <<"A">>, exercises => [Row, Row#{sets := <<"1">>}]},
    #{version => 1, label => <<"Test">>, strength => [[<<"7">>, <<"Challenging">>]],
      aerobic => [], cycles => [#{label => <<"First">>, workouts => [Day]}]}.

program_and_id_test() ->
    with_file(fun(Path) ->
        Fixture = fixture(),
        ok = file:write_file(Path, json:encode(Fixture)),
        {ok, Program} = erm_gym_program:load(Path),
        ?assertEqual({ok, Program}, erm_gym_program:load(Path)),
        ?assertMatch(#{strength := [{<<"7">>, <<"Challenging">>}],
                       cycles := [#{workouts := [#{variant := <<"A">>,
                          exercises := [#{sets := <<"2">>, result := <<"10,11">>},
                                        #{sets := <<"1">>, warning := <<>>}]}]}]}, Program),
        ok = file:write_file(Path, json:encode(Fixture#{label := <<"Renamed">>})),
        {ok, Renamed} = erm_gym_program:load(Path),
        ?assertEqual(maps:get(id, Program), maps:get(id, Renamed)),
        [Cycle] = maps:get(cycles, Fixture),
        ok = file:write_file(Path, json:encode(Fixture#{cycles := [Cycle, Cycle]})),
        {ok, Different} = erm_gym_program:load(Path),
        ?assertNotEqual(maps:get(id, Program), maps:get(id, Different))
    end).

invalid_program_test() ->
    with_file(fun(Path) ->
        Fixture = fixture(),
        Invalid = [<<>>, <<"{">>, json:encode(Fixture#{version := 2}),
                   json:encode(Fixture#{cycles := []}),
                   json:encode(Fixture#{strength := [<<"invalid">>]}),
                   json:encode(Fixture#{label := <<"bad",0,"label">>}),
                   json:encode(Fixture#{cycles := [#{label => <<"C">>, workouts =>
                       [#{day => 1, week => 1, exercises => [#{name => <<"Incomplete">>}]}]}]})],
        lists:foreach(fun(Data) ->
            ok = file:write_file(Path, Data),
            ?assertEqual({error, invalid_program}, erm_gym_program:load(Path))
        end, Invalid),
        ok = file:write_file(Path, binary:copy(<<" ">>, 4*1024*1024+1)),
        ?assertEqual({error, program_too_large}, erm_gym_program:load(Path))
    end).

default_and_explicit_paths_test() ->
    with_file(fun(Path) ->
        Env = [{K, os:getenv(K)} || K <- ["XDG_DATA_HOME", "ERM_GYM_PROGRAM"]],
        try
            os:putenv("XDG_DATA_HOME", Path),
            os:unsetenv("ERM_GYM_PROGRAM"),
            ?assertEqual(filename:join(Path, "erm/gym/program.json"), erm_gym_program:path()),
            ?assertMatch({ok, #{label := <<"Demo">>, cycles := [#{workouts := [_,_,_]}]}},
                         erm_gym_program:load()),
            os:putenv("ERM_GYM_PROGRAM", Path),
            ?assertEqual({error, enoent}, erm_gym_program:load()),
            ok = file:write_file(Path, json:encode(fixture())),
            ?assertMatch({ok, #{label := <<"Test">>}}, erm_gym_program:load())
        after
            lists:foreach(fun({K,false}) -> os:unsetenv(K);
                             ({K,V}) -> os:putenv(K,V) end, Env)
        end
    end).
