-module(steps_damage_pkg).
-damage_roles([node_admin]).
-export([matches_step/1, step_dry/6, step/6]).

matches_step(["I refresh the Arch package inventory"]) -> true;
matches_step(["the Arch package", _,"is installed"]) -> true;
matches_step(["the Arch package", _,"requires", _]) -> true;
matches_step(["the Arch package", _,"has no missing files"]) -> true;
matches_step(["the Arch package database is consistent"]) -> true;
matches_step(["there are no pending Arch upgrades"]) -> true;
matches_step(_) -> false.

step_dry(Config, C, K, N, Parts, Args) ->
    case matches_step(Parts) of
        true ->
            steps_utils:ensure_admin(C),
            steps_utils:step_dry(Config, C, K, N, Parts, Args);
        false -> erlang:error(function_clause)
    end.

step(_, C, _, _, ["I refresh the Arch package inventory"], _) ->
    steps_utils:ensure_admin(C),
    case damage_pkg:sync() of
        {ok, Summary} -> C#{arch_inventory => Summary};
        {error, Reason} -> fail(maps:remove(arch_inventory, C), Reason)
    end;
step(_, C, _, _, ["the Arch package", Name, "is installed"], _) ->
    verify(C, {installed, bin(Name)});
step(_, C, _, _, ["the Arch package", Name, "requires", Capability], _) ->
    verify(C, {requires, bin(Name), bin(Capability)});
step(_, C, _, _, ["the Arch package", Name, "has no missing files"], _) ->
    verify(C, {files, bin(Name)});
step(_, C, _, _, ["the Arch package database is consistent"], _) ->
    verify(C, database);
step(_, C, _, _, ["there are no pending Arch upgrades"], _) ->
    verify(C, no_updates).

bin(Value) -> unicode:characters_to_binary(Value).

verify(C, Check) ->
    steps_utils:ensure_admin(C),
    case maps:get(arch_inventory, C, undefined) of
        #{snapshot := Id} when is_binary(Id) ->
            case damage_pkg:verify(Id, Check) of
                ok -> C;
                {error, Reason} -> fail(C, Reason)
            end;
        _ -> fail(C, refresh_required)
    end.

fail(C, Reason) ->
    C#{fail => iolist_to_binary(io_lib:format("Arch package check failed (~p)", [Reason]))}.
