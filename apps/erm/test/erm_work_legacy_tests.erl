-module(erm_work_legacy_tests).
-include_lib("eunit/include/eunit.hrl").

read_checkpoint_test() ->
    with_db(fun(Path, Image) ->
        #{items := [Item], events := [First, Last], exports := [Export],
          inbox := [Reply], learning := []} = erm_work_legacy:read(Path),
        ?assertEqual(<<"review">>, maps:get(<<"state">>, Item)),
        ?assertEqual(1800000000000000000, maps:get(<<"updated">>, Item)),
        ?assertEqual(null, maps:get(<<"profile">>, Item)),
        ?assertEqual(1, maps:get(<<"seq">>, First)),
        ?assertEqual(128, maps:get(<<"seq">>, Last)),
        ?assertEqual(maps:get(<<"token">>, Export), maps:get(<<"token">>, Reply)),
        ?assertEqual(patch_data(), maps:get(<<"data">>, Reply)),
        ?assertEqual({ok, Image}, file:read_file(Path))
    end).

reject_live_database_test() ->
    with_db(fun(Path, _) ->
        lists:foreach(fun(Suffix) ->
            Sidecar = <<Path/binary, Suffix/binary>>,
            ok = file:write_file(Sidecar, <<"in progress">>),
            ?assertThrow({work_error, _}, erm_work_legacy:read(Path)),
            ?assertEqual({ok, <<"in progress">>}, file:read_file(Sidecar)),
            ok = file:delete(Sidecar)
        end, [<<"-wal">>, <<"-journal">>])
    end).

reject_invalid_checkpoint_test() ->
    with_db(fun(Path, Image) ->
        <<Rest:(byte_size(Image)-1)/binary, _>> = Image,
        lists:foreach(fun(Bad) ->
            ok = file:write_file(Path, Bad),
            ?assertThrow({work_error, _}, erm_work_legacy:read(Path))
        end, [
            <<"unsupported">>, Rest, <<Rest/binary, 1>>,
            replace(Image, 16, <<4000:16>>),                % invalid page size
            replace(Image, 2 * 4096 + 8, <<3:32>>),      % circular interior page
            replace(Image, 8 * 4096, <<9:32>>),          % circular overflow page
            binary:replace(Image, <<"aliases">>, <<"altered">>)
        ])
    end).

replace(Image, Offset, Bytes) ->
    <<Head:Offset/binary, _:(byte_size(Bytes))/binary, Tail/binary>> = Image,
    <<Head/binary, Bytes/binary, Tail/binary>>.

with_db(Fun) ->
    Dir = filename:join(<<"/tmp">>, binary:encode_hex(crypto:strong_rand_bytes(16))),
    ok = file:make_dir(Dir),
    try
        Path = filename:join(Dir, <<"ledger.sqlite">>),
        Image = image(),
        ok = file:write_file(Path, Image),
        Fun(Path, Image)
    after
        file:del_dir_r(Dir)
    end.

%% Construct only the SQLite table pages used by the importer. The events
%% tree has two children. The patch spans a leaf and a full overflow page.
image() ->
    Header = <<"SQLite format 3", 0, 4096:16, 2, 2, 0, 64, 32, 32,
               1:32, 9:32, 0:96, 4:32, 0:64, 1:32, 0:256, 1:32, 3046000:32>>,
    Schema = page(Header, [
        schema(2, <<"items">>, <<"id intent title aliases modules scope branch path state base "
                                  "token patch candidate profile onto integration parent security deployed updated">>),
        schema(3, <<"events">>, <<"seq item at action detail">>),
        schema(4, <<"exports">>, <<"token item manifest archive">>),
        schema(5, <<"inbox">>, <<"digest name data token received dismissed">>),
        schema(6, <<"learning">>, <<"head item receipt">>)
    ]),
    Id = <<"1234567890abcdef1234567890abcdef">>,
    Token = <<"00000000000000000000000000000000">>,
    Data = patch_data(),
    Digest = binary:encode_hex(crypto:hash(sha256, Data), lowercase),
    Base = binary:copy(<<"a">>, 40),
    Item = cell(1, [Id, <<"test">>, <<"one">>, <<"[]">>, <<"[]">>, <<"apps/erm">>,
                    <<"erm/erm-1234567890ab">>, <<"/tmp/old">>, <<"review">>, Base,
                    Token, Digest, Base, null, null, null, null, null, null, 1800000000000000000]),
    Events = <<5, 0:16, 1:16, 4091:16, 0, 8:32, 4091:16, 0:((4091-14)*8), 7:32, 1>>,
    Event = fun(N) -> cell(N, [null, Id, 1, <<"action">>, <<"{}">>]) end,
    Export = cell(1, [Token, Id, <<"{}">>, <<"file.tar.gz">>]),
    Inbox = cell(1, [Digest, <<"patch">>, {blob, Data}, Token, 1, null]),
    <<Local:(byte_size(Inbox)-4092)/binary, Overflow/binary>> = Inbox,
    iolist_to_binary([Schema, page(<<>>, [Item]), Events, page(<<>>, [Export]),
                      page(<<>>, [<<Local/binary, 9:32>>]), page(<<>>, []),
                      page(<<>>, [Event(1)]), page(<<>>, [Event(128)]), <<0:32, Overflow/binary>>]).

patch_data() -> binary:copy(<<"a">>, 5000).

schema(N, Name, Columns) ->
    Defs = binary:replace(Columns, <<" ">>, <<" TEXT, ">>, [global]),
    Sql = <<"CREATE TABLE ", Name/binary, "(", Defs/binary, " TEXT)">>,
    cell(N, [<<"table">>, Name, Name, N, Sql]).

page(Prefix, Cells) ->
    {Ptrs, Start} = lists:mapfoldl(fun(Cell, End) ->
        Offset = End - byte_size(Cell),
        {<<Offset:16>>, Offset}
    end, 4096, Cells),
    Padding = Start - byte_size(Prefix) - 8 - length(Cells) * 2,
    iolist_to_binary([Prefix, <<13, 0:16, (length(Cells)):16, Start:16, 0>>,
                      Ptrs, <<0:(Padding*8)>>, lists:reverse(Cells)]).

cell(N, Fields) ->
    {Meta, Data} = lists:unzip([value(V) || V <- Fields]),
    Payload = iolist_to_binary([1 + iolist_size(Meta), Meta, Data]),
    iolist_to_binary([integer(byte_size(Payload)), integer(N), Payload]).

value(null) -> {0, []};
value({blob, B}) -> {integer(12 + byte_size(B) * 2), B};
value(B) when is_binary(B) -> {integer(13 + byte_size(B) * 2), B};
value(1) -> {9, []};
value(N) when N < 128 -> {1, N};
value(N) -> {6, <<N:64>>}.

integer(N) when N < 128 -> N;
integer(N) -> <<1:1, (N bsr 7):7, 0:1, N:7>>.
