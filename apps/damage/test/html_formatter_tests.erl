-module(html_formatter_tests).
-include_lib("eunit/include/eunit.hrl").

readable_rows_test() ->
    Html = render([
        {feature, {<<"Café & tea"/utf8>>, 1, [{1, <<"@api">>}, {1, <<"@docs">>}], <<"Intro">>}},
        {scenario, {<<"Visit <home>">>, 2, []}},
        {step, {given_keyword, 3, ["I connect to", <<"example.org">>], <<>>, #{}, success}},
        {step, {<<"When">>, 4, <<"I send \"a\"">>, <<"one\ntwo">>, #{}, dry}},
        {step, {but_keyword, 5, "do not retry", [], #{}, skip}}
    ]),
    ?assertEqual(
        unicode:characters_to_binary([
            "<tr data-report=\"2\"><td>Feature</td><td>Café &amp; tea</td><td>@api, @docs</td>",
            "<td>1</td><td>Intro</td></tr>\n",
            "<tr data-report=\"2\"><td>Scenario</td><td>Visit &lt;home&gt;</td><td></td>",
            "<td>2</td><td></td></tr>\n",
            "<tr data-report=\"2\"><td>Given</td><td>I connect to example.org</td><td></td>",
            "<td>3</td><td>success</td></tr>\n",
            "<tr data-report=\"2\"><td>When</td><td>I send &quot;a&quot;</td><td>one\ntwo</td>",
            "<td>4</td><td>dry</td></tr>\n",
            "<tr data-report=\"2\"><td>But</td><td>do not retry</td><td></td>",
            "<td>5</td><td>skip</td></tr>\n"
        ]),
        Html
    ).

feature_description_test() ->
    Lines = [
        <<"🧪 End-to-End BDD: L402 → NIP-47"/utf8>>,
        <<>>,
        <<"What this test does">>,
        <<"Mint <NWC> & pay">>
    ],
    Html = render([
        {feature, {<<"Payment">>, 1, [], Lines}},
        {feature, {<<"Single">>, 2, [], "Café"}},
        {feature, {<<"Empty">>, 3, [], []}}
    ]),
    contains(Html, <<
        "<td>🧪 End-to-End BDD: L402 → NIP-47\n\n"/utf8,
        "What this test does\nMint &lt;NWC&gt; &amp; pay</td>"
    >>),
    contains(Html, <<"<td>2</td><td>Café</td>"/utf8>>),
    contains(Html, <<"<td>3</td><td></td>">>).

diagnostics_test() ->
    Context = #{access_token => <<"private-value">>, internal => <<"never-publish">>},
    Rows = [[<<"name">>, <<"value">>], [<<"token">>, <<"private-value">>]],
    Html = render([
        {step, {then_keyword, 7, <<"Check <value>">>, Rows, Context,
            {fail, <<"Expected 'ok'\nGot </pre>private-value">>}}},
        {print, {<<"And">>, 8, <<"show">>, <<"<b>private-value</b>">>, Context, success}},
        {error, {9, ["Invalid ", <<"<input>">>]}}
    ]),
    contains(Html, <<"| name | value |\n| token | XX-REDACTED-XX |">>),
    contains(Html, <<"<td>fail</td></tr>\n<tr class='failure'>">>),
    contains(Html, <<"<pre>Expected &#39;ok&#39;\nGot &lt;/pre&gt;XX-REDACTED-XX</pre>">>),
    contains(Html, <<"<td>&lt;b&gt;XX-REDACTED-XX&lt;/b&gt;</td>">>),
    contains(Html, <<"<td>Error</td><td>Invalid &lt;input&gt;</td><td></td><td>9</td><td>fail</td>">>),
    ?assertEqual(nomatch, binary:match(Html, [<<"private-value">>, <<"never-publish">>])).

stream_and_summary_test() ->
    Html = render([
        {stdout, <<"</code><script>">>},
        {stderr, <<"⚠ & error"/utf8>>},
        {stdout, <<255, 254, 60, 62>>},
        {summary, #{
            report_dir => <<"<script>">>, run_id => <<"id">>,
            public_key => <<"ak_test">>, feature_hash => <<"cid">>,
            result => {bad_result, <<"<script>">>}, cost => 42
        }}
    ]),
    contains(Html, <<"<code class='stdout'>&lt;/code&gt;&lt;script&gt;</code>">>),
    contains(Html, <<"<code class='stderr'>⚠ &amp; error</code>"/utf8>>),
    contains(Html, <<"Report: &lt;script&gt;<br>">>),
    contains(Html, <<"Cost hits: 42<br>">>),
    ?assertEqual(nomatch, binary:match(Html, <<"<script>">>)),
    ?assertEqual(Html, unicode:characters_to_binary(Html)).

contains(Html, Expected) ->
    ?assertNotEqual(nomatch, binary:match(Html, Expected)).

render(Events) ->
    Path = filename:join(os:getenv("TMPDIR", "/tmp"),
        "damage-html-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
    try
        lists:foreach(
            fun({Type, Value}) -> ok = html_formatter:format(#{output => Path}, Type, Value) end,
            Events
        ),
        {ok, Html} = file:read_file(Path),
        Html
    after
        file:delete(Path)
    end.
