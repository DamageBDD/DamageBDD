-module(damage_link_html_tests).
-include_lib("eunit/include/eunit.hrl").

tags_and_first_base_test() ->
    Html = <<"<a hReF = '/first'>First</a><base target='_blank'>"
        "<BASE HREF=/dir/><base href='/later/'><AREa\nhref\t=\f\"path?a=b>c\" />"
        "<a data-href='fake' href=../real#part href=ignored><a href=''>">>,
    ?assertEqual({ok, <<"/dir/">>, [<<"/first">>, <<"path?a=b>c">>, <<"../real#part">>, <<>>]},
        damage_link_html:links(Html, 4)).

ignores_non_navigation_and_quoted_text_test() ->
    Html = <<"<!doctype html><!-- <a href='comment'> -->"
        "<div data='> <a href=fake>'><a hreflang='fr' data-href='fake'>"
        "<img src='/image'><link href='/css'><abbr href='/abbr'><a:attr href='no'>"
        "1 < 2 <a title='href=wrong' href=right>">>,
    ?assertEqual({ok, undefined, [<<"right">>]}, damage_link_html:links(Html, 1)).

skips_raw_text_test() ->
    Html = <<"<SCriPT>\"</scripture><a href=fake>\"</sCript >"
        "<style>.a{content:'<a href=fake>'}</style><textarea><base href=/fake></textarea>"
        "<title><a href=fake></title><iframe><a href=fake></iframe><a href=real>">>,
    ?assertEqual({ok, undefined, [<<"real">>]}, damage_link_html:links(Html, 1)).

entities_are_decoded_once_test() ->
    Html = <<"<base href='&sol;docs&#x2F;'><a href='?a=1&amp;b=2&#38;c=&#X1f41d;'>"
        "<a href='&amp;lt;&quot;&apos;&unknown;&x=y&'><area href='&#xZZ;&amp;'/>">>,
    ?assertEqual({ok, <<"/docs/">>, [<<"?a=1&b=2&c=", 16#1f41d/utf8>>,
        <<"&lt;\"'&unknown;&x=y&">>, <<"&#xZZ;&">>]}, damage_link_html:links(Html, 3)).

link_limit_test() ->
    ?assertEqual({ok, undefined, []}, damage_link_html:links(<<"<a name='x'>">>, 0)),
    ?assertEqual({error, too_many_links}, damage_link_html:links(<<"<a href=x><a href=x>">>, 1)),
    ?assertEqual({error, too_many_links}, damage_link_html:links(<<"<area href=''>">>, 0)).

unterminated_input_test() ->
    lists:foreach(fun(Html) ->
        ?assertEqual({error, malformed_html}, damage_link_html:links(Html, 10))
    end, [<<"<a href=\"unfinished>">>, <<"<!--open">>, <<"<script>fake">>, <<"<a href">>]).
