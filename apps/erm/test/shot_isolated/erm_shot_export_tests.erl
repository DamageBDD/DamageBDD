-module(erm_shot_export_tests).
-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/file.hrl").

image_order_test() ->
    Expected = <<0,255,0,128,1,2,3>>,
    lists:foreach(fun({Order, Pixels}) ->
        PNG = erm_shot_export:png(2,1,Order,fun(0,1) -> Pixels end),
        ?assertEqual(Expected, unpack(PNG,2,1))
    end, [{little,<<128,0,255,13,3,2,1,14>>}, {big,<<13,255,0,128,14,1,2,3>>}]).

%% 257 x 255 pixels fits a single reply. Check that the next two rows are
%% fetched separately, in order, with a PNG filter byte on every scanline.
strip_boundary_test() ->
    Read = fun(0,255) -> binary:copy(<<0,1,2,3>>,257*255);
              (255,2) -> binary:copy(<<0,4,5,6>>,257*2)
           end,
    PNG = erm_shot_export:png(257,257,big,Read),
    RowA = [0,binary:copy(<<1,2,3>>,257)],
    RowB = [0,binary:copy(<<4,5,6>>,257)],
    ?assertEqual(iolist_to_binary([lists:duplicate(255,RowA),RowB,RowB]), unpack(PNG,257,257)).

unpack(PNG,W,H) ->
    <<137,80,78,71,13,10,26,10,13:32,"IHDR",W:32,H:32,8,2,0,0,0,HeaderCRC:32,
      Size:32,"IDAT",Data:Size/binary,DataCRC:32,0:32,"IEND",16#ae426082:32>> = iolist_to_binary(PNG),
    ?assertEqual(erlang:crc32(<<"IHDR",W:32,H:32,8,2,0,0,0>>), HeaderCRC),
    ?assertEqual(erlang:crc32(<<"IDAT",Data/binary>>), DataCRC),
    zlib:uncompress(Data).

private_exclusive_save_test() ->
    Dir = filename:join(os:getenv("TMPDIR","/tmp"),
        "erm-shot-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:system_time(nanosecond))),
    Path = filename:join(Dir, "my shot.png"),
    ok = file:make_dir(Dir),
    try
        ?assertEqual({ok,Path}, erm_shot_export:write_png(Path, <<"first">>)),
        {ok,#file_info{mode=Mode}} = file:read_file_info(Path),
        ?assertEqual(8#600, Mode band 8#777),
        ?assertMatch({error,_}, erm_shot_export:write_png(Path, <<"second">>)),
        ?assertEqual({ok,<<"first">>}, file:read_file(Path))
    after file:delete(Path), file:del_dir(Dir) end.
