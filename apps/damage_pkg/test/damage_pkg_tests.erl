-module(damage_pkg_tests).
-include_lib("eunit/include/eunit.hrl").

desc_test() ->
    Data = <<"%NAME%\napp\n\n%VERSION%\n2:3-1\n\n%DEPENDS%\nfoo>=2\nlibbar.so=1-64\n\n"
             "%OPTDEPENDS%\nopt: optional\n\n%PROVIDES%\ntool=2\n\n">>,
    ?assertEqual(#{name => <<"app">>, version => <<"2:3-1">>,
                   depends => [<<"foo>=2">>, <<"libbar.so=1-64">>],
                   provides => [<<"tool=2">>]}, damage_pkg_arch:parse_desc(Data)).

invalid_desc_test() ->
    ?assertError({badmatch, _}, damage_pkg_arch:parse_desc(<<"%NAME%\nname\n">>)).

updates_test() ->
    P = #{<<"pkg">> => <<"1:1-1">>},
    U = damage_pkg_arch:upgrades({0, <<"pkg 1:1-1 -> 2:2-1 [ignored]\n">>}, P),
    ?assertMatch(#{<<"pkg">> := #{to := <<"2:2-1">>, flags := [<<"[ignored]">>]}}, U),
    ?assertEqual(#{}, damage_pkg_arch:upgrades({1, <<>>}, P)),
    ?assertThrow(upgrade_query_failed, damage_pkg_arch:upgrades({1, <<"missing db">>}, P)),
    ?assertError({badmatch, _}, damage_pkg_arch:upgrades({0, <<"pkg 0 -> 2\n">>}, P)).

provider_cycle_test() ->
    A = #{version => <<"1">>, depends => [<<"c">>], provides => [<<"lib.so=1-64">>]},
    B = A#{depends => [<<"lib.so=1-64">>], provides => []},
    C = B#{depends => [<<"b">>]},
    G = ecai_pkg_index:build(#{<<"a">> => A, <<"b">> => B, <<"c">> => C}),
    ?assertEqual([<<"b">>], ecai_pkg_index:dependents(G, <<"a">>)),
    ?assertEqual([<<"b">>], ecai_pkg_index:dependents(G, <<"lib.so">>)),
    ?assertEqual([<<"a">>, <<"b">>, <<"c">>], ecai_pkg_index:affected(G, [<<"a">>])),
    ?assertEqual([<<"a">>], ecai_pkg_index:providers(G, <<"lib.so">>)),
    ?assertEqual([<<"b">>], ecai_pkg_index:providers(G, <<"b">>)),
    ?assertEqual([], ecai_pkg_index:providers(G, <<"absent">>)),
    [R] = ecai_pkg_index:relations(G, <<"b">>),
    ?assertEqual(32, byte_size(ecai_relation:key(R))),
    ?assertMatch(#{meta := #{spec := <<"lib.so=1-64">>}}, R),
    ?assertEqual([], ecai_pkg_index:affected(G, [])).

invalid_name_test() ->
    lists:foreach(fun(N) ->
        ?assertEqual({error, invalid_package}, damage_pkg_arch:check({files, N}))
    end, [<<"--help">>, <<"foo\n">>, <<"foo/bar">>, <<"x;id">>, <<>>]).

role_test() ->
    Parts = ["I refresh the Arch package inventory"],
    ?assert(steps_damage_pkg:matches_step(Parts)),
    ?assertNot(steps_damage_pkg:matches_step(["unrelated"])),
    ?assertNot(steps_utils:step_module_allowed(steps_damage_pkg, #{})),
    ?assertThrow(unauthorized, steps_damage_pkg:step([], #{}, <<"Given">>, 1, Parts, [])),
    ?assertThrow(unauthorized, steps_damage_pkg:step_dry([], #{}, <<"Given">>, 1, Parts, [])).
