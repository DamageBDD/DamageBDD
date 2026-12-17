%% Host-local ECAI graph. Never publish an operator's installed package list.
-module(ecai_pkg_index).
-export([build/1, relations/2, providers/2, dependents/2, affected/2]).

build(Packages) ->
    Providers = maps:fold(fun(Name, #{provides := Provides}, Acc) ->
        lists:foldl(fun(P, A) -> add(capability(P), Name, A) end, Acc, Provides)
    end, #{}, Packages),
    Out = maps:map(fun(Name, #{version := V, depends := Requires, provides := Gives}) ->
        [relation(Name, V, requires, D) || D <- Requires] ++
        [relation(Name, V, provides, P) || P <- Gives]
    end, Packages),
    In = maps:fold(fun(Name, Relations, Acc) ->
        lists:foldl(fun
            (#{predicate := requires, object := {arch_capability, Cap}}, A) ->
                %% Conservative impact analysis. libalpm decides version satisfaction.
                lists:foldl(fun(Target, M) -> add(Target, Name, M) end,
                    A, [Cap | maps:get(Cap, Providers, [])]);
            (_, A) -> A
        end, Acc, Relations)
    end, #{}, Out),
    #{out => Out, providers => Providers, in => maps:map(fun(_, Ns) -> lists:usort(Ns) end, In)}.

relation(Name, Version, Predicate, Spec) ->
    {ok, R} = ecai_relation:new({arch_package, Name, Version}, Predicate,
        {arch_capability, capability(Spec)}, #{spec => Spec}),
    R.

capability(Spec) ->
    [Name | _] = binary:split(Spec, [<<"=">>, <<"<">>, <<">">>]),
    true = Name =/= <<>>,
    Name.

add(Key, Value, Map) ->
    maps:update_with(Key, fun(L) -> [Value | L] end, [Value], Map).

relations(#{out := Out}, Name) -> maps:get(Name, Out, []).
%% Installed candidates include the package with this exact name, if any.
%% A name alone does not establish that a version constraint is satisfied.
providers(#{out := Out, providers := Providers}, Cap) ->
    Direct = case maps:is_key(Cap, Out) of true -> [Cap]; false -> [] end,
    lists:usort(Direct ++ maps:get(Cap, Providers, [])).

dependents(#{in := In}, Name) -> maps:get(Name, In, []).

affected(Index, Names) -> walk(Index, Names, #{}).

walk(_, [], Seen) -> lists:sort(maps:keys(Seen));
walk(Index, [Name | Rest], Seen) ->
    case maps:is_key(Name, Seen) of
        true -> walk(Index, Rest, Seen);
        false -> walk(Index, dependents(Index, Name) ++ Rest, Seen#{Name => true})
    end.
