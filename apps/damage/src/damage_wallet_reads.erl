%% Run independent, read-only wallet probes against one deadline. Missing
%% keys signal failed or unfinished reads. Do not retry or queue mutations.
-module(damage_wallet_reads).
-export([run/2]).

-spec run(#{atom() => fun(() -> term())}, non_neg_integer()) -> map().
run(Reads, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    Pending = maps:fold(fun(Name, Read, Acc) ->
        {Pid, Ref} = spawn_monitor(fun() ->
            Value = try Read() catch _:_ -> unavailable end,
            exit({source, Value})
        end),
        Acc#{Ref => {Pid, Name}}
    end, #{}, Reads),
    collect(Pending, Deadline, #{}).

collect(Pending, _, Results) when map_size(Pending) =:= 0 ->
    Results;
collect(Pending, Deadline, Results) ->
    receive
        {'DOWN', Ref, process, Pid, Reason} when is_map_key(Ref, Pending) ->
            {{Pid, Name}, Rest} = maps:take(Ref, Pending),
            Next = case Reason of
                {source, Value} when Value =/= unavailable -> Results#{Name => Value};
                _ -> Results
            end,
            collect(Rest, Deadline, Next)
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        maps:foreach(fun(Ref, {Pid, _}) ->
            erlang:demonitor(Ref, [flush]),
            exit(Pid, kill)
        end, Pending),
        Results
    end.
