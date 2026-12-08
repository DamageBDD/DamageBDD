%% Deliberately scoped ntfy wire protocol; no arbitrary JSON atoms.
-module(damage_ntfy_protocol).
-license("Apache-2.0").
-export([valid_topic/1, topics/2, message/3, priority/1, since/2,
    options/3, select/6, matches/2, control/2, frame/2, content_type/1, id/0]).

valid_topic(T) when is_binary(T), byte_size(T) >= 1, byte_size(T) =< 64 ->
    re:run(T, <<"^[-_A-Za-z0-9]+$">>, [{capture,none}]) =:= match
        andalso not lists:member(T,[<<"v1">>,<<"docs">>,<<"file">>,<<"app">>]);
valid_topic(_) -> false.

topics(B, Max) when is_binary(B), byte_size(B) =< 4160 ->
    Ts = lists:usort(binary:split(B, <<",">>, [global])),
    case length(Ts) =< Max andalso lists:all(fun valid_topic/1,Ts) of
        true -> {ok,Ts}; false -> {error,invalid_topic}
    end;
topics(_,_) -> {error,invalid_topic}.

message(Topic, Input, C) when is_map(Input) ->
    try
        true = valid_topic(Topic),
        M = maps:from_list([{key(K),V} || {K,V} <- maps:to_list(Input)]),
        true = map_size(M) =:= map_size(Input),
        Allowed = [<<"topic">>,<<"message">>,<<"title">>,<<"priority">>,<<"tags">>,
            <<"click">>,<<"icon">>,<<"actions">>,<<"attach">>,<<"markdown">>,<<"cache">>],
        true = lists:all(fun(K) -> lists:member(K,Allowed) end,maps:keys(M)),
        true = maps:get(<<"topic">>,M,Topic) =:= Topic,
        Body0 = text(maps:get(<<"message">>,M,<<"triggered">>),maps:get(max_message_bytes,C)),
        Body = case Body0 of <<>> -> <<"triggered">>; _ -> Body0 end,
        P = priority(maps:get(<<"priority">>,M,3)), true = is_integer(P),
        Base = #{event => <<"message">>, topic => Topic, message => Body, priority => P},
        M1 = optional_text(<<"title">>,title,256,M,Base),
        M2 = optional_url(<<"click">>,click,M,M1),
        M3 = optional_url(<<"icon">>,icon,M,M2),
        Tags = tags(maps:get(<<"tags">>,M,[])),
        M4 = case Tags of [] -> M3; _ -> M3#{tags => Tags} end,
        Actions = actions(maps:get(<<"actions">>,M,[])),
        M5 = case Actions of [] -> M4; _ -> M4#{actions => Actions} end,
        M6 = case maps:get(<<"attach">>,M,undefined) of
            undefined -> M5;
            U -> M5#{attachment => #{url => url(U), name => <<"attachment">>}}
        end,
        M7 = case boolean(maps:get(<<"markdown">>,M,false)) of
            true -> M6#{content_type => <<"text/markdown">>}; false -> M6
        end,
        Cache = boolean(maps:get(<<"cache">>,M,true)),
        true = byte_size(iolist_to_binary(jsx:encode(M7))) =< 16384,
        {ok,M7,Cache}
    catch _:_ -> {error,invalid_message_or_unsupported_option} end;
message(_,_,_) -> {error,invalid_message}.

key(K) when is_binary(K) -> K;
key(K) when is_atom(K) -> atom_to_binary(K,utf8).
text(B,Max) when is_binary(B), byte_size(B) =< Max ->
    B = unicode:characters_to_binary(B,utf8,utf8), B.
url(B) ->
    U = text(B,2048),
    #{scheme := S,host := H} = Parsed = uri_string:parse(U),
    true = (S =:= <<"https">> orelse S =:= <<"http">>) andalso byte_size(H) > 0,
    false = maps:is_key(userinfo,Parsed),
    false = lists:any(fun(C) -> C < 32 orelse C =:= 127 end,binary_to_list(U)), U.
