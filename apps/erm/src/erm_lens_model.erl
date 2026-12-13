%%% Pure, bounded ranking model. insert/3 accepts VERIFIED events only.
-module(erm_lens_model).
-export([new/1, insert/3, prune/2, rank/3, mute/2, follow/2, ids/1, ids/2, targets/2, size/1]).

new(C) ->
    #{
        events => #{},
        limit => erm_lens_config:integer(max_events, C, 4000, 1, 20000),
        byte_limit => erm_lens_config:integer(max_store_bytes, C, 67108864, 262144, 268435456),
        bytes => 0,
        window => erm_lens_config:integer(window_seconds, C, 172800, 1, 604800),
        max_video_seconds => erm_lens_config:integer(max_video_seconds, C, 180, 1, 600),
        interests => [string:lowercase(T) || T <- maps:get(interests, C, [])],
        muted => maps:from_keys(maps:get(muted, C, []), true),
        following => maps:from_keys(maps:get(following, C, []), true)
    }.
size(S) -> map_size(maps:get(events, S)).
mute(Pub, S) -> S#{muted := (maps:get(muted, S))#{Pub => true}}.
follow(Pub, S) -> S#{following := (maps:get(following, S))#{Pub => true}}.
ids(S) -> ids(S, erlang:system_time(second)).
ids(S, Now) ->
    %% Prioritize discoverable shorts when relay engagement budgets are full.
    [maps:get(id, P) || P <- target_posts(S, Now)].
target_posts(S, Now) ->
    Shorts = rank(S, shorts, Now),
    Seen = maps:from_keys([maps:get(id, P) || P <- Shorts], true),
    Shorts ++ [P || P <- rank(S, newest, Now), not maps:is_key(maps:get(id, P), Seen)].
targets(S, Now) ->
    Posts = lists:sublist(target_posts(S, Now), 200),
    #{ids => [maps:get(id, P) || P <- Posts],
        addresses => [A || P <- Posts, A <- [address(maps:get(event, P))], A =/= undefined]}.


insert(E0, Now, S) ->
    E = erm_lens_nostr:event_fields(E0),
    T = maps:get(<<"created_at">>, E),
    K = maps:get(<<"kind">>, E),
    S0 = prune(Now, S),
    case
        T >= Now - maps:get(window, S0) andalso T =< Now + 60 andalso
            lists:member(K, [1, 5, 6, 7, 16, 20, 21, 22, 1111, 34235, 34236])
    of
        false ->
            S0;
        true ->
            Es = (maps:get(events, S0))#{maps:get(<<"id">>, E) => E},
            bound(Es, S0)
    end.

prune(Now, S) ->
    Es = maps:filter(
        fun(_, E) ->
            T = maps:get(<<"created_at">>, E),
            T >= Now - maps:get(window, S) andalso T =< Now + 60
        end,
        maps:get(events, S)
    ),
    S#{events := Es, bytes => store_bytes(Es)}.

bound(Es, S) ->
    Bytes = store_bytes(Es),
    Limit = maps:get(limit, S),
    ByteLimit = maps:get(byte_limit, S, 67108864),
    case map_size(Es) =< Limit andalso Bytes =< ByteLimit of
        true ->
            S#{events := Es, bytes => Bytes};
        false ->
            %% A deterministic byte AND count budget; event-count alone can
            %% still retain hundreds of MiB of signed content/tags.
            Sorted = lists:sort(
                fun({I, A}, {J, B}) ->
                    {-maps:get(<<"created_at">>, A), I} <
                        {-maps:get(<<"created_at">>, B), J}
                end,
                maps:to_list(Es)
            ),
            {Kept, Used} = take_budget(Sorted, Limit, ByteLimit, [], 0),
            S#{events := maps:from_list(Kept), bytes => Used}
    end.

take_budget([], _, _, Acc, Used) ->
    {Acc, Used};
take_budget(_, 0, _, Acc, Used) ->
    {Acc, Used};
take_budget([{_, E} = Pair | Rest], Left, Remaining, Acc, Used) ->
    Size = erlang:external_size(E),
    case Size =< Remaining of
        true -> take_budget(Rest, Left - 1, Remaining - Size, [Pair | Acc], Used + Size);
        false -> take_budget(Rest, Left, Remaining, Acc, Used)
    end.

store_bytes(Es) ->
    maps:fold(fun(_, E, Acc) -> Acc + erlang:external_size(E) end, 0, Es).

