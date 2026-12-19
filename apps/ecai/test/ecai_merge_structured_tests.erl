-module(ecai_merge_structured_tests).
-include_lib("eunit/include/eunit.hrl").

m(B,L,R) -> ecai_merge_structured:merge({function,f,0},B,L,R).

merge_both(B,L,R,Out) ->
    ?assertEqual({ok,Out}, m(B,L,R)),
    ?assertEqual({ok,Out}, m(B,R,L)).

routes_test() ->
    merge_both(
        <<"f() -> [].">>,
        <<"f() -> [{<<\"/wallet\">>,wallet_handler,#{}}].">>,
        <<"f() -> [{\"/billing\",billing}].">>,
        <<"f() -> [{\"/billing\",billing}, {<<\"/wallet\">>,wallet_handler,#{}}].">>).

route_queue_permutation_test() ->
    Base = <<"f()->[].">>,
    A = <<"f()->[{\"/a\",a}].">>,
    B = <<"f()->[{\"/b\",b}].">>,
    C = <<"f()->[{\"/c\",c}].">>,
    lists:foreach(fun([X,Y,Z]) ->
        {ok, XY} = m(Base, X, Y),
        ?assertEqual({ok,<<"f()->[{\"/a\",a}, {\"/b\",b}, {\"/c\",c}].">>}, m(Base, XY, Z))
    end, [[A,B,C],[A,C,B],[B,A,C],[B,C,A],[C,A,B],[C,B,A]]).

map_test() ->
    merge_both(
        <<"f() -> #{a => 1, b => 2}.">>,
        <<"f() -> #{a => {42,ok}, b => 2}.">>,
        <<"f() -> #{a => 1, b => #{x => [1,2]}}.">>,
        <<"f() -> #{a => {42,ok}, b => #{x => [1,2]}}.">>).

comments_and_multiline_test() ->
    merge_both(
        <<"%% hi\r\nf() -> #{\r\n  a => true\r\n}.\r\n">>,
        <<"%% hi\r\nf() -> #{\r\n  a => true,\r\n  b => <<\"é\">>\r\n}.\r\n"/utf8>>,
        <<"%% hi\r\nf() -> #{\r\n  a => false\r\n}.\r\n">>,
        <<"%% hi\r\nf() -> #{\r\n  a => false,\r\n  b => <<\"é\">>\r\n}.\r\n"/utf8>>).

map_delete_test() ->
    merge_both(<<"f()->#{a=>ok,b=>ok}.">>, <<"f()->#{a=>ok}.">>,
               <<"f()->#{a=>error,b=>ok}.">>, <<"f()->#{a=>error}.">>).

map_delete_edit_conflict_test() ->
    ?assertMatch({conflict,{concurrent_edit,{map,{atom,b}}}},
                 m(<<"f()->#{a=>ok,b=>ok}.">>, <<"f()->#{a=>ok}.">>,
                   <<"f()->#{a=>ok,b=>changed}.">>)).

exports_test() ->
    Key = {attribute,export,1},
    ?assertEqual({ok, <<"-export([a/1,a/2,new/1]).">>},
        ecai_merge_structured:merge(Key, <<"-export([a/1]).">>,
          <<"-export([a/1,new/1]).">>, <<"-export([a/1,a/2]).">>)),
    ?assertMatch({conflict,duplicate_key},
        ecai_merge_structured:merge(Key, <<"-export([a/1]).">>,
          <<"-export([a/1,a/1]).">>, <<"-export([a/1,a/2]).">>)).

children(IDs) ->
    Specs = [io_lib:format("#{id=>~p,start=>{worker,start_link,[]}}",[Id]) || Id <- IDs],
    iolist_to_binary(["f() -> [", lists:join(", ", Specs), "]."]).

supervisor_insert_test() ->
    merge_both(children([a,d]), children([a,c,d]), children([a,d,e]), children([a,c,d,e])),
    ?assertEqual({conflict,ambiguous_child_order},
                 m(children([a]),children([a,b]),children([a,c]))),
    ?assertEqual({conflict,ambiguous_delete_insert},
                 m(children([a,d]),children([a]),children([a,b,d]))),
    ?assertEqual({conflict,reordered_keys},
                 m(children([a,d]),children([d,a]),children([a,d,e]))).

duplicate_route_test() ->
    ?assertMatch({conflict,duplicate_key},
        m(<<"f()->[].">>, <<"f()->[{\"/a\",a},{<<\"/a\">>,b}].">>, <<"f()->[{\"/b\",b}].">>)),
    ?assertMatch({conflict,{concurrent_edit,{route,<<"/a">>}}},
        m(<<"f()->[].">>, <<"f()->[{\"/a\",a}].">>, <<"f()->[{<<\"/a\">>,b}].">>)).

refuse_ambiguous_forms_test_() ->
    [?_assertMatch({conflict,_}, m(<<"f()->[].">>, E, <<"f()->[{\"/b\",b}].">>))
     || E <- [
      <<"f()->[{\"/*\",a}].">>,
      <<"f()->[{\"/a/:id\",a}].">>,
      <<"f()->[{\"/a/[...]\",a}].">>,
      <<"f()->[{\"/a/..\",a}].">>,
      <<"f()->[{\"/a\",a,not_evaluated()}].">>,
      <<"f()->[{\"/a\",a,#{a=>1,a=>2}}].">>,
      <<"f()->[{\"/a\",a}%note\n].">>,
      <<"f()->[{\"/a\",?MODULE}].">>,
      <<"f()->ok,[{\"/a\",a}].">>,
      <<"g()->[{\"/a\",a}].">>,
      <<"f()->[{\"/a\",a}];f()->[].">>,
      <<"f()->[#{id=>a,start=>{m,f,[]}}].">>,
      <<"f()->[{\"/a\",a}]. extra()->[].">>,
      <<"f()->[{\"/a\",a}].",255>>]].
