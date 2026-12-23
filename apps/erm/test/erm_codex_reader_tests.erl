%% Exercise the byte cursors without a checkout, a Codex process or a login.
-module(erm_codex_reader_tests).
-include_lib("eunit/include/eunit.hrl").

protocol_payload_test() ->
    Page = erm_work_codex:read_page(<<"before\n">>,0,{ok,<<"e">>}),
    ?assertEqual(#{<<"matches">>=>[#{<<"offset">>=>1,<<"preview">>=><<"efore\n">>},
                                   #{<<"offset">>=>5,<<"preview">>=><<"e\n">>}],
                   <<"next_offset">>=>null},
                 json:decode(iolist_to_binary(json:encode(Page)))).

pagination_test() ->
    Bytes = binary:copy(<<16#E9/utf8,$.>>,33),
    Find = {ok,<<".">>},
    #{matches:=Hits,next_offset:=Next} = erm_work_codex:read_page(Bytes,0,Find),
    ?assertEqual(lists:seq(2,95,3),[N || #{offset:=N} <- Hits]),
    ?assertEqual(98,Next),
    ?assertEqual(#{matches=>[#{offset=>98,preview=><<".">>}],next_offset=>null},
                 erm_work_codex:read_page(Bytes,Next,Find)),
    ?assertMatch(#{next_offset:=null},erm_work_codex:read_page(Bytes,3,Find)),
    ?assertEqual(#{matches=>[],next_offset=>null},erm_work_codex:read_page(Bytes,99,Find)).

utf8_boundary_test() ->
    Prefix = binary:copy(<<"x">>,16383),
    Tail = <<16#1F680/utf8>>,
    Bytes = <<Prefix/binary,Tail/binary>>,
    ?assertEqual(#{text=>Prefix,next_offset=>16383},erm_work_codex:read_page(Bytes,0,error)),
    ?assertEqual(#{text=>Tail,next_offset=>null},erm_work_codex:read_page(Bytes,16383,error)),
    Preview = binary:copy(<<"x">>,191),
    ?assertMatch(#{matches:=[#{offset:=0,preview:=Preview}]},
                 erm_work_codex:read_page(<<Preview/binary,Tail/binary>>,0,{ok,Preview})),
    lists:foreach(fun(Mode) ->
        ?assertThrow({work_error,_},erm_work_codex:read_page(Bytes,16384,Mode))
    end,[error,{ok,Tail}]).

page_limits_test() ->
    Oversized = binary:copy(<<"x">>,(4 bsl 20)+1),
    lists:foreach(fun(Mode) ->
        ?assertThrow({work_error,_},erm_work_codex:read_page(Oversized,0,Mode))
    end,[error,{ok,<<"x">>}]),
    lists:foreach(fun(Needle) ->
        ?assertThrow({work_error,_},erm_work_codex:read_page(<<"x">>,0,{ok,Needle}))
    end,[<<>>,<<255>>,binary:copy(<<"x">>,1025)]).

whole_file_validation_test() ->
    Prefix = binary:copy(<<"x">>,20000),
    lists:foreach(fun(Suffix) ->
        Bytes = <<Prefix/binary,Suffix/binary>>,
        ?assertThrow({work_error,_},erm_work_codex:read_page(Bytes,0,error)),
        ?assertThrow({work_error,_},erm_work_codex:read_page(Bytes,0,{ok,<<"x">>}))
    end,[<<0>>,<<255>>,<<"-----BEGIN ","PRIVATE KEY-----">>]).
