%%% Additive immutable Bitcoin object adapter for the ECAI L2 v1 API.
%%% No dynamic discovery or Bitcoin consensus implementation in this module.
-module(ecai_l2_btc_objects).
-export([publish/2, fetch/4, content_id/1, block_hash/1]).
-define(CHUNK, 1152).
-define(MAX_BLOCK, 4000000).
-define(FANOUT, 32).

-spec content_id(binary()) -> binary().
content_id(B) when is_binary(B) ->
    crypto:hash(sha256, <<"ECAI-L2-CONTENT-v1", 0, B/binary>>).

-spec block_hash(binary()) -> binary().
block_hash(<<Header:80/binary, _/binary>>) ->
    list_to_binary(lists:reverse(binary_to_list(
        crypto:hash(sha256, crypto:hash(sha256, Header))))).

%% The caller must advertise Root through a separate authenticated discovery
%% mechanism. The objects remain stored according to ecai_l2's retention policy.
-spec publish(term(), binary()) -> {ok, binary()} | {error, term()}.
publish(Link, Raw) when is_binary(Raw), byte_size(Raw) >= 81,
                         byte_size(Raw) =< ?MAX_BLOCK ->
    safe(fun() ->
        ChunkIds = [put_object(Link, B) || B <- chunks(Raw)],
        PageIds = [put_object(Link, <<"EBP1", (iolist_to_binary(Ids))/binary>>)
                   || Ids <- groups(ChunkIds, ?FANOUT)],
        GroupIds = [put_object(Link, <<"EBG1", (iolist_to_binary(Ids))/binary>>)
                    || Ids <- groups(PageIds, ?FANOUT)],
        Root = <<"EBM1", (byte_size(Raw)):32/big,
                 (block_hash(Raw))/binary, (content_id(Raw))/binary,
                 (iolist_to_binary(GroupIds))/binary>>,
        {ok, put_object(Link, Root)}
    end);
publish(_, _) -> {error, invalid_block_size}.

%% Total timeout in milliseconds, NOT a timeout per chunk. A successful
%% return proves byte integrity and header hash only; submitblock separately.
-spec fetch(term(), binary(), binary(), pos_integer()) ->
    {ok, binary()} | {error, term()}.
fetch(Link, Peer, RootId, Timeout) when is_binary(Peer), byte_size(Peer) =:= 32,
                                       is_binary(RootId), byte_size(RootId) =:= 32,
                                       is_integer(Timeout), Timeout > 0,
                                       Timeout =< 3600000 ->
    safe(fun() ->
        Deadline = erlang:monotonic_time(millisecond) + Timeout,
        Get = fun(Id) -> get(Link, Peer, Id, Deadline) end,
        Root = Get(RootId),
        case Root of
            <<"EBM1", N:32/big, Hash:32/binary, Whole:32/binary, G/binary>>
              when N >= 81, N =< ?MAX_BLOCK ->
                C = ceildiv(N, ?CHUNK), P = ceildiv(C, ?FANOUT),
                GroupIds = ids(G, ceildiv(P, ?FANOUT)),
                PageIds = read_level(Get, GroupIds, P, <<"EBG1">>),
                ChunkIds = read_level(Get, PageIds, C, <<"EBP1">>),
                Raw = iolist_to_binary(read_chunks(Get, ChunkIds, N)),
                require(byte_size(Raw) =:= N, block_length),
                require(content_id(Raw) =:= Whole, block_content_id),
                require(block_hash(Raw) =:= Hash, block_header_hash),
                {ok, Raw};
            _ -> throw({btc_error, malformed_manifest})
        end
    end);
fetch(_, _, _, _) -> {error, invalid_arguments}.

put_object(Link, B) ->
    Expected = content_id(B),
    case ecai_l2:put(Link, B) of
        {ok, Expected} -> Expected;
        Other -> throw({btc_error, {put_failed, Other}})
    end.
get(Link, Peer, Id, Deadline) ->
    Remaining = Deadline - erlang:monotonic_time(millisecond),
    require(Remaining > 0, timeout),
    case ecai_l2:get(Link, Peer, Id, Remaining) of
        {ok, B} when is_binary(B), byte_size(B) =< 1298 ->
            require(content_id(B) =:= Id, object_content_id), B;
        Other -> throw({btc_error, {get_failed, Other}})
    end.

read_level(Get, ParentIds, Total, Magic) ->
    read_level(Get, ParentIds, Total, Magic, []).
read_level(_, [], 0, _, Acc) -> lists:append(lists:reverse(Acc));
read_level(Get, [Id|Rest], N, Magic, Acc) when N > 0 ->
    Count = min(N, ?FANOUT),
    case Get(Id) of
        <<Magic:4/binary, Body/binary>> ->
            read_level(Get, Rest, N-Count, Magic, [ids(Body, Count)|Acc]);
        _ -> throw({btc_error, malformed_index})
    end;
read_level(_, _, _, _, _) -> throw({btc_error, index_count}).

read_chunks(_, [], 0) -> [];
read_chunks(Get, [Id|Rest], N) when N > 0 ->
    Size = min(N, ?CHUNK), B = Get(Id),
    require(byte_size(B) =:= Size, chunk_length),
    [B | read_chunks(Get, Rest, N-Size)];
read_chunks(_, _, _) -> throw({btc_error, chunk_count}).

ids(B, N) ->
    require(byte_size(B) =:= 32*N, invalid_id_count),
    [Id || <<Id:32/binary>> <= B].
ceildiv(N,D) -> (N+D-1) div D.
chunks(<<>>) -> [];
chunks(<<B:?CHUNK/binary, Rest/binary>>) -> [B|chunks(Rest)];
chunks(B) -> [B].
groups([], _) -> [];
groups(L, N) ->
    {A, B} = lists:split(min(N,length(L)), L), [A|groups(B,N)].
require(true, _) -> ok;
require(false, Reason) -> throw({btc_error, Reason}).
safe(F) ->
    try F() catch
        throw:{btc_error, Reason} -> {error, Reason};
        exit:Reason -> {error, {transport_exit, Reason}};
        error:Reason -> {error, {transport_error, Reason}}
    end.