rank(S, Mode, Now) ->
    Muted = maps:get(muted, S),
    All0 = latest_addressable(maps:values(maps:get(events, S))),
    %% NIP-09 deletions affect only events by the same signing key.
    Deleted = maps:from_list([
        {{Id, maps:get(<<"pubkey">>, E)}, true}
     || E <- All0,
        maps:get(<<"kind">>, E) =:= 5,
        Id <- erm_lens_nostr:tags(E, <<"e">>)
    ]),
    DeletedAddresses = lists:foldl(fun(E, Acc) ->
        case maps:get(<<"kind">>, E) of
            5 -> lists:foldl(fun(A, D) ->
                Key = {A, maps:get(<<"pubkey">>, E)},
                D#{Key => max(maps:get(Key, D, 0), maps:get(<<"created_at">>, E))}
            end, Acc, erm_lens_nostr:tags(E, <<"a">>));
            _ -> Acc
        end
    end, #{}, All0),
    All = [
        E
     || E <- All0,
        maps:get(<<"created_at">>, E) >= Now - maps:get(window, S),
        maps:get(<<"created_at">>, E) =< Now + 60,
        not maps:is_key(maps:get(<<"pubkey">>, E), Muted),
        not maps:is_key({maps:get(<<"id">>, E), maps:get(<<"pubkey">>, E)}, Deleted),
        not address_deleted(E, DeletedAddresses)
    ],
    Posts = [
        P
     || E <- All,
        {ok, Raw} <- [erm_lens_nostr:post(E)],
        P <- [eligible_media(Raw, S, Mode)], P =/= skip,
        Mode =/= following orelse maps:is_key(maps:get(author, P), maps:get(following, S))
    ],
    ById = maps:from_list([{maps:get(id, P), P} || P <- Posts]),
    Counts = lists:foldl(fun(E, Acc) -> count_event(E, ById, Acc) end, #{}, All),
    Ranked = [personalize(score(P, maps:get(maps:get(id, P), Counts, #{}), Now), S, Mode)
        || P <- Posts],
    Sorted = lists:sort(fun(A, B) -> sort_key(A, Mode) < sort_key(B, Mode) end, Ranked),
    case Mode of shorts -> diversify(Sorted); _ -> Sorted end.

eligible_media(P = #{media_type := video}, S, Mode) ->
    Max = maps:get(max_video_seconds, S, 180),
    Videos = [V || V <- maps:get(videos, P),
        case maps:get(duration, V, undefined) of
            undefined -> Mode =/= shorts orelse maps:get(short_form, P, false);
            N -> is_number(N) andalso N > 0 andalso N =< Max
        end],
    case Videos of [] -> skip; _ -> P#{videos := Videos} end;
eligible_media(_P, _S, shorts) -> skip;
eligible_media(P, _S, _) -> P.

personalize(P, S, shorts) ->
    Matches = length([T || T <- maps:get(hashtags, P, []),
        lists:member(T, maps:get(interests, S, []))]),
    Boost = 1.0 + 0.35 * min(3, Matches),
    Follow = case maps:is_key(maps:get(author, P), maps:get(following, S)) of
        true -> 1.15;
        false -> 1.0
    end,
    P#{score := maps:get(score, P) * Boost * Follow};
personalize(P, _, _) -> P.

%% Stable round-robin by author prevents one prolific account filling a page.
%% Each author's entries keep their score order; no randomness or hidden state.
diversify(Posts) ->
    {Order, Groups} = lists:foldl(fun(P, {O, G}) ->
        A = maps:get(author, P),
        case maps:find(A, G) of
            error -> {[A | O], G#{A => [P]}};
            {ok, L} -> {O, G#{A := [P | L]}}
        end
    end, {[], #{}}, Posts),
    round_robin([lists:reverse(maps:get(A, Groups)) || A <- lists:reverse(Order)], []).
round_robin([], Acc) -> lists:reverse(Acc);
round_robin(Groups, Acc) ->
    {Rest, Next} = lists:foldl(fun([P | Ps], {G, A}) ->
        {case Ps of [] -> G; _ -> [Ps | G] end, [P | A]}
    end, {[], Acc}, Groups),
    round_robin(lists:reverse(Rest), Next).

%% NIP-01 addressable replacement: newest timestamp, then lowest event id.
%% Select the latest before applying deletions; deleting it cannot resurrect
%% an older revision from the same address.
latest_addressable(Events) ->
    {Regular, Addressed} = lists:foldl(fun(E, {R, A}) ->
        case address(E) of
            undefined -> {[E | R], A};
            Key ->
                Best = case maps:find(Key, A) of
                    error -> E;
                    {ok, Old} ->
                        case {-maps:get(<<"created_at">>, E), maps:get(<<"id">>, E)} <
                            {-maps:get(<<"created_at">>, Old), maps:get(<<"id">>, Old)} of
                            true -> E;
                            false -> Old
                        end
                end,
                {R, A#{Key => Best}}
        end
    end, {[], #{}}, Events),
    Regular ++ maps:values(Addressed).
address(#{<<"kind">> := K} = E) when K =:= 34235; K =:= 34236 ->
    D = case erm_lens_nostr:tags(E, <<"d">>) of [First | _] -> First; [] -> <<>> end,
    iolist_to_binary([integer_to_binary(K), ":", maps:get(<<"pubkey">>, E), ":", D]);
address(_) -> undefined.
address_deleted(E, Deleted) ->
    case address(E) of
        undefined -> false;
        A -> case maps:find({A, maps:get(<<"pubkey">>, E)}, Deleted) of
            {ok, At} -> maps:get(<<"created_at">>, E) =< At;
            error -> false
        end
    end.

count_event(E, Posts, Acc) ->
    case interaction(E) of
        none ->
            Acc;
        {Type, Target} ->
            case maps:get(Target, Posts, undefined) of
                undefined ->
                    Acc;
                P ->
                    Actor = maps:get(<<"pubkey">>, E),
                    Author = maps:get(author, P),
                    Kind = maps:get(<<"kind">>, maps:get(event, P)),
                    EventKind = maps:get(<<"kind">>, E),
                    AuthorTag =
                        case EventKind of
                            1111 -> <<"P">>;
                            _ -> <<"p">>
                        end,
                    RefAuthor = erm_lens_nostr:last_tag(E, AuthorTag),
                    RefKind = erm_lens_nostr:last_tag(E, <<"K">>),
                    RepostKind = erm_lens_nostr:last_tag(E, <<"k">>),
                    Valid =
                        Actor =/= Author andalso
                            (RefAuthor =:= undefined orelse RefAuthor =:= Author) andalso
                            (maps:get(<<"kind">>, E) =/= 1111 orelse
                                RefKind =:= integer_to_binary(Kind)) andalso
                            (EventKind =/= 6 orelse Kind =:= 1) andalso
                            (EventKind =/= 16 orelse RepostKind =:= integer_to_binary(Kind)),
                    case Valid of
                        false ->
                            Acc;
                        true ->
                            PerPost = maps:get(Target, Acc, #{}),
                            Acc#{Target => PerPost#{{Type, Actor} => true}}
                    end
            end
    end.
interaction(E = #{<<"kind">> := 7, <<"content">> := Content}) when
    Content =:= <<"+">>; Content =:= <<>>
->
    {likes, erm_lens_nostr:last_tag(E, <<"e">>)};
interaction(E = #{<<"kind">> := K}) when K =:= 6; K =:= 16 ->
    {reposts, erm_lens_nostr:last_tag(E, <<"e">>)};
interaction(E = #{<<"kind">> := 1111}) ->
    {comments, erm_lens_nostr:last_tag(E, <<"E">>)};
interaction(E = #{<<"kind">> := 1}) ->
    case [Id || [<<"e">>, Id, _, <<"root">> | _] <- maps:get(<<"tags">>, E)] of
        [Id | _] ->
            {comments, Id};
        [] ->
            case erm_lens_nostr:tags(E, <<"e">>) of
                [Id] -> {comments, Id};
                _ -> none
            end
    end;
interaction(_) ->
    none.
score(P, Actors, Now) ->
    L = length([ok || {likes, _} <- maps:keys(Actors)]),
    C = length([ok || {comments, _} <- maps:keys(Actors)]),
    R = length([ok || {reposts, _} <- maps:keys(Actors)]),
    Hours = max(0, Now - maps:get(created_at, P)) / 3600,
    Score = (1.0 + math:log(1 + L + 3 * C + 2 * R)) / math:pow(Hours + 2, 1.3),
    P#{likes => L, comments => C, reposts => R, score => Score}.
sort_key(P, Mode) when Mode =:= popular; Mode =:= shorts -> {-maps:get(score, P), -maps:get(created_at, P), maps:get(id, P)};
sort_key(P, _) -> {-maps:get(created_at, P), maps:get(id, P)}.
