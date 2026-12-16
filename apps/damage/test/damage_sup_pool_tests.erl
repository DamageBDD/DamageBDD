-module(damage_sup_pool_tests).
-include_lib("eunit/include/eunit.hrl").

legacy_ai_pool_test() ->
    Size = [{size, 1}, {max_overflow, 2}],
    Current = [{damage, Size, []}, {formatter, [{size, 2}], []}],
    Legacy = [{damage_ai, Size, []}, {cln, Size, []} | Current],
    Expected = [
        poolboy:child_spec(Name, [{name, {local, Name}}, {worker_module, Name} | Options], Args)
     || {Name, Options, Args} <- Current
    ],
    Previous = application:get_env(damage, pools),
    try
        ?assertEqual(Expected, pool_specs(Legacy)),
        ?assertEqual(Expected, pool_specs(Current)),
        ?assertEqual([], pool_specs([]))
    after
        case Previous of
            undefined -> application:unset_env(damage, pools);
            {ok, Value} -> application:set_env(damage, pools, Value)
        end
    end.

pool_specs(Pools) ->
    ok = application:set_env(damage, pools, Pools),
    {ok, {_, Children}} = damage_sup:init([]),
    [Spec || {_, {poolboy, start_link, _}, _, _, _, _} = Spec <- Children].