optional_text(K,Out,Max,M,Acc) ->
    case maps:get(K,M,undefined) of undefined -> Acc; V -> Acc#{Out => text(V,Max)} end.
optional_url(K,Out,M,Acc) ->
    case maps:get(K,M,undefined) of undefined -> Acc; <<>> -> Acc; V -> Acc#{Out => url(V)} end.

tags(B) when is_binary(B) -> tags([string:trim(X) || X <- binary:split(B,<<",">>,[global]), X =/= <<>>]);
tags(L) when is_list(L), length(L) =< 16 ->
    [begin T = text(X,64), true = byte_size(T) > 0, T end || X <- L].
actions(L) when is_list(L), length(L) =< 3 -> [action(A) || A <- L].
action(A0) when is_map(A0) ->
    A = maps:from_list([{key(K),V} || {K,V} <- maps:to_list(A0)]),
    true = map_size(A) =:= map_size(A0),
    true = lists:all(fun(K) -> lists:member(K,[<<"action">>,<<"label">>,<<"url">>,<<"clear">>]) end,maps:keys(A)),
    <<"view">> = maps:get(<<"action">>,A),
    Label = text(maps:get(<<"label">>,A),80), true = byte_size(Label) > 0,
    #{id => binary:part(id(),0,10), action => <<"view">>, label => Label,
      url => url(maps:get(<<"url">>,A)), clear => boolean(maps:get(<<"clear">>,A,false))}.

boolean(true) -> true;
boolean(false) -> false;
boolean(<<"true">>) -> true;
boolean(<<"false">>) -> false;
boolean(<<"yes">>) -> true;
boolean(<<"no">>) -> false;
boolean(<<"1">>) -> true;
boolean(<<"0">>) -> false.

priority(N) when is_integer(N), N >= 1, N =< 5 -> N;
priority(<<"min">>) -> 1;
priority(<<"low">>) -> 2;
priority(<<"default">>) -> 3;
priority(<<"high">>) -> 4;
priority(<<"max">>) -> 5;
priority(<<"urgent">>) -> 5;
priority(<<N>>) when N >= $1, N =< $5 -> N - $0;
priority(_) -> invalid.

since(<<"none">>,_) -> {ok,none};
since(<<"all">>,_) -> {ok,all};
since(<<"latest">>,_) -> {ok,latest};
since(B,Now) when is_binary(B), byte_size(B) > 0, byte_size(B) =< 64 ->
    case re:run(B,<<"^([0-9]{1,9})(s|m|h|d)$">>,[{capture,[1,2],binary}]) of
        {match,[N,U]} ->
            S = binary_to_integer(N) * unit(U),
            case S =< 2678400 of true -> {ok,{time,Now-S}}; false -> {error,invalid_since} end;
        nomatch ->
            case re:run(B,<<"^[0-9]{1,11}$">>,[{capture,none}]) of
                match -> {ok,{time,binary_to_integer(B)}};
                nomatch ->
                    case re:run(B,<<"^[-_A-Za-z0-9]{12}$">>,[{capture,none}]) of
                        match -> {ok,{id,B}}; nomatch -> {error,invalid_since}
                    end
            end
    end;
since(_,_) -> {error,invalid_since}.
unit(<<"s">>) -> 1;
unit(<<"m">>) -> 60;
unit(<<"h">>) -> 3600;
unit(<<"d">>) -> 86400.

