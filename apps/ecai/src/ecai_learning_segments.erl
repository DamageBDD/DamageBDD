%% SPDX-License-Identifier: Apache-2.0
%% One local writer (ecai_learning_store), concurrent read-only query workers.
%% The committed byte stream spans fixed-size files. HEAD is the *only* commit
%% point, including for a batch that crosses any number of file boundaries.
-module(ecai_learning_segments).

-export([open/2, close/1, status/1, lookup/2, fold_keys/3, commit/2, lock_lost/2]).

-include_lib("kernel/include/file.hrl").

-define(DEFAULT_CAP, 134217728).
-define(BUFFER, 1048576).
-define(HEADER, 44).
-define(ZERO, <<0:256>>).

-record(db, {dir, lock, index, cap, bytes = 0, chain = ?ZERO, migration = none}).

open(File, Opts) ->
    Legacy = filename:absname(File),
    Dir = filename:rootname(Legacy, ".dets") ++ ".segments",
    try
        Lock = acquire(Dir ++ ".lock"),
        try
            Tab = ets:new(learning_locations, [set, protected, {read_concurrency, true}]),
            try
                Db = #db{dir = Dir, index = Tab, lock = Lock},
                Ready = case kind(Dir) of
                    directory -> recover(Db);
                    absent ->
                        require(kind(Dir ++ ".installed") =:= absent, missing_segment_directory),
                        bootstrap(Db, Legacy, Opts);
                    _ -> fail(invalid_segment_directory)
                end,
                %% Refuse to resurrect a stale DETS copy if the live directory
                %% later disappears. A crash just before this marker is safe.
                ensure_marker(Dir),
                ensure_owner(Ready),
                {ok, Ready}
            catch C1:R1:S1 ->
                ets:delete(Tab),
                erlang:raise(C1, R1, S1)
            end
        catch C2:R2:S2 ->
            release(Lock),
            erlang:raise(C2, R2, S2)
        end
    catch
        throw:{?MODULE, Why} -> {error, Why};
        error:Reason when is_atom(Reason) -> {error, {segment_open_failed, Reason}};
        error:_ -> {error, segment_open_failed}
    end.

