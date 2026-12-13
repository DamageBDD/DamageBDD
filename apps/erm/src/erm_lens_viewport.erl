%%% Pure viewport/feed policy; native GTK reports measured visible fractions.
-module(erm_lens_viewport).
-export([select/3, preload/3, merge/3, playing/4]).

%% Keep the current card across small layout changes, but never retain a card
%% that has left the viewport. Order breaks ties deterministically.
select(Order, Views, Current) ->
    Candidates = [{fraction(Id, Views), Id} || Id <- Order,
                  fraction(Id, Views) >= 0.30],
    case Candidates of
        [] -> undefined;
        _ ->
            {BestFraction, Best} = lists:foldl(
                fun({F, _} = Candidate, {SoFar, _}) when F > SoFar -> Candidate;
                   (_, Acc) -> Acc
                end, hd(Candidates), tl(Candidates)),
            CurrentFraction = fraction(Current, Views),
            case lists:member(Current, Order) andalso CurrentFraction >= 0.30
                    andalso BestFraction < CurrentFraction + 0.08 of
                true -> Current;
                false -> Best
            end
    end.

fraction(Id, Views) ->
    case maps:get(Id, Views, #{}) of
        #{mapped := true, fraction := F} when is_number(F), F >= 0, F =< 1 -> F;
        _ -> 0.0
    end.

preload(Order, Current, Ahead) when is_integer(Ahead), Ahead >= 0 ->
    case lists:dropwhile(fun(Id) -> Id =/= Current end, Order) of
        [] -> [];
        Remaining -> lists:sublist(Remaining, min(5, Ahead) + 1)
    end.

%% Keep cards already presented in their exact order; fresh ranking affects
%% only unseen items. Removed/expired events disappear on explicit Refresh.
merge(Old, Fresh, Limit) ->
    Seen = maps:from_list([{maps:get(id, P), true} || P <- Old]),
    lists:sublist(Old ++ [P || P <- Fresh, not maps:is_key(maps:get(id, P), Seen)], Limit).

playing(Id, Active, Ready, Allowed) ->
    Id =/= undefined andalso Id =:= Active andalso Ready andalso Allowed.