options(Q,LastID,Now) when is_map(Q) ->
    try
        Allowed = [<<"poll">>,<<"since">>,<<"priority">>,<<"tags">>,<<"id">>,<<"title">>,<<"message">>],
        true = lists:all(fun(K) -> lists:member(K,Allowed) end,maps:keys(Q)),
        Poll = boolean(maps:get(<<"poll">>,Q,false)),
        Default = case {LastID,Poll} of
            {undefined,true} -> <<"all">>; {undefined,false} -> <<"none">>; {ID,_} -> ID
        end,
        {ok,Since} = since(maps:get(<<"since">>,Q,Default),Now),
        Priorities = case maps:get(<<"priority">>,Q,undefined) of
            undefined -> [];
            B -> [priority(string:trim(P)) || P <- binary:split(B,<<",">>,[global])]
        end,
        true = lists:all(fun is_integer/1,Priorities),
        Filter0 = #{priorities => Priorities, tags => tags(maps:get(<<"tags">>,Q,[]))},
        Filter = lists:foldl(fun(K,Acc) ->
            case maps:get(K,Q,undefined) of undefined -> Acc; V -> Acc#{K => text(V,4096)} end
        end,Filter0,[<<"id">>,<<"title">>,<<"message">>]),
        {ok,#{poll => Poll,since => Since,filter => Filter}}
    catch _:_ -> {error,invalid_subscription_options} end.

%% Rows are monotonically sequenced locally. ID cursors are exclusive; times inclusive.
%% Unknown/evicted IDs replay the retained window, allowing clients to deduplicate.
select(Rows,Topics,Since,Filter,Now,Retention) ->
    Kept = [{N,E} || {N,E} <- Rows,
        lists:member(maps:get(topic,E),Topics), maps:get(time,E) > Now-Retention],
    Selected = case Since of
        none -> [];
        all -> Kept;
        latest -> lists:keysort(1,maps:values(lists:foldl(fun({_,E}=R,A) ->
            A#{maps:get(topic,E) => R}
        end,#{},Kept)));
        {time,T} -> [{N,E} || {N,E} <- Kept, maps:get(time,E) >= T];
        {id,ID} ->
            Cursor = case [N || {N,E} <- Kept, maps:get(id,E) =:= ID] of
                [N0] -> N0; [] -> -1
            end,
            [{N,E} || {N,E} <- Kept, N > Cursor]
    end,
    [E || {_,E} <- Selected, matches(E,Filter)].

matches(E,F) ->
    Ps = maps:get(priorities,F,[]),
    (Ps =:= [] orelse lists:member(maps:get(priority,E,3),Ps)) andalso
    lists:all(fun(T) -> lists:member(T,maps:get(tags,E,[])) end,maps:get(tags,F,[])) andalso
    lists:all(fun({K,A}) ->
        case maps:get(K,F,undefined) of undefined -> true; V -> V =:= maps:get(A,E,<<>>) end
    end,[{<<"id">>,id},{<<"title">>,title},{<<"message">>,message}]).

id() ->
    Alphabet = <<"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789">>,
    << <<(binary:at(Alphabet,N rem 62))>> || <<N>> <= crypto:strong_rand_bytes(12) >>.
control(Event,Topics) ->
    #{id => id(),time => erlang:system_time(second),event => Event,
      topic => iolist_to_binary(lists:join(<<",">>,Topics))}.
frame(json,E) -> [jsx:encode(E),<<"\n">>];
frame(ws,E) -> {text,jsx:encode(E)};
frame(sse,#{event := <<"message">>,id := ID}=E) ->
    [<<"id: ">>,ID,<<"\ndata: ">>,jsx:encode(E),<<"\n\n">>];
frame(sse,#{event := Kind}=E) ->
    [<<"event: ">>,Kind,<<"\ndata: ">>,jsx:encode(E),<<"\n\n">>];
frame(raw,#{event := <<"message">>,message := M}) ->
    [binary:replace(binary:replace(M,<<"\r">>,<<" ">>,[global]),<<"\n">>,<<" ">>,[global]),<<"\n">>];
frame(raw,_) -> <<"\n">>.
content_type(json) -> <<"application/x-ndjson; charset=utf-8">>;
content_type(sse) -> <<"text/event-stream; charset=utf-8">>;
content_type(raw) -> <<"text/plain; charset=utf-8">>.