close(#db{lock = Lock, index = Tab}) ->
    ets:delete(Tab),
    release(Lock).

status(#db{dir = Dir, cap = Cap, bytes = Bytes, index = Tab, migration = Migration}) ->
    #{file => Dir, storage => segmented, segment_bytes => Cap,
      segments => count(Bytes, Cap), migration => migration_status(Migration),
      table_info => [{type, set}, {keypos, 1}, {size, ets:info(Tab, size)},
                     {file_size, Bytes}, {filename, Dir}]}.

migration_status(none) -> none;
migration_status(#{source_sha256 := Hash} = M) ->
    M#{source_sha256 := binary:encode_hex(Hash)}.

fold_keys(Fun, Acc, #db{index = Tab}) ->
    ets:foldl(fun({K, _, _, _}, A) -> Fun(K, A) end, Acc, Tab).

%% Locations refer only to immutable bytes. Readers can finish a read from an
%% older location even while a later version of the same key is committed.
lookup(Db, Key) ->
    case ets:lookup(Db#db.index, Key) of
        [] -> [];
        [{_, Offset, Length, Hash}] ->
            Bin = range(Db, Offset, Length),
            require(sha(Bin) =:= Hash, {value_checksum, Offset}),
            [{Key, decode(Bin, Offset)}]
    end.

%% A write or sync failure can leave a published commit of uncertain durability.
%% Stop the owner and reopen from HEAD before assigning any more event numbers.
commit(Db, Ops) ->
    try
        ensure_owner(Db),
        require(valid_batch(Ops), invalid_segment_batch),
        {Next, Frames, Locations} = lists:foldl(fun encode/2, {Db, [], []}, Ops),
        flush_frames(Db, Frames),
        publish(Next),
        %% A transition or relation pair is one atomic update for readers.
        %% A checkpoint deletion is the only single-key tombstone operation.
        case Locations of
            [{delete, Key}] -> ets:delete(Db#db.index, Key);
            _ -> ets:insert(Db#db.index, Locations)
        end,
        {ok, Next}
    catch
        throw:{?MODULE, Why} -> {error, Why};
        error:Reason when is_atom(Reason) -> {error, {segment_write_failed, Reason}};
        error:_ -> {error, segment_write_failed}
    end.

valid_batch([{delete, _}]) -> true;
valid_batch([_ | _] = Ops) ->
    Keys = [K || {put, K, _} <- Ops],
    length(Ops) =:= map_size(maps:from_keys(Keys, true));
valid_batch(_) -> false.

%% Only a trusted, local state root is supported, as with the original DETS.
%% A kernel lock also excludes a second, non-distributed BEAM. The helper
%% exits on EOF when its owner or VM dies. There is no stale PID lock file.
acquire(Path) ->
    require(lists:member(kind(Path), [regular, absent]), invalid_lock_file),
    Exe = os:find_executable("flock"),
    require(Exe =/= false, flock_unavailable),
    P = open_port({spawn_executable, Exe}, [use_stdio, binary, exit_status, hide,
        {args, ["-w", "1", "-E", "75", "-F", Path, "/bin/sh", "-c", "printf L && read done"]}]),
    receive
        {P, {data, <<"L">>}} -> P;
        {P, {exit_status, 75}} -> fail(learning_store_locked);
        {P, {exit_status, Status}} -> fail({learning_lock_failed, Status});
        {'EXIT', P, _} -> fail(learning_lock_failed)
    after 5000 ->
        release(P), fail(learning_lock_timeout)
    end.

release(P) ->
    try port_close(P) catch error:badarg -> ok end,
    ok.

ensure_owner(#db{lock = P}) ->
    require(erlang:port_info(P, connected) =:= {connected, self()}, learning_lock_lost).

lock_lost(#db{lock = P}, {P, {exit_status, _}}) -> true;
lock_lost(#db{lock = P}, {'EXIT', P, _}) -> true;
lock_lost(_, _) -> false.

ensure_marker(Dir) ->
    Path = Dir ++ ".installed",
    case kind(Path) of
        absent ->
            write_new(Path, <<"v1\n">>),
            sync_dir(filename:dirname(Dir));
        regular -> ok;
        _ -> fail(invalid_install_marker)
    end.

%% The final directory is never visible until the full copy has been read
%% back through the normal replay code and checked against the input again.
bootstrap(Db = #db{dir = Dir}, Legacy, Opts) ->
    Cap = maps:get(segment_bytes, Opts,
        application:get_env(ecai, learning_store_segment_bytes, ?DEFAULT_CAP)),
    require(is_integer(Cap) andalso Cap >= 4096 andalso Cap =< (1 bsl 30),
            invalid_learning_store_segment_bytes),
    Stage = Dir ++ ".import",
    Source = kind(Legacy),
    require(Source =:= regular orelse Source =:= absent, invalid_legacy_source),
    require(Source =/= absent orelse kind(Stage) =:= absent, missing_legacy_during_migration),
    Temp = case Source of regular -> Stage; absent -> Dir ++ ".new" end,
    prepare_stage(Temp),
    Start = Db#db{dir = Temp, cap = Cap},
    Verified = case Source of
        regular -> migrate(Start, Legacy);
        absent -> publish(Start), recover(Start)
    end,
    before_publish(Opts),
    ensure_owner(Verified),
    require(kind(Dir) =:= absent, unexpected_live_store),
    require(kind(Legacy) =:= Source, legacy_changed),
    case Verified#db.migration of
        none -> ok;
        #{source_sha256 := Hash} ->
            require(file_hash(Legacy) =:= Hash, legacy_changed)
    end,
    ensure_owner(Verified),
    must(file:rename(Temp, Dir), publish_migration),
    sync_dir(filename:dirname(Dir)),
    case Verified#db.migration of
        none -> ok;
        #{rows := Rows, event_seq := Seq} ->
            logger:notice("ECAI learning migration committed ~B rows through event ~B in ~B segments",
                          [Rows, Seq, count(Verified#db.bytes, Cap)])
    end,
    Verified#db{dir = Dir}.

-ifdef(TEST).
before_publish(#{migration_hook := Hook}) -> Hook(before_publish);
before_publish(_) -> ok.
-else.
before_publish(_) -> ok.
-endif.

%% Only the private staging directory can be discarded on retry. Restrict
%% cleanup to files created here and never follow a symlink.
prepare_stage(Path) ->
    case kind(Path) of
        absent -> must(file:make_dir(Path), create_stage);
        directory ->
            Entries = must(file:list_dir(Path), list_stage),
            lists:foreach(fun(Name) ->
                File = filename:join(Path, Name),
                require((Name =:= "HEAD" orelse Name =:= "HEAD.new" orelse
                         part_number(Name) =/= invalid) andalso kind(File) =:= regular,
                        unsafe_stage_contents)
            end, Entries),
            [must(file:delete(filename:join(Path, N)), clean_stage) || N <- Entries];
        _ -> fail(unsafe_stage_path)
    end,
    must(file:change_mode(Path, 8#700), secure_stage).

migrate(Db, Legacy) ->
    logger:notice("ECAI migrating ~B bytes from the read-only learning store", [size_of(Legacy)]),
    Hash = file_hash(Legacy),
    %% Flush bounded batches into an unpublished store. No per-key fsync or
    %% in-memory table of values, even when the old table is almost 2 GiB.
    Copy = fun({K, V}, {Base, Next, Frames}) ->
        {D, Batch, _} = encode({put, K, V}, {Next, Frames, []}),
        case D#db.bytes - Base#db.bytes >= ?BUFFER of
            true -> flush_frames(Base, Batch), {D, D, []};
            false -> {Base, D, Batch}
        end
    end,
    {{Last, Final, Rest}, Info} = legacy_fold(Legacy, Copy, {Db, Db, []}),
    flush_frames(Last, Rest),
    publish(Final#db{migration = Info#{source_sha256 => Hash}}),
    Loaded = recover(Db),
    require(ets:info(Loaded#db.index, size) =:= maps:get(rows, Info), migration_row_count),
    %% The two ordered slot walks must agree. Read back by location in
    %% bounded windows rather than reopening a file for each small event.
    Verify = fun({K, V}, {N, Pos, Buffer}) ->
        case ets:lookup(Loaded#db.index, K) of
            [{_, Start, Len, Digest}] when Start > Pos ->
                {_, Tail} = take(Loaded, Pos, Start - Pos, Buffer),
                {Value, Rest1} = take(Loaded, Start, Len, Tail),
                require(sha(Value) =:= Digest andalso decode(Value, Start) =:= V,
                        {migration_row_mismatch, N}),
                {N + 1, Start + Len, Rest1};
            _ -> fail({missing_migration_row, N})
        end
    end,
    {{Total, End, <<>>}, Checked} = legacy_fold(Legacy, Verify, {0, 0, <<>>}),
    require(End =:= Loaded#db.bytes, migration_length_mismatch),
    require(Checked =:= Info andalso Total =:= maps:get(rows, Info), migration_mismatch),
    Loaded.

legacy_fold(Path, Fun, Acc) ->
    case ecai_learning_legacy:fold(Path, Fun, Acc) of
        {ok, Result, Info} -> {Result, Info};
        {error, Why} -> fail({legacy_migration, Why})
    end.

file_hash(Path) ->
    F = must(file:open(Path, [raw, binary, read]), hash_open),
    try hash_loop(F, crypto:hash_init(sha256)) after file:close(F) end.

hash_loop(F, Context) ->
    case file:read(F, ?BUFFER) of
        eof -> crypto:hash_final(Context);
        {ok, Bin} -> hash_loop(F, crypto:hash_update(Context, Bin));
        {error, Why} -> fail({hash_read, Why})
    end.

%% Each put stores one ETF key and one independently compressed ETF value.
%% A zero-length value is a deletion. The hash chain binds order and content.
encode({put, K, V}, Acc) -> frame(K, term_to_binary(V, [{compressed, 1}]), Acc);
encode({delete, K}, Acc) -> frame(K, <<>>, Acc).

frame(K, Value, {Db, Frames, Locations}) ->
    Key = term_to_binary(K),
    KL = byte_size(Key), VL = byte_size(Value),
    Lens = <<KL:32, VL:64>>,
    Hash = sha(Value),
    Check = sha([Lens, Key, Hash]),
    Position = Db#db.bytes + ?HEADER + KL,
    Loc = case VL of
        0 -> {delete, K};
        _ -> {K, Position, VL, Hash}
    end,
    Next = Db#db{bytes = Position + VL, chain = sha([Db#db.chain, Check])},
    {Next, [[Lens, Check, Key, Value] | Frames], [Loc | Locations]}.

flush_frames(_, []) -> ok;
flush_frames(Db, Frames) ->
    Bin = iolist_to_binary(lists:reverse(Frames)),
    append(Db, Db#db.bytes, Bin).

%% Never exceed the configured size, even for a single large graph. A commit
%% can span multiple segments. No file is opened for update during replay.
append(_, _, <<>>) -> ok;
append(Db = #db{cap = Cap}, Pos, Bin) ->
    ensure_owner(Db),
    Off = Pos rem Cap,
    Path = part(Db, Pos div Cap),
    Len = min(Cap - Off, byte_size(Bin)),
    <<Chunk:Len/binary, Rest/binary>> = Bin,
    case Off of
        0 -> write_new(Path, Chunk);
        _ ->
            require(size_of(Path) =:= Off, {unexpected_segment_end, Pos}),
            F = must(file:open(Path, [raw, binary, append]), segment_open),
            try write_sync(F, Chunk) after must(file:close(F), segment_close) end
    end,
    append(Db, Pos + Len, Rest).

write_new(Path, Data) ->
    F = must(file:open(Path, [raw, binary, write, exclusive]), create_file),
    try
        must(file:change_mode(Path, 8#600), secure_file),
        write_sync(F, Data)
    after must(file:close(F), close_file) end.

write_sync(F, Data) ->
    must(file:write(F, Data), write_file),
    must(file:sync(F), sync_file).

sync_dir(Path) ->
    F = must(file:open(Path, [raw, read, directory]), open_directory),
    try must(file:sync(F), sync_directory) after file:close(F) end.

publish(Db = #db{dir = Dir, bytes = Bytes, cap = Cap, chain = Chain, migration = M}) ->
    Body = term_to_binary({ecai_segments, 1, Cap, Bytes, Chain, M}),
    Path = filename:join(Dir, "HEAD"),
    write_new(Path ++ ".new", [sha(Body), Body]),
    sync_dir(Dir),
    ensure_owner(Db),
    must(file:rename(Path ++ ".new", Path), publish_head),
    sync_dir(Dir).

read_head(Db) ->
    Path = filename:join(Db#db.dir, "HEAD"),
    Size = size_of(Path),
    require(Size > 32 andalso Size < 4096, invalid_segment_head),
    <<Digest:32/binary, Body/binary>> = must(file:read_file(Path), read_head),
    require(sha(Body) =:= Digest, segment_head_checksum),
    case binary_to_term(Body, [safe]) of
        {ecai_segments, 1, Cap, Bytes, Chain, Migration}
          when is_integer(Cap), Cap >= 4096, Cap =< (1 bsl 30),
               is_integer(Bytes), Bytes >= 0, is_binary(Chain), byte_size(Chain) =:= 32 ->
            require(valid_source(Migration), invalid_migration_metadata),
            Db#db{cap = Cap, bytes = Bytes, chain = Chain, migration = Migration};
        _ -> fail(unsupported_segment_head)
    end.

valid_source(none) -> true;
valid_source(#{source_sha256 := Hash, rows := N, closed := C, event_seq := Seq}) ->
    is_binary(Hash) andalso byte_size(Hash) =:= 32 andalso
    is_integer(N) andalso N >= 0 andalso is_boolean(C) andalso
    is_integer(Seq) andalso Seq >= 0 andalso Seq =< N;
valid_source(_) -> false.

recover(Db) ->
    Loaded = read_head(Db),
    #db{bytes = Bytes, cap = Cap, dir = Dir, chain = Expected} = Loaded,
    Count = count(Bytes, Cap),
    lists:foreach(fun(I) ->
        Size = size_of(part(Loaded, I)),
        Need = min(Cap, Bytes - I * Cap),
        require(Size >= Need andalso Size =< Cap andalso (I =:= Count-1 orelse Size =:= Cap),
                {invalid_segment_size, I})
    end, lists:seq(0, Count-1)),
    Actual = replay(Loaded, 0, <<>>, ?ZERO),
    require(Actual =:= Expected, segment_chain_mismatch),
    ensure_owner(Loaded),
    %% A crash before the HEAD rename may leave unacknowledged bytes. Trim
    %% only AFTER the entire committed prefix has passed all checks.
    lists:foreach(fun(Name) ->
        case part_number(Name) of
            N when is_integer(N), N >= Count -> remove_regular(filename:join(Dir, Name));
            _ -> ok
        end
    end, must(file:list_dir(Dir), list_segments)),
    Pending = filename:join(Dir, "HEAD.new"),
    case kind(Pending) of absent -> ok; _ -> remove_regular(Pending) end,
    case Bytes rem Cap of
        0 -> ok;
        Off ->
            Last = part(Loaded, Count-1),
            case size_of(Last) of
                Off -> ok;
                _ -> truncate_tail(Last, Off)
            end
    end,
    sync_dir(Dir),
    Loaded.

truncate_tail(Path, Offset) ->
    F = must(file:open(Path, [raw, binary, read, write]), tail_open),
    try
        Offset = must(file:position(F, Offset), tail_seek),
        must(file:truncate(F), tail_truncate),
        must(file:sync(F), tail_sync)
    after file:close(F) end.

remove_regular(File) ->
    require(kind(File) =:= regular, unsafe_uncommitted_path),
    must(file:delete(File), remove_uncommitted).

%% Stream the committed prefix and rebuild key locations without materialising
%% decoded values. Hash every frame, including superseded rows and tombstones.
replay(#db{bytes = End}, End, <<>>, Chain) -> Chain;
replay(Db, Pos, Buffer, Chain) ->
    {Header, Tail} = take(Db, Pos, ?HEADER, Buffer),
    <<KL:32, VL:64, Check:32/binary>> = Header,
    require(KL > 0 andalso Pos + ?HEADER + KL + VL =< Db#db.bytes, {bad_frame, Pos}),
    {Key, Rest} = take(Db, Pos + ?HEADER, KL, Tail),
    Location = Pos + ?HEADER + KL,
    {Value, Next} = take(Db, Location, VL, Rest),
    Hash = sha(Value),
    require(sha([<<KL:32, VL:64>>, Key, Hash]) =:= Check, {frame_checksum, Pos}),
    %% A binary key must not pin the entire replay buffer in ETS.
    K = decode(binary:copy(Key), Pos),
    case VL of
        0 -> ets:delete(Db#db.index, K);
        _ -> ets:insert(Db#db.index, {K, Location, VL, Hash})
    end,
    replay(Db, Location + VL, Next, sha([Chain, Check])).

take(_, _, N, Bin) when N =< byte_size(Bin) ->
    <<Piece:N/binary, Rest/binary>> = Bin, {Piece, Rest};
take(Db, Pos, N, Bin) ->
    Start = Pos + byte_size(Bin),
    require(Pos + N =< Db#db.bytes, {short_frame, Pos}),
    Length = min(Db#db.bytes - Start, max(?BUFFER, N - byte_size(Bin))),
    Extra = range(Db, Start, Length),
    take(Db, Pos, N, <<Bin/binary, Extra/binary>>).

range(Db, Start, N) -> range(Db, Start, N, []).
range(_, _, 0, Acc) -> iolist_to_binary(lists:reverse(Acc));
range(Db = #db{cap = Cap}, Start, N, Acc) ->
    Off = Start rem Cap,
    Size = min(N, Cap - Off),
    F = must(file:open(part(Db, Start div Cap), [raw, read, binary]), read_segment),
    Bin = try
        case file:pread(F, Off, Size) of
            {ok, B} when byte_size(B) =:= Size -> B;
            _ -> fail({segment_short_read, Start})
        end
    after file:close(F) end,
    range(Db, Start + Size, N - Size, [Bin | Acc]).

decode(Bin, Pos) ->
    try binary_to_term(Bin, [used]) of
        {Term, Used} when Used =:= byte_size(Bin) -> Term;
        _ -> fail({bad_term, Pos})
    catch error:badarg -> fail({bad_term, Pos}) end.

count(Bytes, Cap) -> (Bytes + Cap - 1) div Cap.
part(Db, N) -> filename:join(Db#db.dir, integer_to_list(N) ++ ".seg").
part_number(Name) ->
    case string:to_integer(Name) of
        {N, ".seg"} when N >= 0 ->
            case integer_to_list(N) ++ ".seg" of Name -> N; _ -> invalid end;
        _ -> invalid
    end.

kind(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = Type}} -> Type;
        {error, enoent} -> absent;
        {error, Why} -> fail({stat, Why})
    end.

size_of(Path) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, size = Size}} -> Size;
        {ok, _} -> fail(invalid_segment_file);
        {error, Why} -> fail({segment_file, filename:basename(Path), Why})
    end.

sha(Data) -> crypto:hash(sha256, Data).
require(true, _) -> ok;
require(false, Why) -> fail(Why).
fail(Why) -> throw({?MODULE, Why}).
must(ok, _) -> ok;
must({ok, Value}, _) -> Value;
must({error, Why}, Operation) -> fail({Operation, Why}).
