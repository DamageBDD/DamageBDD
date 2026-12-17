%% Relay OK frames are transport observations only. No retransmission, event
%% bodies, client ids or durable state. Each connection owns its own tracker.
-module(damage_nwc_reply_observations).
-export([sent/4, ack/4, summary/2]).

-define(LIMIT, 64).
-define(TIMEOUT_MS, 30000).

sent(Tracker, Id, ok, Now) when is_binary(Id), byte_size(Id) =:= 64 ->
    T = inc(queued, expire(Tracker, Now)),
    Pending = maps:get(waiting, T, #{}),
    case map_size(Pending) < ?LIMIT andalso not maps:is_key(Id, Pending) of
        true -> T#{waiting => Pending#{Id => Now + ?TIMEOUT_MS}};
        false -> inc(unconfirmed, T)
    end;
sent(Tracker, _, ok, Now) ->
    inc(unconfirmed, inc(queued, expire(Tracker, Now)));
sent(Tracker, _, _, Now) ->
    inc(send_failed, expire(Tracker, Now)).

ack(Tracker, Id, Accepted, Now) when is_boolean(Accepted) ->
    T = expire(Tracker, Now),
    case maps:take(Id, maps:get(waiting, T, #{})) of
        error -> T;
        {_, Rest} ->
            Key = case Accepted of true -> accepted; false -> rejected end,
            inc(Key, T#{waiting => Rest})
    end.

summary(Tracker, Now) ->
    T = expire(Tracker, Now),
    Counts = maps:from_list([{K, maps:get(K, T, 0)}
        || K <- [queued, accepted, rejected, unconfirmed, send_failed]]),
    Counts#{pending => map_size(maps:get(waiting, T, #{}))}.

expire(#{waiting := Pending} = T, Now) ->
    Live = maps:filter(fun(_, Until) -> Until > Now end, Pending),
    T#{waiting => Live, unconfirmed => maps:get(unconfirmed, T, 0) + map_size(Pending) - map_size(Live)};
expire(T, _) -> T.

inc(Key, T) -> T#{Key => maps:get(Key, T, 0) + 1}.
