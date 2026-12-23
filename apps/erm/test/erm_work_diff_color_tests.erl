-module(erm_work_diff_color_tests).
-include_lib("eunit/include/eunit.hrl").
-import(erm_work_diff_color,[markup/1]).

chunk_diff_test() ->
    Old = <<"before\n+++ unchanged\n">>,
    New = <<"after\n+++ unchanged\n">>,
    {complete,Text} = erm_work_line_diff:preview(Old, New),
    M = round_trip(Text),
    [Header,Minus,Plus,Context,<<>>] = binary:split(M, <<"\n">>, [global]),
    contains(Header, <<"#C4E2FF">>),
    contains(Minus, <<"#FFC0BD">>),
    contains(Minus, <<">    1       - before</span>">>),
    contains(Plus, <<"#ABF5CD">>),
    contains(Plus, <<">          1 + after</span>">>),
    contains(Context, <<">    2     2 </span>  +++ unchanged">>),
    ?assertEqual(nomatch, binary:match(Context, <<"#ABF5CD">>)).

wide_chunk_diff_test() ->
    Main = <<(binary:copy(<<"\n">>,99999))/binary,"old\n">>,
    {file,complete,Text} = erm_work_line_diff:chunk_preview(Main,<<"new\n">>,<<"old\n">>,<<"new\n">>),
    M = round_trip(Text),
    contains(M, <<"#C4E2FF">>),
    contains(M, <<"#FFC0BD">>),
    contains(M, <<"#ABF5CD">>).

git_diff_test() ->
    Text = erm_work_patch_view:number(
        <<"diff --git a/source b/source\r\n--- a/source\r\n+++ b/source\r\n"
          "@@ -99999,2 +10,2 @@\r\n shared\r\n-old\r\n+new">>),
    M = round_trip(Text),
    contains(M, <<"@@ -99999,2 +10,2 @@&#13;</span>">>),
    contains(M, <<">100000        -old&#13;</span>">>),
    contains(M, <<">           11 +new</span>">>),
    ?assertEqual(1, length(binary:matches(M, <<"#FFC0BD">>))),
    ?assertEqual(1, length(binary:matches(M, <<"#ABF5CD">>))).

untrusted_text_test() ->
    Text = <<"          7 + </span><a href=\"x\">x</a> &amp; &#13; ' >\r\n"
             "\tλ\r<markup>\n\n"/utf8>>,
    M = round_trip(Text),
    contains(M, <<"&lt;/span&gt;&lt;a href=&quot;x&quot;&gt;">>),
    contains(M, <<"&amp;amp; &amp;#13; &apos; &gt;&#13;</span>\n">>),
    ?assertEqual(nomatch, binary:match(M, [<<"<a ">>,<<"<markup>">>,<<"\r">>])).

fallback_test() ->
    ?assertEqual(<<>>,markup(<<>>)),
    lists:foreach(fun(Text) -> ?assertEqual(plain,markup(Text)) end,
        [<<0>>, <<16#1B>>, <<16#FFFF/utf8>>, <<255>>, <<16#C3>>,
         binary:copy(<<"\n">>,8193), binary:copy(<<"a">>,262145)]),
    ?assert(is_binary(markup(binary:copy(<<"x">>,262144)))).

contains(Text, Part) -> ?assertNotEqual(nomatch,binary:match(Text,Part)).

%% Decode in one pass (ampersand last) so a literal entity in the source
%% is still displayed literally after removing the trusted color spans.
round_trip(Text) ->
    M = markup(Text),
    ?assert(is_binary(M)),
    NoTags = re:replace(M, <<"</?span[^>]*>">>, <<>>, [global,{return,binary}]),
    Decoded = lists:foldl(fun({From,To},Acc) -> binary:replace(Acc,From,To,[global]) end,
        NoTags, [{<<"&lt;">>,<<"<">>},{<<"&gt;">>,<<">">>},{<<"&quot;">>,<<"\"">>},
                 {<<"&apos;">>,<<"'">>},{<<"&#13;">>,<<"\r">>},{<<"&amp;">>,<<"&">>}]),
    ?assertEqual(Text,Decoded),
    M.
