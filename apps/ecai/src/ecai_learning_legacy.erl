%% Read-only migration of the local, trusted ecai_learning_store DETS set.
%% A writable open can run DETS repair, replace the source and exhaust the
%% same 2 GiB allocator when creating the repair table. Read the v9 directory
%% directly instead. Never use a heuristic scan to select keys for import.
-module(ecai_learning_legacy).
-export([fold/3]).

-include_lib("kernel/include/file.hrl").

-define(DATA, 1336).
-define(ACTIVE, 16#12345678).
-define(FREE, 61591023).
-record(header, {m, n, slots, rows, hist, closed, limit}).
-record(scan, {acc, rows = 0, hist = #{}, counter = 0, events = 0,
               max_event = 0, max_revision = 0, seen}).

%% The callback may have written staged rows before a later check fails.
%% The caller must discard those writes on ANY failure and exclude writers.
-spec fold(file:filename_all(), fun(({term(), term()}, A) -> A), A) ->
    {ok, A, #{rows := non_neg_integer(), event_seq := non_neg_integer(),
              closed := boolean()}} | {error, term()}.
fold(Path, Fun, Acc) ->
    try
        Identity = identity(Path),
        F = value(file:open(Path, [read, raw, binary])),
        try
            {Size, _, _, _, _} = Identity,
            Raw = read(F, 0, 188),
            H = header(F, Raw, Size),
            %% A bitmap costs one bit per possible event number. Ordering of
            %% events in the hash table has no relation to their sequence.
            Seen = atomics:new(1 + H#header.rows div 64, [{signed, false}]),
            State = #scan{acc = Acc, seen = Seen},
            Result = parts(read(F, 312, 1024), 0, F, H, Fun, State),
            validate(Result, H),
            case H#header.closed of
                false -> audit_dirty(F, H);
                true -> ok
            end,
            check(Identity =:= identity(Path) andalso Raw =:= read(F, 0, 188),
                  legacy_changed),
            {ok, Result#scan.acc, #{rows => Result#scan.rows, closed => H#header.closed,
                                    event_seq => Result#scan.counter}}
        after
            file:close(F)
        end
    catch
        throw:{?MODULE, Reason} -> {error, Reason}
    end.

fail(Reason) -> throw({?MODULE, Reason}).
check(true, _) -> ok;
check(false, Reason) -> fail(Reason).
value({ok, Value}) -> Value;
value({error, Reason}) -> fail({legacy_io, Reason}).

identity(Path) ->
    case value(file:read_link_info(Path, [{time, posix}])) of
        #file_info{type = regular, size = S, major_device = D, inode = I, mtime = M, ctime = C}
          when S >= ?DATA + 4096, S =< (1 bsl 31) ->
            {S, D, I, M, C};
        _ -> fail(invalid_legacy_file)
    end.

read(F, Pos, N) ->
    case file:pread(F, Pos, N) of
        {ok, Bin} when byte_size(Bin) =:= N -> Bin;
        {error, Reason} -> fail({legacy_io, Reason});
        _ -> fail({legacy_short_read, Pos, N})
    end.

%% DETS v9 with set, key position 1, phash2, header checksum and allocation
%% counters. The dirty flag and free list pointers lie outside the checksum.
header(F, <<Free:32, 16#abcdef:32, Closed:32, Body:156/binary,
            Digest:16/binary, Base:32>>, Size) when Closed =:= 0; Closed =:= 1 ->
    check(erlang:md5(Body) =:= Digest, legacy_header_checksum),
    check(Free >= ?DATA + 4096 andalso Free =< Size andalso Base =< Free,
          invalid_legacy_data_end),
    %% mark_dirty truncates the free list. A VM can also terminate between
    %% setting the dirty flag and truncating, leaving an intact trailer.
    case Closed =:= 0 andalso Free =:= Size of
        true -> ok;
        false ->
            check(Free + 16 =< Size andalso
                  read(F, Size - 16, 16) =:= <<12:32, ?FREE:32, 12345:32, (Size-Base):32>>,
                  invalid_legacy_trailer)
    end,
    case Body of
        <<1:32, 9:32, M:32, Slots:32, 1:32, Rows:32, Rows:32,
          Min:32, Max:32, 1:32, N:32, Counts/binary>> ->
            check(M >= 256 andalso (M band (M - 1)) =:= 0 andalso
                  N rem 256 =:= 0 andalso N < M andalso Slots =:= M + N andalso
                  Min >= 256 andalso Min =< M andalso Slots =< Max andalso
                  Max =< 33554432 andalso Rows =< Free div 8, invalid_legacy_geometry),
            Histogram = maps:from_list([{P, C} || {P, C} <- lists:zip(
                lists:seq(4, 31), [X || <<X:32>> <= Counts]), C > 0]),
            #header{m = M, n = N, slots = Slots, rows = Rows, hist = Histogram,
                    closed = Closed =:= 1, limit = Free};
        _ -> fail(unsupported_legacy_dets_layout)
    end;
header(_, _, _) -> fail(invalid_legacy_header).

%% 256 part pointers. Each part contains 512 pointers to 256-slot segments.
%% Reject hidden extensions to the index after an interrupted table growth.
parts(Rest, I, _, #header{slots = I}, _, S) ->
    check(Rest =:= <<0:(byte_size(Rest))/unit:8>>, extra_legacy_parts),
    S;
parts(<<P:32, Tail/binary>>, I, F, H, Fun, S) ->
    Part = index_block(F, P, H),
    {Next, S1} = segments(Part, I, F, H, Fun, S),
    parts(Tail, Next, F, H, Fun, S1).

segments(Rest, I, _, #header{slots = I}, _, S) ->
    check(Rest =:= <<0:(byte_size(Rest))/unit:8>>, extra_legacy_segments),
    {I, S};
segments(<<>>, I, _, _, _, S) -> {I, S};
segments(<<P:32, Tail/binary>>, I, F, H, Fun, S) ->
    Segment = index_block(F, P, H),
    S1 = slots(Segment, I, F, H, Fun, S),
    segments(Tail, I + 256, F, H, Fun, S1).

index_block(F, P, H) ->
    check(P >= ?DATA andalso (P - ?DATA) rem 2048 =:= 0 andalso P + 2048 =< H#header.limit,
          {invalid_legacy_index, P}),
    read(F, P, 2048).

slots(<<>>, _, _, _, _, S) -> S;
slots(<<0:64, Rest/binary>>, I, F, H, Fun, S) ->
    slots(Rest, I + 1, F, H, Fun, S);
slots(<<Len:32, P:32, Rest/binary>>, I, F, H, Fun, S) ->
    Log = power(Len, 4),
    Hist = maps:update_with(Log, fun(C) -> C + 1 end, 1, S#scan.hist),
    check(P >= ?DATA andalso (P - ?DATA) rem 16 =:= 0 andalso
          Len >= 16 andalso P + Len =< H#header.limit andalso
          maps:get(Log, Hist) =< maps:get(Log, H#header.hist, 0),
          {invalid_legacy_bucket, I}),
    case read(F, P, Len) of
        <<Len:32, ?ACTIVE:32, Data/binary>> ->
            S1 = rows(Data, I, H, Fun, S#scan{hist = Hist}, #{}),
            slots(Rest, I + 1, F, H, Fun, S1);
        _ -> fail({bad_legacy_bucket_marker, I})
    end.

power(Length, P) when Length =< (1 bsl P) -> P;
power(Length, P) -> power(Length, P + 1).

rows(<<>>, _, _, _, S, _) -> S;
rows(<<Len:32, Rest/binary>>, I, H, Fun, S, Keys) when Len > 4, Len - 4 =< byte_size(Rest) ->
    <<Bytes:(Len-4)/binary, Tail/binary>> = Rest,
    Row = {Key, _} = decode(Bytes, I),
    Hash = erlang:phash2(Key),
    Base = Hash band (H#header.m - 1),
    Slot = case Base < H#header.n of
        true -> Hash band (2 * H#header.m - 1);
        false -> Base
    end,
    %% Equal keys must hash to the same slot. Retain keys for only one bucket.
    check(Slot =:= I andalso not maps:is_key(Key, Keys), {invalid_legacy_key, I}),
    check(S#scan.rows < H#header.rows, legacy_row_count),
    S1 = history(Row, H#header.rows, S),
    A = Fun(Row, S#scan.acc),
    rows(Tail, I, H, Fun, S1#scan{acc = A, rows = S#scan.rows + 1}, Keys#{Key => true});
rows(_, I, _, _, _, _) -> fail({bad_legacy_framing, I}).

%% Like DETS itself this requires a trusted local file. Valid persisted module
%% atoms need not exist in the newly booted VM. Do not include values in errors.
decode(Bin, I) ->
    try binary_to_term(Bin, [used]) of
        {Row = {_, _}, Used} when Used =:= byte_size(Bin) -> Row;
        _ -> fail({bad_legacy_row, I})
    catch error:badarg -> fail({bad_legacy_row, I}) end.

history({{meta, event_seq}, N}, Rows, S) ->
    check(is_integer(N) andalso N >= 0 andalso N =< Rows, invalid_legacy_event_counter),
    S#scan{counter = N};
history({{event, Type, Id, N}, V}, Rows, S) ->
    check(is_integer(N) andalso N > 0 andalso N =< Rows, invalid_legacy_event_sequence),
    case V of
        #{seq := Other} when Other =/= N -> fail(legacy_event_mismatch);
        #{type := Other} when Other =/= Type -> fail(legacy_event_mismatch);
        #{id := Other} when Other =/= Id -> fail(legacy_event_mismatch);
        _ -> ok
    end,
    Index = (N div 64) + 1,
    Bit = 1 bsl (N rem 64),
    Word = atomics:get(S#scan.seen, Index),
    check(Word band Bit =:= 0, duplicate_legacy_event),
    ok = atomics:put(S#scan.seen, Index, Word bor Bit),
    S#scan{events = S#scan.events + 1, max_event = max(N, S#scan.max_event)};
history({{repair, _, _}, #{persist_seq := N}}, _, S) -> revision(N, S);
history({{log_incident, _}, #{persist_seq := N}}, _, S) -> revision(N, S);
history(_, _, S) -> S.

revision(N, S) ->
    check(is_integer(N) andalso N >= 0, invalid_legacy_revision),
    S#scan{max_revision = max(N, S#scan.max_revision)}.

validate(S, H) ->
    check(S#scan.rows =:= H#header.rows, legacy_row_count),
    check(S#scan.hist =:= H#header.hist, legacy_bucket_inventory),
    check(S#scan.counter =:= S#scan.max_event andalso S#scan.counter =:= S#scan.events
          andalso S#scan.max_revision =< S#scan.counter, legacy_history_inconsistent).

%% Dirty DETS has no trustworthy free list. Independently count physical live
%% buckets. Only aligned, ETF-framed markers outside previously counted buddy
%% blocks qualify. Marker bytes inside a graph or an embedded binary are data.
%% A discrepancy is a reason to stop, never to guess which row is newer.
audit_dirty(F, H) ->
    Expected = lists:sum(maps:values(H#header.hist)),
    Marker = binary:compile_pattern([<<?ACTIVE:32>>, <<?FREE:32>>]),
    Count = inventory(F, ?DATA, H#header.limit, Marker, ?DATA, 0),
    check(Count =:= Expected, ambiguous_legacy_inventory).

inventory(_, P, End, _, _, N) when P >= End -> N;
inventory(F, P, End, Marker, Skip, N) ->
    %% Starts are 16-byte aligned so the first 13 bytes always fit in the
    %% same 1 MiB window. DETS may leave padding off the very last block.
    Bin = read(F, P, min(1048576, End - P)),
    Matches = binary:matches(Bin, Marker),
    {Next, Total} = lists:foldl(fun
        ({Offset, 4}, {From, C}) when Offset rem 16 =:= 4, P + Offset - 4 >= From ->
            Start = Offset - 4,
            case Bin of
                <<_:Start/binary, Size:32, Status:32, Obj:32, 131, _/binary>>
                  when Size >= 16, P + Start + Size =< End, Obj > 4, Obj =< Size - 8 ->
                    %% A freed bucket retains its previous object bytes.
                    %% Skip that body too, without counting it as live.
                    case Status of
                        ?ACTIVE -> {P + Start + (1 bsl power(Size, 4)), C + 1};
                        ?FREE -> {P + Start + Size, C}
                    end;
                _ -> {From, C}
            end;
        (_, A) -> A
    end, {Skip, N}, Matches),
    inventory(F, P + byte_size(Bin), End, Marker, Next, Total).
