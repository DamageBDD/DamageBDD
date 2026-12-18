%% One-time, read-only import of the five original Workbench tables.
%% Only checkpointed SQLite 3 rowid tables with the known column order are
%% supported. Never modify the old ledger or attempt recovery of live pages.
-module(erm_work_legacy).
-export([read/1]).
-include_lib("kernel/include/file.hrl").

-record(db, {fd, size, count, visited}).

read(Path) ->
    try
        absolute = filename:pathtype(Path),
        Info = stable(Path),
        {ok, Fd} = file:open(Path, [read, binary, raw]),
        Seen = ets:new(?MODULE, [private]),
        try
            {ok, Header} = file:pread(Fd, 0, 100),
            Db = header(Header, Info#file_info.size, Fd, Seen),
            Result = tables(Db),
            {ok, Header} = file:pread(Fd, 0, 100),
            Info = stable(Path),
            Result
        after
            ets:delete(Seen),
            file:close(Fd)
        end
    catch
        throw:{work_error, _} = Error -> throw(Error);
        error:_ -> throw({work_error, <<"Invalid, unsupported or changing legacy Workbench ledger. "
                                        "No data imported. Preserve ledger.sqlite for recovery.">>})
    end.

stable(Path) ->
    lists:foreach(fun(Suffix) ->
        case file:read_link_info(<<Path/binary, Suffix/binary>>) of
            {error, enoent} -> ok;
            {ok, #file_info{type = regular, size = 0}} -> ok;
            _ -> throw({work_error, <<"Close the old Workbench and checkpoint its SQLite ledger "
                                      "before importing. Never remove the WAL or journal.">>})
        end
    end, [<<"-wal">>, <<"-journal">>]),
    {ok, #file_info{type = regular} = Info} = file:read_link_info(Path),
    %% Reading the ledger can itself advance atime.
    Info#file_info{atime = undefined}.

header(<<"SQLite format 3", 0, Code:16, W, R, 0, 64, 32, 32,
         Change:32, Count:32, _:96, 4:32, _:64, 1:32, _:256, Change:32, _:32>>,
       Bytes, Fd, Seen) when W >= 1, W =< 2, R >= 1, R =< 2, Count > 0 ->
    Size = case Code of 1 -> 65536; _ -> Code end,
    true = Size >= 512 andalso (Size band (Size - 1)) =:= 0,
    Bytes = Size * Count,
    #db{fd = Fd, size = Size, count = Count, visited = Seen}.

tables(Db) ->
    Tables = [{Name, Root, Sql} ||
              {_, [<<"table">>, Name, Name, Root, Sql]} <- tree(Db, 1, 0)],
    5 = length(Tables),
    Result = maps:map(fun(Key, Columns) ->
        Name = atom_to_binary(Key),
        {Name, Root, Sql} = lists:keyfind(Name, 1, Tables),
        Fields = binary:split(Columns, <<" ">>, [global]),
        %% Check the catalog, including column order, before mapping values.
        [<<"CREATE TABLE ", Name/binary>>, Defs] = binary:split(Sql, <<"(">>),
        Fields = [hd(string:lexemes(Def, " \t\r\n")) ||
                  Def <- binary:split(Defs, <<",">>, [global])],
        Records = tree(Db, Root, 0),
        RowIds = [Id || {Id, _} <- Records],
        RowIds = lists:usort(RowIds),
        [row(Key, Fields, Id, Values) || {Id, Values} <- Records]
    end, #{
        items => <<"id intent title aliases modules scope branch path state base token patch "
                   "candidate profile onto integration parent security deployed updated">>,
        events => <<"seq item at action detail">>,
        exports => <<"token item manifest archive">>,
        inbox => <<"digest name data token received dismissed">>,
        learning => <<"head item receipt">>
    }),
    validate(Result),
    Result.

row(events, Fields, Id, [null, Item, At, Action, Detail])
  when is_integer(At), is_binary(Action), is_binary(Detail) ->
    maps:from_list(lists:zip(Fields, [Id, Item, At, Action, Detail]));
row(inbox, Fields, _, [Digest, Name, {blob, Patch}, Token, Received, Dismissed])
  when is_binary(Name), is_integer(Received), is_binary(Dismissed) orelse Dismissed =:= null ->
    Digest = binary:encode_hex(crypto:hash(sha256, Patch), lowercase),
    maps:from_list(lists:zip(Fields, [Digest, Name, Patch, Token, Received, Dismissed]));
row(items, Fields, _, Values) ->
    {Strings, [Updated]} = lists:split(19, Values),
    true = is_integer(Updated),
    {Required, Optional} = lists:split(10, Strings),
    true = lists:all(fun is_binary/1, Required),
    true = lists:all(fun(V) -> V =:= null orelse is_binary(V) end, Optional),
    maps:from_list(lists:zip(Fields, Values));
row(exports, Fields, _, Values) ->
    true = lists:all(fun is_binary/1, Values),
    maps:from_list(lists:zip(Fields, Values));
row(learning, Fields, _, [_, Item, Receipt] = Values)
  when is_binary(Item), is_binary(Receipt) orelse Receipt =:= null ->
    maps:from_list(lists:zip(Fields, Values)).

validate(#{items := Items, events := Events, exports := Exports, inbox := Inbox, learning := Learn}) ->
    Ids = unique(Items, <<"id">>),
    Tokens = unique(Exports, <<"token">>),
    Patches = unique(Inbox, <<"digest">>),
    unique(Learn, <<"head">>),
    unique(Learn, <<"item">>),
    unique(Items, <<"branch">>),
    unique(Items, <<"path">>),
    references(Events ++ Exports ++ Learn, <<"item">>, Ids),
    references(Inbox ++ Items, <<"token">>, Tokens),
    references(Items, <<"patch">>, Patches),
    references(Items, <<"parent">>, Ids).

references(Rows, Field, Keys) ->
    lists:foreach(fun(Row) ->
        Value = maps:get(Field, Row),
        true = Value =:= null orelse is_map_key(Value, Keys)
    end, Rows).

unique(Rows, Field) ->
    Keys = maps:from_list([{V, true} || #{Field := V} <- Rows, is_binary(V)]),
    true = map_size(Keys) =:= length(Rows),
    Keys.

%% A page may be reached only once, including overflow pages. This bounds
%% traversal of corrupt cycles without interpreting index or freelist data.
page(#db{fd = Fd, size = Size, count = Count, visited = Seen}, N) when N > 0, N =< Count ->
    true = ets:insert_new(Seen, {N}),
    {ok, Bytes} = file:pread(Fd, (N - 1) * Size, Size),
    Size = byte_size(Bytes),
    Bytes.

tree(Db, N, Depth) when Depth < 32 ->
    Page = page(Db, N),
    Skip = case N of 1 -> 100; _ -> 0 end,
    <<_:Skip/binary, Kind, _:16, Count:16, First:16, _, Tail/binary>> = Page,
    {Last, Pointers} = case {Kind, Tail} of
        {5, <<Right:32, P/binary>>} when Count > 0 -> {[Right], P};
        {13, P} -> {[], P}
    end,
    Start = byte_size(Page) - byte_size(Pointers) + Count * 2,
    true = Start =< First orelse (First =:= 0 andalso Count =:= 0 andalso byte_size(Page) =:= 65536),
    <<Cells:(Count*2)/binary, _/binary>> = Pointers,
    Data = [begin
        true = Offset >= First,
        <<_:Offset/binary, Cell/binary>> = Page,
        Cell
    end || <<Offset:16>> <= Cells],
    case Kind of
        13 -> [leaf(Db, Cell) || Cell <- Data];
        5 ->
            Children = lists:map(fun(<<Child:32, Key/binary>>) -> varint(Key), Child end, Data),
            lists:append([tree(Db, Child, Depth + 1) || Child <- Children ++ Last])
    end.

leaf(#db{size = Size} = Db, Cell) ->
    {Length, Tail} = varint(Cell),
    {Id, Body} = varint(Tail),
    true = Id > 0 andalso Id < 1 bsl 63,
    Data = case Length =< Size - 35 of
        true -> binary:part(Body, 0, Length);
        false ->
            %% SQLite table-leaf local payload rule, file format section 1.6.
            Min = (Size - 12) * 32 div 255 - 23,
            K = Min + (Length - Min) rem (Size - 4),
            Local = case K =< Size - 35 of true -> K; false -> Min end,
            <<Head:Local/binary, Next:32, _/binary>> = Body,
            overflow(Db, Next, Length - Local, [Head])
    end,
    {Hdr, Payload} = varint(Data),
    Meta = Hdr - (Length - byte_size(Payload)),
    <<Types:Meta/binary, Values/binary>> = Payload,
    {Id, values(Types, Values, [])}.

overflow(Db, N, Left, Acc) ->
    <<Next:32, Block/binary>> = page(Db, N),
    case Left =< byte_size(Block) of
        true ->
            0 = Next,
            iolist_to_binary(lists:reverse([binary:part(Block, 0, Left) | Acc]));
        false -> overflow(Db, Next, Left - byte_size(Block), [Block | Acc])
    end.

values(<<>>, <<>>, Acc) -> lists:reverse(Acc);
values(Types, Data, Acc) when length(Acc) < 20 ->
    {Type, More} = varint(Types),
    {Value, Rest} = value(Type, Data),
    values(More, Rest, [Value | Acc]).

value(0, Data) -> {null, Data};
value(T, Data) when T =:= 8; T =:= 9 -> {T - 8, Data};
value(T, Data) when T >= 1, T =< 6 ->
    Bits = element(T, {8, 16, 24, 32, 48, 64}),
    <<I:Bits/signed, Rest/binary>> = Data,
    {I, Rest};
value(T, Data) when T >= 12 ->
    Len = (T - 12) div 2,
    <<Bin:Len/binary, Rest/binary>> = Data,
    case T rem 2 of
        0 -> {{blob, Bin}, Rest};
        1 -> Bin = unicode:characters_to_binary(Bin), {Bin, Rest}
    end.

varint(Data) -> varint(Data, 0, 0).
varint(<<Byte, Rest/binary>>, Acc, 8) -> {(Acc bsl 8) bor Byte, Rest};
varint(<<0:1, N:7, Rest/binary>>, Acc, _) -> {(Acc bsl 7) bor N, Rest};
varint(<<1:1, N:7, Rest/binary>>, Acc, Count) -> varint(Rest, (Acc bsl 7) bor N, Count + 1).
