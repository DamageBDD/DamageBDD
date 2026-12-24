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

%% Real adjacent insertions from the Workbench card-layout refactor.
worker_clicks_test() ->
    Base = <<"handle_info({gtkgs, wb_start_worker, click, _, _}, #{job := idle, confirm := none} = S) ->\n">>,
    Candidate = <<"click(wb_start_worker, #{job := idle, confirm := none} = S) ->\n">>,
    Added = <<"handle_info({gtkgs, wb_pool_mode, click, _, _}, #{job := idle, confirm := none, pool_display := Display} = S)\n"
              "        when Display =/= undefined ->\n"
              "    Mode=case maps:get(pool_mode,S) of <<\"fail_fast\">> -> <<\"collect_all\">>; _ -> <<\"fail_fast\">> end,\n"
              "    set(wb_pool_mode,{label,mode_label(Mode)}),\n"
              "    {noreply,S#{pool_mode:=Mode}};\n"
              "handle_info({gtkgs, wb_pool_strategy, click, _, _}, #{job := idle, confirm := none, pool_display := Display} = S)\n"
              "        when Display =/= undefined ->\n"
              "    Strategy=case maps:get(pool_strategy,S) of <<\"candidate_first\">> -> <<\"merge_first\">>; _ -> <<\"candidate_first\">> end,\n"
              "    set(wb_pool_strategy,{label,strategy_label(Strategy)}),\n"
              "    {noreply,S#{pool_strategy:=Strategy}};\n"
              "handle_info({gtkgs, wb_pool_apply, click, _, _}, #{job := idle, confirm := none} = S) ->\n"
              "    {noreply, configure_pool(S)};\n">>,
    Main = <<Added/binary,Base/binary>>,
    {F,T} = row(Main,Base,Candidate),
    Expected = binary:replace(binary:replace(Main,<<"handle_info({gtkgs, ">>,<<"click(">>,[global]),
                              <<", click, _, _}, ">>,<<", ">>,[global]),
    ?assertMatch({ok,[#{auto := {clicks,Expected}}]},inspect(F,T)),
    ?assertEqual({Expected,1},resolve(F,T,chunk,1)),
    ?assertEqual({T,0},resolve(F#{<<"path">> := <<"doc.md">>},T,file,1)),
    Already = <<Candidate/binary,"    run();\nclick(wb_pool_apply, _) -> other().\n">>,
    ?assertEqual({T,0},resolve(F#{<<"candidate">> := Already},T,file,1)),
    lists:foreach(fun({M,C}) ->
        {Bad,Text} = row(M,Base,C),
        ?assertEqual({Text,0},resolve(Bad,Text,file,1))
    end,[{binary:replace(Main,<<"_, _}">>,<<"Stamp, _}">>),Candidate},
         {binary:replace(Main,<<"wb_pool_apply">>,<<"wb_pool_mode">>),Candidate},
         {binary:replace(Main,<<"click,">>,<<"change,">>),Candidate},
         {binary:replace(Main,<<"    {noreply, configure_pool(S)};\n">>,<<>>),Candidate},
         {binary:replace(Main,<<"    {noreply, configure_pool(S)};">>,
                              <<"    {noreply, noop()};\n    {noreply, configure_pool(S)};">>),Candidate},
         {Main,binary:replace(Candidate,<<"idle">>,<<"busy">>)},
         {Main,binary:replace(Candidate,<<"wb_start_worker">>,<<"wb_stop_worker">>)},
         {<<Added/binary,"other(S) -> ok.\n",Base/binary>>,Candidate}]).

retry_click_test() ->
    B = <<"handle_info({gtkgs, wb_stop_worker, click, _, _}, #{job := idle, confirm := none} = S) ->\r\n">>,
    M = <<"handle_info({gtkgs, wb_retry_eligible, click, _, _}, #{job := idle, confirm := none} = S) ->\r\n"
          "    {noreply, retry_eligible(S)};\r\n",B/binary>>,
    C = <<"click(wb_stop_worker, #{job := idle, confirm := none} = S) ->\r\n">>,
    {F,T} = row(M,B,C),
    Expected = <<"click(wb_retry_eligible, #{job := idle, confirm := none} = S) ->\r\n"
                 "    {noreply, retry_eligible(S)};\r\n",C/binary>>,
    ?assertEqual({Expected,1},resolve(F,T,file,1)).

panel_clicks_test() ->
    Main = <<"click({jump,Id},#{popup:=P}=S) when is_map(P) ->\n"
             "    dispatch([\"jumpto\",Id],S);\n">>,
    New = <<"click(menu, S) -> toggle(menu, S);\n">>,
    Fallback = <<"click(_, S) -> S.\n">>,
    Prefix = <<"-module(erm_panel).\n-export([click/2]).\nclick(close,S) -> close(S);\n">>,
    Path = <<"apps/erm/src/erm_panel.erl">>,
    lists:foreach(fun({B,Tail}) ->
        {F,T} = row(<<Main/binary,B/binary>>,B,<<New/binary,B/binary>>),
        Text = <<Prefix/binary,T/binary,Tail/binary>>,
        File = F#{<<"path">> := Path, <<"proposed">> := Text},
        Action = <<Main/binary,New/binary,B/binary>>,
        Expected = <<Prefix/binary,Action/binary,Tail/binary>>,
        ?assertMatch({ok,[#{auto := {panel_clicks,Action}}]},inspect(File,Text)),
        ?assertEqual({Expected,1},resolve(File,Text,chunk,1)),
        ?assertEqual({Expected,1},resolve(File,Text,file,1)),
        CR = fun(X) -> binary:replace(X,<<"\n">>,<<"\r\n">>,[global]) end,
        ?assertEqual({CR(Expected),1},resolve(maps:map(fun(_,X) -> CR(X) end,File),CR(Text),file,1)),
        Duplicate = <<New/binary,Text/binary>>,
        ?assertEqual({Duplicate,0},resolve(File,Duplicate,file,1)),
        R = erm_work_chunk_review:open(File,Text),
        Held = erm_work_chunk_review:flag(R,1,Path),
        ?assertEqual(unchanged,erm_work_chunk_review:apply_choice(File,Text,file,1,Held)),
        {Expected,1,1,Staged} = erm_work_chunk_review:apply_choice(File,Text,chunk,1,R),
        ?assertMatch(#{rows := [], decisions := [{_,chunk}]},Staged),
        ?assertEqual(R,erm_work_chunk_review:restore(R,Staged))
    end,[{<<>>,Fallback},{Fallback,<<>>}]).

panel_click_review_test() ->
    B = <<"click(menu,S) -> old(S);\n">>,
    M = <<"click(menu,S) -> focus(S);\n">>,
    C = <<"click(menu,S) -> toggle(S);\n">>,
    Extra = <<"click({recent,I,Id},S) -> jump(I,Id,S);\n">>,
    Panel = fun(F) -> F#{<<"path">> := <<"erm_panel.erl">>} end,
    {Good,T} = row(M,B,<<Extra/binary,B/binary>>),
    ?assertEqual({<<Extra/binary,M/binary>>,1},resolve(Panel(Good),T,file,1)),
    lists:foreach(fun({Base,Left,Right}) ->
        {F,Text} = row(Left,Base,Right),
        ?assertMatch({ok,[#{auto := none}]},inspect(Panel(F),Text)),
        ?assertEqual({Text,0},resolve(Panel(F),Text,file,1))
    end,[{B,M,C}, {B,M,Extra}, {<<>>,M,C},
         {<<>>,Extra,<<"click({recent,Id},S) -> open(Id,S);\n">>},
         {<<>>,M,<<"click(_,S) -> S.\n">>},
         {<<>>,M,<<"click(Action,S) -> run(Action,S);\n">>},
         {<<>>,M,<<"click(other,S) ->\n">>},
         {<<>>,M,<<"click(other,S) ->\n    case focused(S) of\n        none -> S;\n">>},
         {<<>>,M,<<"click(other,S) -> ok;\nother(S) -> S.\n">>}]).

selection_resets_test() ->
    Indent = binary:copy(<<" ">>,35),
    B = <<Indent/binary,"item := undefined, reviewed := undefined, confirm := none}));\n">>,
    M = <<Indent/binary,"item := undefined, reviewed := undefined, previewed := undefined, confirm := none}));\n">>,
    C = <<Indent/binary,"selected := undefined, item := undefined, reviewed := undefined, confirm := none}));\n">>,
    Expected = <<Indent/binary,"selected := undefined, item := undefined, reviewed := undefined, previewed := undefined, confirm := none}));\n">>,
    {F,T} = row(M,B,C),
    ?assertMatch({ok,[#{auto := {fields,Expected}}]},inspect(F,T)),
    ?assertEqual({Expected,1},resolve(F,T,file,1)),
    lists:foreach(fun(Changed) ->
        {Bad,Text} = row(M,B,Changed),
        ?assertEqual({Text,0},resolve(Bad,Text,file,1))
    end,[binary:replace(C,<<"selected">>,<<"previewed">>),
         binary:replace(C,<<"item := undefined, ">>,<<>>),
         binary:replace(C,<<"item := undefined, reviewed">>,<<"reviewed := undefined, item">>),
         binary:replace(C,<<"confirm := none">>,<<"confirm := false">>),
         binary:replace(C,<<"undefined">>,<<"lookup()">>),
         binary:replace(C,<<"selected">>,<<"reviewed">>)]).

stable_repeats_test() ->
    B = <<"one.\n\ntwo.\n\nend.\n">>,
    M = <<"new_one.\n\ntwo.\n\nend.\n">>,
    C = <<"one.\n\nnew_two.\n\nend.\n">>,
    {F,T} = row(M,B,C),
    ?assertEqual({<<"new_one.\n\nnew_two.\n\nend.\n">>,1},resolve(F,T,file,1)),
    {G,U} = row(M,B,<<"one.\n\nnew_one.\n\nend.\n">>),
    ?assertEqual({U,0},resolve(G,U,file,1)).
