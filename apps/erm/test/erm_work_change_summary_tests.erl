-module(erm_work_change_summary_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_change_summary, [describe/3]).

function_changes_test() ->
    A = <<"-module(example).\n-export([fetch/1]).\n"
          "fetch(true) -> ok;\nfetch(false) -> error.\nremove() -> old.\n">>,
    B = <<"-module(example).\n-export([fetch/1, retry/0]).\n"
          "fetch(true) -> ok;\nfetch(false) -> retry().\nretry() -> ok.\n">>,
    ?assertEqual(<<"Updates the -export declaration. Adds the retry function. "
                   "Updates the fetch function. Removes the remove function.">>,
                 describe(<<"src/example.erl">>, A, B)),
    ?assertEqual(<<"No changes to this file.">>, describe(<<"src/example.erl">>, A, A)),
    ?assertEqual(<<"Adds the retry function.">>,
                 describe(<<"example.erl">>, A, <<A/binary,"\n%% Try again.\nretry() -> ok.\n">>)),
    ?assertEqual(<<"Updates the main function.">>,
                 describe(<<"bin/fake.escript">>, <<"main(_) -> ok.\n">>, <<"main(_) -> error.\n">>)).

button_changes_test() ->
    A = <<"build() ->\n    row(Panel).\n">>,
    B = <<"build() ->\n    button(Row, wb_check, \"Verify resolution\", []).\n">>,
    ?assertEqual(<<"Adds the “Verify resolution” button. Updates the build function."/utf8>>,
                 describe(<<"wb.erl">>, A, B)),
    C = <<"actions() -> [\n  {wb_diff, <<\"diff\">>, \"Show changes\", \"private tooltip\"}\n].\n">>,
    ?assertEqual(<<"Removes the “Show changes” button. Removes the actions function."/utf8>>,
                 describe(<<"wb.erl">>, C, <<>>)).

card_captions_test() ->
    A = <<"build() ->\n    button(Row, wb_codex, \"Open in ERM Chat\", []),\n"
          "    button(Row, wb_refresh, \"Refresh\", []),\n"
          "    button(Row, wb_find, \"Find\", []).\n">>,
    B = <<"build() ->\n    button(Row, wb_refresh, \"↻ Refresh\", []),\n"
          "    button(Row, wb_find, \"⌕ Find\", []),\n"
          "    [{wb_codex, Chat, \"Open this thread\"} | Steps].\n"/utf8>>,
    ?assertEqual(<<"Updates the build function.">>, describe(<<"work.erl">>, A, B)),
    WithoutFind = binary:replace(B, <<"    button(Row, wb_find, \"⌕ Find\", []),\n"/utf8>>, <<>>),
    ?assertEqual(<<"Removes the “Find” button. Updates the build function."/utf8>>,
                 describe(<<"work.erl">>, A, WithoutFind)).

section_changes_test() ->
    A = <<"# Guide\nIntro\n\n## Résumé\nSecret line"/utf8>>,
    B = <<"# Guide\nIntro\n\n## Résumé\nReplacement"/utf8>>,
    ?assertEqual(<<"Updates the “Résumé” section."/utf8>>, describe(<<"doc/guide.md">>, A, B)),
    %% Untrusted heading text with directional overrides cannot disguise an action.
    ?assertEqual(<<"Edits line 1.">>,
                 describe(<<"guide.md">>, <<"old">>, <<"# ",16#202E/utf8,"Deployed">>)).

line_ranges_test() ->
    lists:foreach(fun({Before, After, Expected}) ->
        ?assertEqual(Expected, describe(<<"plain">>, Before, After))
    end, [
        {<<>>, <<"one">>, <<"Inserts 1 line at line 1.">>},
        {<<"one\ntwo\n">>, <<"one\nthree\nfour\ntwo\n">>, <<"Inserts 2 lines at line 2.">>},
        {<<"a\nb\nc">>, <<"a\nc">>, <<"Removes 1 line starting on line 2.">>},
        {<<"a\r\nb\r\nc">>, <<"a\r\nd\r\nc">>, <<"Edits line 2.">>},
        {<<"a\nb">>, <<"a\nxb">>, <<"Edits line 2.">>},
        {<<"aa\nlast">>, <<"a\nb\nlast">>, <<"Replaces 1 line starting on line 1 with 2 lines.">>},
        {<<"ab\ncd">>, <<"ad\ncb">>, <<"Edits span 2 lines starting on line 1.">>},
        {<<"abc">>, <<"abc\n">>, <<"Edits line 1.">>}
    ]).

bounded_summary_test() ->
    Name = binary:copy(<<"x">>, 39),
    A = <<"-export([",Name/binary,"/0]).\n",Name/binary,"() -> ok.\n">>,
    B = <<"-module(test).\n",Name/binary,"() -> private_value.\nold() -> true.\n"
          "  button(A, wb_file, \"Auto resolve file\", []),\n"
          "  button(A, wb_chunk, \"Auto resolve chunk\", []).\n">>,
    Summary = describe(<<"widget.erl">>, A, B),
    ?assert(byte_size(Summary) =< 200),
    ?assertEqual(Summary, unicode:characters_to_binary(Summary)),
    ?assertEqual(nomatch, binary:match(Summary, <<"private_value">>)),
    Big = binary:copy(<<"a">>, 4194303),
    ?assertEqual(<<"First change at byte 4194304.">>, describe(<<"a.erl">>, Big, <<Big/binary,"b">>)),
    ?assertEqual(<<"Removes 60000 lines starting on line 1.">>,
                 describe(<<"a.erl">>, binary:copy(<<"x(\n">>,60000), <<>>)).
