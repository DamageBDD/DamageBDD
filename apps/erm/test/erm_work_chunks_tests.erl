-module(erm_work_chunks_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_chunks,[inspect/2,resolve/4]).

block(M,B,C) ->
    <<"<<<<<<< main\n",M/binary,"||||||| base\n",B/binary,
      "=======\n",C/binary,">>>>>>> candidate\n">>.

row(M,B,C) ->
    T = block(M,B,C),
    {#{<<"path">> => <<"example.erl">>,<<"main">> => M,<<"base">> => B,
       <<"candidate">> => C,<<"proposed">> => T},T}.

partial_file_test() ->
    {File,A} = row(<<"left\n2\n">>, <<"1\n2\n">>, <<"1\nright\n">>),
    B = block(<<"red\n">>, <<"green\n">>, <<"blue\n">>),
    C = block(<<"up\n4\n">>, <<"3\n4\n">>, <<"3\ndown\n">>),
    Orig = <<A/binary,"middle\n",B/binary,"tail\n",C/binary>>,
    F = File#{<<"proposed">> := Orig},
    T = <<"λ\n"/utf8,A/binary,"  manual\n",B/binary,"tail\n",C/binary,"end">>,
    ?assertEqual({T,0}, resolve(F,T,chunk,2)),
    ?assertEqual({T,0}, resolve(F,T,chunk,4)),
    ?assertEqual({<<"λ\n"/utf8,A/binary,"  manual\n",B/binary,"tail\nup\ndown\nend">>,1},
                 resolve(F,T,chunk,3)),
    {Next,2} = resolve(F,T,file,2),
    ?assertEqual(<<"λ\nleft\nright\n  manual\n"/utf8,B/binary,"tail\nup\ndown\nend">>,Next),
    ?assertEqual({Next,0},resolve(F,Next,file,1)),
    ?assertEqual({<<"λ\nleft\nright\n  manual\nred\ntail\nup\ndown\nend"/utf8>>,1},
                 resolve(F,Next,main,1)),
    ?assertEqual({<<"λ\nleft\nright\n  manual\nblue\ntail\nup\ndown\nend"/utf8>>,1},
                 resolve(F,Next,candidate,1)).

crlf_and_unicode_test() ->
    {F,T} = row(<<"a\nβ\n"/utf8>>, <<"a\nb\n">>, <<"α\nb\n"/utf8>>),
    CR = fun(X) -> binary:replace(X,<<"\n">>,<<"\r\n">>,[global]) end,
    ?assertEqual({<<"α\r\nβ\r\n"/utf8>>,1},resolve(maps:map(fun(_,X)->CR(X) end,F),CR(T),file,1)).

export_additions_test() ->
    B = <<"-export([open/1]).\n">>,
    M = <<"-export([open/1, close/0]).\n">>,
    C = <<"-export([open/1, save/1, close/0]).\n">>,
    {F,T} = row(M,B,C),
    ?assertEqual({<<"-export([open/1, close/0, save/1]).\n">>,1},resolve(F,T,file,1)),
    ?assertEqual({T,0},resolve(F#{<<"path">> := <<"README.md">>},T,file,1)),
    {G,U} = row(M,B,<<"-export([save/1]).\n">>),
    ?assertEqual({U,0},resolve(G,U,file,1)).

conservative_test() ->
    lists:foreach(fun({M,B,C}) ->
        {F,T} = row(M,B,C),
        ?assertMatch({ok,[#{auto := none}]},inspect(F,T)),
        ?assertEqual({T,0},resolve(F,T,file,1))
    end,[{<<"A\n">>, <<"B\n">>, <<"C\n">>},
         {<<"new\n">>, <<>>, <<"more\n">>},
         {<<>>, <<"a\n">>, <<"changed\n">>},
         {<<"x\ny\na\n">>, <<"a\ny\na\n">>, <<"a\ny\nz\n">>},
         {<<"A\n">>, <<"a\n">>, <<"added\na\n">>}]),
    {D,Del} = row(<<>>, <<"a\n">>, <<"different\n">>),
    ?assertThrow({work_error,_},resolve(D,Del,main,1)).

unchanged_and_equal_test() ->
    lists:foreach(fun({M,C}) ->
        {F,T} = row(M, <<"before\n">>, C),
        ?assertEqual({<<"after\n">>,1},resolve(F,T,chunk,1))
    end,[{<<"after\n">>,<<"before\n">>},{<<"before\n">>,<<"after\n">>},
         {<<"after\n">>,<<"after\n">>}]),
    {F,T} = row(<<"ok\n">>,<<"b\n">>,<<"ok\n">>),
    ?assertEqual({ok,[]},inspect(F,<<"clean\n">>)),
    ?assertEqual({<<"clean\n">>,0},resolve(F,<<"clean\n">>,file,1)),
    ?assertEqual(manual,inspect(F#{<<"main">> := <<"ok">>},T)).

edited_or_untrusted_markers_test() ->
    {F,T} = row(<<"left\n2\n">>,<<"1\n2\n">>,<<"1\nright\n">>),
    lists:foreach(fun(Text) ->
        ?assertEqual(manual,inspect(F,Text)),
        ?assertEqual({Text,0},resolve(F,Text,file,1))
    end,[binary:replace(T,<<"left">>,<<"manual edit">>),
         binary:replace(T,<<"||||||| base\n">>,<<>>),
         binary:replace(T,<<"right">>,<<"<<<<<<< main">>),
         binary:replace(T,<<">>>>>>> candidate\n">>,<<>>),
         <<"  ",T/binary>>, <<T/binary,T/binary>>, binary:copy(T,257)]),
    ?assertEqual(manual,inspect(F#{<<"candidate">> := T},T)).
