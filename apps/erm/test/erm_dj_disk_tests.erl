-module(erm_dj_disk_tests).
-include_lib("eunit/include/eunit.hrl").

df_parsing_test() ->
    Header = <<"Filesystem 1024-blocks Used Available Capacity Mounted on\n">>,
    ?assertEqual({ok,42*1024},erm_dj_disk:parse_df(
        <<Header/binary,"my disk  128  86  42  68% /a mounted path\n">>)),
    ?assertEqual({ok,0},erm_dj_disk:parse_df(<<Header/binary,"dev 100 101 -1 101% /\n">>)),
    ?assertEqual({error,invalid_df_output},erm_dj_disk:parse_df(<<Header/binary,"dev 1 1 999 1% alias 100 90 10 90% /\n">>)),
    ?assertEqual({error,invalid_df_output},erm_dj_disk:parse_df(<<Header/binary,"invalid\n">>)),
    ?assertEqual({error,invalid_df_output},erm_dj_disk:parse_df(binary:copy(<<"a">>,17000))).

live_space_probe_test() ->
    {ok,N}=erm_dj_disk:available("/tmp"),
    ?assert(is_integer(N) andalso N >= 0),
    %% A missing cache directory and shell metacharacters are valid argv data.
    ?assertMatch({ok,_},erm_dj_disk:available(<<"/tmp/erm missing;$space/a">>)),
    ?assertEqual({error,invalid_disk_path},erm_dj_disk:available("../relative")).

physical_space_pressure_test() ->
    I=#{first=>row(10,2,1),second=>row(10,2,2),favorite=>row(100,20,3),
        playing=>row(100,-2,4)},
    ?assertEqual({ok,[]},erm_dj_disk:pressure_plan(I,[playing],10,10,80,90)),
    ?assertEqual({ok,[first,second]},erm_dj_disk:pressure_plan(I,[playing],10,10,80,70)),
    ?assertEqual({ok,[second]},erm_dj_disk:pressure_plan(I,[playing,first],10,10,80,80)),
    ?assertEqual({error,insufficient_disk_space},erm_dj_disk:pressure_plan(I,[playing],11,10,80,70)),
    ?assertEqual({ok,[]},erm_dj_disk:pressure_plan(I,[],1024,10,0,0)),
    ?assertEqual({error,invalid_disk_inventory},erm_dj_disk:pressure_plan(#{x=>#{}},[],1,1,1,0)).

row(Bytes,Score,Last) ->
    #{track=>#{bytes=>Bytes},bytes=>erm_dj_ipfs:charge(Bytes),score=>Score,last_used=>Last}.
