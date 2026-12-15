-module(erm_dj_car_tests).
-include_lib("eunit/include/eunit.hrl").
-define(LEAF,<<"bafkreibm6jg3ux5qumhcn2b3flc3tyu6dmlb4xa7u5bf44yegnrjhc4yeq">>).
-define(DIR,<<"bafybeicgqbroavjgyyjdgkcmf7ojxe4wxpwul2suexgpu67dlzpn4cndb4">>).
-define(STARTER,<<"QmPZ4o2JpbEeEkvX2g9KZ9Pu6eauXS9EYjpeaTcCPZzxGg">>).

frame(B) when byte_size(B)<128 -> <<(byte_size(B)),B/binary>>.
header(Cid) ->
    frame(<<16#a2,16#65,"roots",16#81,16#d8,42,16#58,(byte_size(Cid)+1),0,Cid/binary,
            16#67,"version",1>>).
fixture() ->
    Data = <<"hello">>, C = <<1,16#55,18,32,(crypto:hash(sha256,Data))/binary>>,
    L = <<10,(byte_size(C)),C/binary>>, Node = <<18,(byte_size(L)),L/binary>>,
    P = <<1,16#70,18,32,(crypto:hash(sha256,Node))/binary>>,
    {header(P),frame(<<P/binary,Node/binary>>),frame(<<C/binary,Data/binary>>)}.

existing_car_and_integrity_test() ->
    temp(fun(Path) ->
        {H,R,Leaf}=fixture(), File=iolist_to_binary([H,R,Leaf]),
        ok=file:write_file(Path,File),
        ?assertMatch({ok,#{status:=existing,bytes:=N}} when N=:=byte_size(File),
            erm_dj_car:ensure(?DIR,Path,#{min_free_bytes=>1 bsl 60})),
        ?assertEqual({error,car_root_mismatch},erm_dj_car:ensure(?LEAF,Path,#{})),
        ?assertEqual({error,car_too_large},erm_dj_car:ensure(?DIR,Path,#{starter_car_max_bytes=>1})),
        ok=file:write_file(Path,[H,R]),
        ?assertEqual({error,incomplete_car},erm_dj_car:ensure(?DIR,Path,#{})),
        Size=byte_size(Leaf)-1,<<Prefix:Size/binary,_>>=Leaf,
        Corrupt=iolist_to_binary([H,R,Prefix,"X"]),
        ok=file:write_file(Path,Corrupt),
        ?assertEqual({error,car_block_hash_mismatch},erm_dj_car:ensure(?DIR,Path,#{})),
        ?assertEqual({ok,Corrupt},file:read_file(Path))
    end).

unsafe_destination_test() ->
    temp(fun(Path) ->
        ok=file:make_symlink("/dev/null",Path),
        ?assertEqual({error,unsafe_car_path},erm_dj_car:ensure(?DIR,Path,#{})),
        ok=file:delete(Path),
        ?assertEqual({error,insufficient_disk_space},erm_dj_car:ensure(?DIR,Path,#{min_free_bytes=>1 bsl 60})),
        ?assertNot(filelib:is_file(Path)),
        ?assertEqual({error,invalid_car_path},erm_dj_car:ensure(?DIR,"relative.car",#{}))
    end).

kubo_export_test_() ->
    case os:getenv("ERM_TEST_STARTER_API") of
        false -> [];
        API -> {timeout,120,fun()->temp(fun(Path)->
             Config=#{ipfs_api=>API},
             {ok,First}=erm_dj_car:ensure(?STARTER,Path,Config),
             ?assertMatch(#{status:=created,bytes:=N} when N>=19486720,First),
             ?assertEqual({ok,First#{status=>existing}},erm_dj_car:ensure(?STARTER,Path,#{ipfs_api=>"offline"})),
             ok=file:delete(Path),
             ?assertMatch({error,_},erm_dj_car:ensure(?STARTER,Path,Config#{starter_car_max_bytes=>1024})),
             ?assertEqual({ok,[]},file:list_dir(filename:dirname(Path)))
        end) end}
    end.

temp(F) ->
    Root=filename:join("/tmp","erm-car-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    ok=file:make_dir(Root),
    try F(filename:join(Root,"starter.car"))
    after file:del_dir_r(Root) end.
