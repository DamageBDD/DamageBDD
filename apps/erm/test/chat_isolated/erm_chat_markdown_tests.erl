-module(erm_chat_markdown_tests).
-include_lib("eunit/include/eunit.hrl").

block_structure_test() ->
    Text = <<"# Heading\n\nA **bold** paragraph.\nSecond line.\n\n- Bullet\n2. Numbered\n\n> First\n> Second\n\n---\n">>,
    [Heading, Paragraph, Bullet, Numbered, Quote, Rule] = erm_chat_markdown:blocks(Text),
    ?assertMatch(#{kind := heading, level := 1, text := <<"Heading">>}, Heading),
    ?assertMatch(#{kind := paragraph, markup := <<"A <b>bold</b> paragraph.\nSecond line.">>}, Paragraph),
    ?assertMatch(#{kind := list_item, marker := <<226,128,162>>, text := <<"Bullet">>}, Bullet),
    ?assertMatch(#{kind := list_item, marker := <<"2.">>, text := <<"Numbered">>}, Numbered),
    ?assertMatch(#{kind := quote, text := <<"First\nSecond">>}, Quote),
    ?assertEqual(#{kind => rule, text => <<>>}, Rule).

plain_text_keeps_literal_markup_entities_and_code_test() ->
    Blocks = erm_chat_markdown:blocks(<<"# **Hello**\n\n<b> &lt; 'x' \"y\"\n\n~~~sh\necho '<b>&amp;'\n~~~">>),
    ?assertEqual(<<"Hello\n<b> &lt; 'x' \"y\"\necho '<b>&amp;'\n">>, erm_chat_markdown:plain(Blocks)).

code_preserves_original_text_test() ->
    [Code] = erm_chat_markdown:blocks(<<"```erlang\r\nfoo() -> <<\"<b>&\">>.\r\n  indented\r\n```\r\n">>),
    ?assertEqual(#{kind => code, lang => <<"erlang">>,
                   text => <<"foo() -> <<\"<b>&\">>.\r\n  indented\r\n">>}, Code),
    ?assertNot(maps:is_key(markup, Code)).

unterminated_fence_test() ->
    [Code] = erm_chat_markdown:blocks(<<"~~~python\nprint('hello')\nlast line">>),
    ?assertEqual(false, maps:get(closed, Code)),
    ?assertEqual(<<"print('hello')\nlast line">>, maps:get(text, Code)),
    ?assertEqual(<<"python">>, maps:get(lang, Code)).

fence_length_and_type_test() ->
    [Code] = erm_chat_markdown:blocks(<<"````text\n```\n~~~\n````\n">>),
    ?assertEqual(<<"```\n~~~\n">>, maps:get(text, Code)).

untrusted_markup_is_escaped_test() ->
    Input = <<"<span font='900'>hello & \"world\"</span> **<b>bold</b>**">>,
    Expected = <<"&lt;span font=&apos;900&apos;&gt;hello &amp; &quot;world&quot;&lt;/span&gt; <b>&lt;b&gt;bold&lt;/b&gt;</b>">>,
    ?assertEqual(Expected, erm_chat_markdown:inline(Input)).

inline_code_and_emphasis_test() ->
    ?assertEqual(<<"<b>strong</b> and <i>em</i>; <tt>&lt;**raw**&gt;</tt>">>,
                 erm_chat_markdown:inline(<<"**strong** and *em*; `<**raw**>`">>)),
    ?assertEqual(<<"<b>outer <i>inner</i></b>">>,
                 erm_chat_markdown:inline(<<"**outer _inner_**">>)).

links_are_visible_inert_text_test() ->
    ?assertEqual(<<"Docs (https://example.com/?a=1&amp;b=2)">>,
                 erm_chat_markdown:inline(<<"[Docs](https://example.com/?a=1&b=2)">>)),
    ?assertEqual(<<"&lt;link&gt; (javascript:alert(1))">>,
                 erm_chat_markdown:inline(<<"[<link>](javascript:alert(1))">>)),
    ?assertEqual(nomatch, binary:match(erm_chat_markdown:inline(<<"[Go](file:///etc/passwd)">>), <<"<a">>)).

unicode_is_preserved_test() ->
    Input = unicode:characters_to_binary(["Hello ", 16#1F680, " — മലയാളം **café**"]),
    Expected = unicode:characters_to_binary(["Hello ", 16#1F680, " — മലയാളം <b>café</b>"]),
    ?assertEqual(Expected, erm_chat_markdown:inline(Input)),
    [#{text := Input}] = erm_chat_markdown:blocks(Input).

invalid_utf8_is_repaired_test() ->
    ?assertEqual(<<"a",239,191,189,"b",239,191,189>>, erm_chat_markdown:inline(<<"a",255,"b",226,130>>)),
    ?assertEqual(<<>>, erm_chat_markdown:inline(#{unexpected => term})),
    ?assertEqual(<<"ok",239,191,189,"end">>, erm_chat_markdown:inline([$o,$k,16#110000,$e,$n,$d])).

document_block_bound_test() ->
    Many = iolist_to_binary(lists:duplicate(400, <<"# Heading\n\n">>)),
    Blocks = erm_chat_markdown:blocks(Many),
    ?assertEqual(300, length(Blocks)),
    ?assertMatch(#{kind := paragraph}, lists:last(Blocks)),
    ?assertNotEqual(nomatch, binary:match(maps:get(text, lists:last(Blocks)), <<"truncated">>)).

document_byte_bound_test() ->
    Text = binary:copy(<<"x">>, 1048577),
    [First, Notice] = erm_chat_markdown:blocks(Text),
    ?assertEqual(1048576, byte_size(maps:get(text, First))),
    ?assertNotEqual(nomatch, binary:match(maps:get(text, Notice), <<"truncated">>)).

nested_chardata_bound_test() ->
    Input = [<<"start ">>, [binary:copy(<<"x">>, 1048576)], <<" ignored tail">>],
    [First, Notice] = erm_chat_markdown:blocks(Input),
    ?assertEqual(1048576, byte_size(maps:get(text, First))),
    ?assertNotEqual(nomatch, binary:match(maps:get(text, Notice), <<"truncated">>)).

adversarial_unclosed_links_remain_linear_test_() ->
    {timeout, 10, fun() ->
        Input = binary:copy(<<"[">>, 1048576),
        ?assertEqual(Input, erm_chat_markdown:inline(Input))
    end}.

malformed_markdown_is_literal_test() ->
    ?assertEqual(<<"[unfinished and **missing *things">>,
                 erm_chat_markdown:inline(<<"[unfinished and **missing *things">>)),
    ?assertEqual(<<"&amp;lt;b&amp;gt;">>, erm_chat_markdown:inline(<<"&lt;b&gt;">>)).

backslash_only_escapes_punctuation_test() ->
    ?assertEqual(<<"literal *stars* and C:\\Users\\steven">>,
                 erm_chat_markdown:inline(<<"literal \\*stars\\* and C:\\Users\\steven">>)).

xml_controls_are_replaced_for_markup_test() ->
    ?assertEqual(<<"a",239,191,189,"b",239,191,189,"c\t\n">>,
                 erm_chat_markdown:inline(<<"a",0,"b",1,"c\t\n">>)).
