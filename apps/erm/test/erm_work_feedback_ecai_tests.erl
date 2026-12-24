-module(erm_work_feedback_ecai_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_feedback_ecai, [hints/3]).

item() ->
    #{<<"main_head">> => binary:copy(<<"e">>, 40), <<"scope">> => <<"apps/erm">>}.

node(App, Module, Related) ->
    #{<<"app">> => App, <<"module">> => Module, <<"related">> => Related}.

snapshot() ->
    Head = maps:get(<<"main_head">>, item()),
    #{<<"head">> => Head, <<"producer">> => <<"erm_work_ecai">>, <<"schema">> => 1,
      <<"branch">> => <<"main">>, <<"created_at">> => erlang:system_time(second),
      <<"learner">> => #{<<"source_commit">> => Head, <<"ready">> => true},
      <<"unavailable">> => [], <<"integration">> => [], <<"repairs">> => [], <<"vulnerabilities">> => [],
      <<"modules">> => [
        node(<<"erm">>, <<"erm_panel">>, [<<"erm_clock">>, <<"erm_clock">>, <<"erm_panel">>,
                                          <<"other">>, <<"missing">>, <<"bad\nname">>, <<"../cmd">>]),
        node(<<"erm">>, <<"erm_clock">>, [<<"erm_timer">>]),
        node(<<"erm">>, <<"erm_timer">>, []),
        node(<<"erm">>, <<"erm_ui">>, []),
        node(<<"erm">>, <<"bad\nname">>, []),
        node(<<"erm">>, <<"../cmd">>, []),
        node(<<"erm_extra">>, <<"other">>, [])]}.

direct_evidence_before_one_hop_test() ->
    Log = <<"ERM FAIL FAST: test {erm_panel_tests,layout_test,0} (undefined); 1 tests passed before failure.\n"
            "    [{erm_ui,show,1,[{file,\"erm_ui.erl\"},{line,7}]},\n"
            "    {erm_ui,load,2,[]}]">>,
    ?assertEqual([<<"erm_panel">>, <<"erm_ui">>, <<"erm_clock">>],
                 hints(item(), erm_work_info:diagnostic_excerpt(Log), snapshot())).

diagnostic_formats_test() ->
    [?assertEqual([<<"erm_panel">>, <<"erm_clock">>], hints(item(), Line, snapshot()))
     || Line <- [<<"===> Compiling apps/erm/src/erm_panel.erl failed">>,
                 <<"/build/apps/erm/src/erm_panel.erl:3:1: syntax error">>,
                 <<"erm_panel.erl:17:4: undefined">>,
                 <<"erm_panel.erl:17:4: unexpected ", 16#20AC/utf8>>,
                 <<"  1) erm_panel_tests:layout_test/0">>,
                 <<"in function erm_panel:build/2 (erm_panel.erl, line 99)">>,
                 <<"in call from erm_panel:build/2">>,
                 <<"  erm_panel_tests: layout_test...*failed*">>]].

scope_and_completeness_test() ->
    Data = snapshot(),
    Both = (item())#{<<"scope">> := <<"apps/erm,apps/erm_extra">>},
    Log = <<"apps/erm/src/erm_panel.erl:10:2: error\napps/erm_extra/src/other.erl:11:1: error">>,
    ?assertEqual([<<"erm_panel">>, <<"erm_clock">>], hints(item(), Log, Data)),
    ?assertEqual([<<"erm_panel">>, <<"other">>, <<"erm_clock">>], hints(Both, Log, Data)),
    ?assertEqual([<<"other">>], hints(Both, Log, Data#{<<"unavailable">> := [<<"modules:erm">>]})),
    ?assertEqual([<<"erm_panel">>, <<"erm_clock">>],
                 hints(Both, <<"erm_panel.erl:1:">>, Data#{<<"unavailable">> := [<<"repairs">>]})),
    ?assertEqual([], hints(item(), <<"apps/erm_extra/src/erm_panel.erl:12:9:">>, Data)),
    ?assertEqual([], hints((item())#{<<"scope">> := <<"apps/erm,../apps/erm">>}, Log, Data)).

unambiguous_and_bounded_test() ->
    Both = (item())#{<<"scope">> := <<"apps/erm,apps/erm_extra">>},
    Data = snapshot(),
    Duplicate = node(<<"erm_extra">>, <<"erm_panel">>, [<<"other">>]),
    S = Data#{<<"modules">> := [Duplicate | maps:get(<<"modules">>, Data)]},
    ?assertEqual([], hints(Both, <<"erm_panel_tests: layout_test...*failed*">>, S)),
    ?assertEqual([<<"erm_panel">>, <<"other">>], hints(Both, <<"apps/erm_extra/src/erm_panel.erl:1:">>, S)),
    Log = <<"erm_ui.erl:1:\nerm_timer.erl:2:\nerm_panel.erl:3:\nerm_clock.erl:4:">>,
    ?assertEqual([<<"erm_ui">>, <<"erm_timer">>, <<"erm_panel">>], hints(item(), Log, S)).

stale_or_missing_test() ->
    Now = erlang:system_time(second),
    Data = snapshot(),
    Learner = maps:get(<<"learner">>, Data),
    Other = binary:copy(<<"f">>, 40),
    [?assertEqual([], hints(item(), <<"erm_panel.erl:1:">>, S))
     || S <- [#{}, Data#{<<"head">> := Other}, Data#{<<"created_at">> := Now - 3600},
              Data#{<<"created_at">> := Now + 3600}, Data#{<<"branch">> := <<"develop">>},
              Data#{<<"learner">> := Learner#{<<"source_commit">> := Other}},
              Data#{<<"learner">> := Learner#{<<"ready">> := false}},
              Data#{<<"unavailable">> := [<<"learner">>]}, Data#{<<"modules">> := []},
              Data#{<<"unavailable">> := [<<"modules:erm">>]}]].

reject_untrusted_text_test() ->
    [?assertEqual([], hints(item(), Text, snapshot()))
     || Text <- [<<>>, null, <<"try erm_panel.erl:17: please">>, <<"erm_panel">>,
                 <<"/tmp/erm_panel.erl:17:">>, <<"apps/erm/../erm_panel.erl:2:">>,
                 <<"missing.erl:1:">>, <<"other:foo...*failed*">>, <<"erm_panel.erl:1", 255>>,
                 <<"erm_panel.erl:1:\n", 16#E2, 16#82>>]].
