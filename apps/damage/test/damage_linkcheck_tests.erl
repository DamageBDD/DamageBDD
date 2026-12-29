-module(damage_linkcheck_tests).
-include_lib("eunit/include/eunit.hrl").

-define(ORIGIN, <<"https://site.example">>).
-define(NO_BROKEN, ["there should be no broken links"]).

html(B) -> response(200, [{<<"Content-Type">>, <<"text/html; charset=utf-8">>}], B).
response(S, H, B) -> {ok, #{status => S, headers => H, body => B}}.
status(S) -> response(S, [], <<>>).
redirect(To) -> response(302, [{<<"Location">>, To}], <<>>).

crawl(Pages, D, L) -> crawl(<<"/">>, Pages, D, L).
crawl(Path, Pages, D, L) ->
    {ok, Opts} = damage_linkcheck:options(Path, D, L),
    {ok, Target} = damage_monitor_target:parse_url(?ORIGIN),
    put(requested, []),
    Fetch = fun(P, Left) ->
        ?assert(Left > 0 andalso Left =< 60000),
        ?assertNot(lists:member(P, get(requested))),
        put(requested, [P | get(requested)]),
        maps:get(P, Pages)
    end,
    Result = damage_linkcheck:check(Target, Opts, Fetch),
    Requests = lists:reverse(erase(requested)),
    ?assertEqual(length(Requests), maps:get(requests, Result)),
    ?assert(length(Requests) =< L),
    {Requests, Result}.

assertion(R) ->
    steps_linkcheck:step([], #{link_check => R}, <<"Then">>, 4, ?NO_BROKEN, []).

nested_failure_and_depth_test() ->
    Pages = #{<<"/">> => html(<<"<a href='docs/'>Docs</a><a href='/docs/#header'>">>),
        <<"/docs/">> => html(<<"<a href='../'>home</a><area href='./gone'>">>),
        <<"/docs/gone">> => status(404)},
    ?assertMatch({[<<"/">>], #{complete := true}}, crawl(Pages, 0, 1)),
    {[<<"/">>, <<"/docs/">>], Shallow} = crawl(Pages, 1, 2),
    ?assertNot(maps:is_key(fail, assertion(Shallow))),
    {_, R} = crawl(Pages, 2, 3),
    ?assertMatch(#{requests := 3, complete := true, broken_count := 1, broken := [
        #{reason := 404, source := <<"https://site.example/docs/">>,
          url := <<"https://site.example/docs/gone">>}]}, R),
    ?assertMatch(#{fail := <<"Link check", _/binary>>}, assertion(R)).

origin_and_canonicalization_test() ->
    B = <<"<a href='//SITE.EXAMPLE:443/path#one'><a href='https://site.example/path#two'>"
        "<a href='sub/../%70ath'><a href='/path'><a href='https://site.example.evil/'>"
        "<a href='http://site.example/path'><a href='//site.example:8443/'>"
        "<a href='//other.example/'><a href='javascript:void(0)'><a href='mailto:a@x'>"
        "<a href='tel:123'><a href='#local'><a href=''>">>,
    ?assertMatch({[<<"/">>, <<"/path">>], #{skipped := 9, broken_count := 0}},
        crawl(#{<<"/">> => html(B), <<"/path">> => status(204)}, 2, 2)).

query_and_base_test() ->
    Pages = #{<<"/guide/start">> => html(<<"<base href='../docs/'><a href='index?x=1&amp;y=2'>"
        "<a href='index?x=1&amp;y=2#dup'><a href='index?x=3'>">>),
        <<"/docs/index?x=1&y=2">> => html(<<"<a href='?secret=HIDDEN'>">>),
        <<"/docs/index?x=3">> => status(204),
        <<"/docs/index?secret=HIDDEN">> => response(500, [], <<"PRIVATE BODY">>)},
    {P, R} = crawl(<<"/guide/start">>, Pages, 2, 8),
    ?assertEqual([<<"/guide/start">>, <<"/docs/index?x=1&y=2">>,
        <<"/docs/index?x=3">>, <<"/docs/index?secret=HIDDEN">>], P),
    ?assertMatch(#{broken := [#{source := <<"https://site.example/docs/index?[redacted]">>,
        url := <<"https://site.example/docs/index?[redacted]">>, reason := 500}]}, R),
    ?assertEqual(nomatch, binary:match(term_to_binary(assertion(R)),
        [<<"HIDDEN">>, <<"PRIVATE BODY">>, <<"x=1">>])).

external_base_test() ->
    Pages = #{<<"/">> => html(<<"<base href='https://outside.example/'><a href='/skip'>"
        "<a href='relative'><a href='https://site.example/here'>">>), <<"/here">> => status(204)},
    ?assertMatch({[<<"/">>, <<"/here">>], #{skipped := 2, broken_count := 0}}, crawl(Pages, 2, 5)).

redirect_to_already_queued_page_test() ->
    Pages = #{<<"/">> => html(<<"<a href='/a'><a href='/b'>">>),
        <<"/a">> => html(<<"<a href='/final/'>">>),
        <<"/b">> => redirect(<<"final/">>),
        <<"/final/">> => html(<<"<a href='deep'>">>), <<"/final/deep">> => status(410)},
    {P, R} = crawl(Pages, 2, 5),
    ?assertEqual([<<"/">>, <<"/a">>, <<"/b">>, <<"/final/">>, <<"/final/deep">>], P),
    ?assertMatch(#{redirects := 1, complete := true, broken := [#{reason := 410}]}, R).

redirect_safety_test() ->
    Pages = #{<<"/">> => html(<<"<a href=/bad><a href=/loop><a href=/away>">>),
        <<"/bad">> => status(301), <<"/loop">> => redirect(<<"/again">>),
        <<"/again">> => redirect(<<"/loop">>),
        <<"/away">> => redirect(<<"//outside.example/path?secret=HIDDEN">>)},
    {_, R} = crawl(Pages, 1, 10),
    ?assertMatch(#{complete := true, requests := 5, broken_count := 3,
        broken := [#{reason := invalid_redirect}, #{reason := redirect_loop},
            #{reason := external_redirect}]}, R),
    ?assertEqual(nomatch, binary:match(term_to_binary(R), <<"HIDDEN">>)).

redirect_hop_limit_test() ->
    Pages = maps:from_list([{<<"/", N>>, redirect(<<"/", (N+1)>>)} || N <- lists:seq($0, $5)]),
    ?assertMatch({_, #{requests := 6, broken := [#{reason := redirect_limit}]}},
        crawl(<<"/0">>, Pages, 2, 10)).

limit_is_not_success_test() ->
    Pages = #{<<"/">> => html(<<"<a href=/one><a href=/two>">>), <<"/one">> => status(204)},
    {_, R} = crawl(Pages, 1, 2),
    ?assertMatch(#{requests := 2, broken_count := 0, complete := false, incomplete := request_limit}, R),
    ?assert(maps:is_key(fail, assertion(R))),
    ?assertMatch({_, #{requests := 1, complete := false, incomplete := request_limit}},
        crawl(#{<<"/">> => redirect(<<"/two">>)}, 0, 1)).

content_type_and_response_limits_test() ->
    Pdf = response(200, [{<<"content-type">>, <<"application/pdf">>}], <<"<a href=/trap>">>),
    ?assertMatch({_, #{complete := true, broken_count := 0}},
        crawl(#{<<"/">> => html(<<"<a href=/pdf>">>), <<"/pdf">> => Pdf}, 2, 3)),
    lists:foreach(fun({Page, Why}) ->
        {_, R} = crawl(#{<<"/">> => Page}, 1, 4),
        ?assertMatch(#{complete := false, incomplete := Why}, R),
        ?assert(maps:is_key(fail, assertion(R)))
    end, [{Pdf, non_html_seed}, {html(<<"<a href='unterminated">>), malformed_html},
        {html(binary:copy(<<"<a href='/'>">>, 2049)), too_many_links},
        {{error, response_too_large}, response_too_large},
        {response(200, [{<<"content-type">>, <<"text/html">>},
            {<<"content-encoding">>, <<"gzip">>}], <<>>), unsupported_encoding}]).

malformed_and_transport_errors_test() ->
    Pages = #{<<"/">> => html(<<"<a href='/bad%0D%0Avalue'><a href='https://user:HIDDEN@site.example/'>"
        "<a href='/timeout'><a href='/ok'>">>),
        <<"/timeout">> => {error, {timeout, <<"HIDDEN">>}}, <<"/ok">> => status(204)},
    {_, R} = crawl(Pages, 1, 6),
    ?assertMatch(#{requests := 3, broken_count := 3, broken := [#{reason := invalid_url},
        #{reason := invalid_url}, #{reason := network_or_tls_error}]}, R),
    ?assertEqual(nomatch, binary:match(term_to_binary(R), <<"HIDDEN">>)).

bounded_findings_test() ->
    {_, R} = crawl(#{<<"/">> => html(binary:copy(<<"<a href='%ZZ'>">>, 100))}, 1, 5),
    ?assertEqual(100, maps:get(broken_count, R)),
    ?assertEqual(25, length(maps:get(broken, R))).

step_routing_and_dry_cost_test() ->
    Tokens = damage_step_tokenizer:tokenize(
        <<"I recursively check links from \"/\" to depth \"2\" with at most \"12\" requests">>),
    ?assert(steps_linkcheck:matches_step(Tokens)),
    ?assert(steps_linkcheck:matches_step(?NO_BROKEN)),
    ?assertNot(steps_linkcheck:matches_step(["I make a GET request to", "/"])),
    ?assertError(function_clause, steps_linkcheck:step_dry([], #{}, <<"When">>, 1, ["unrelated"], [])),
    Dry = steps_linkcheck:step_dry([], #{}, <<"When">>, 2, Tokens, []),
    One = steps_utils:step_dry([], #{}, <<"When">>, 2, Tokens, []),
    ?assertEqual(maps:get(step_spend, One) * 12, maps:get(step_spend, Dry)),
    ?assertEqual(Dry, steps_linkcheck:step([{dry_run, true}], #{}, <<"When">>, 2, Tokens, [])),
    ?assertNot(maps:is_key(link_check, Dry)),
    ?assertMatch(#{fail := _}, steps_linkcheck:step([], #{}, <<"Then">>, 3, ?NO_BROKEN, [])),
    ?assertMatch(#{fail := _}, steps_linkcheck:step([], #{}, <<"When">>, 2, Tokens, [])),
    ?assertMatch(#{fail := _}, steps_linkcheck:step_dry([{concurrency, 2}], #{}, <<"When">>, 2, Tokens, [])).

unsafe_parameters_and_stale_results_test() ->
    lists:foreach(fun({P, D, L}) ->
        Parts = ["I recursively check links from", P, "to depth", D, "with at most", L, "requests"],
        Bad = steps_linkcheck:step_dry([], #{link_check => stale}, <<"When">>, 2, Parts, []),
        ?assert(maps:is_key(fail, Bad)),
        ?assertNot(maps:is_key(link_check, Bad))
    end, [{"/", -1, 2}, {"/", 9, 2}, {"/", "1.5", 4}, {"/", 1, 0}, {"/", 1, 201},
        {"https://other.example/", 1, 2}, {"//bad/", 1, 2}, {"/\\bad", 1, 2}, {"/x%0a", 1, 2}]),
    ?assertMatch({ok, _}, damage_linkcheck:options(<<"/docs">>, <<"8">>, <<"200">>)),
    ?assertEqual({error, monitor_target_not_authorized},
        damage_linkcheck:run(<<"https://site.example/">>, undefined, #{})).

catalog_test() ->
    M = steps_linkcheck,
    {M, Beam, _} = code:get_object_code(M),
    {ok, {M, Md5}} = beam_lib:md5(Beam),
    {ok, {M, [{abstract_code, {raw_abstract_v1, Forms}}]}} = beam_lib:chunks(Beam, [abstract_code]),
    Catalog = #{steps => damage_bdd_catalog:from_forms(<<"steps_linkcheck">>, Md5, Forms)},
    ?assertMatch([_], damage_bdd_catalog:matches(Catalog, <<"When">>, damage_step_tokenizer:tokenize(
        <<"I recursively check links from \"/\" to depth \"2\" with at most \"50\" requests">>))),
    ?assertMatch([_], damage_bdd_catalog:matches(Catalog, <<"Then">>, ?NO_BROKEN)).

cached_redirect_suffix_test() ->
    Tail = maps:from_list([{<<"/", N>>, redirect(<<"/", (N + 1)>>)} || N <- lists:seq($1, $6)]),
    Pages = Tail#{<<"/7">> => status(204)},
    lists:foreach(fun(Links) ->
        {_, R} = crawl(Pages#{<<"/">> => html(Links)}, 1, 10),
        ?assertMatch(#{requests := 8, redirects := 6,
            broken := [#{reason := redirect_limit}]}, R)
    end, [<<"<a href=/2><a href=/1>">>, <<"<a href=/1><a href=/2>">>]).

space_and_utf8_test() ->
    B = <<"<base href='#top'><a href='caf", 16#e9/utf8, " menu'>"
        "<a href='/caf%C3%A9%20menu#chapter'>">>,
    Pages = #{<<"/">> => html(B), <<"/caf%C3%A9%20menu">> => status(204)},
    ?assertMatch({_, #{requests := 2, complete := true, broken_count := 0}}, crawl(Pages, 2, 5)).

reject_ambiguous_paths_test() ->
    lists:foreach(fun(Path) ->
        ?assertMatch({error, _}, damage_linkcheck:options(Path, 1, 5))
    end, [<<"/double/..//other.org/test">>, <<"/%2e%2e//other.org">>, <<"/%5Cetc">>]),
    B = <<"<a href='/double/..//other.org/test'><a href='/bad%00'>">>,
    ?assertMatch({_, #{requests := 1, broken_count := 2}}, crawl(#{<<"/">> => html(B)}, 1, 5)).

unusable_headers_test() ->
    Invalid = response(200, [{<<"Content-Type">>, <<255,255>>}], <<"body">>),
    Partial = response(206, [{<<"Content-Type">>, <<"text/html">>}], <<"<a href=/skip>">>),
    ?assertMatch({_, #{complete := false, incomplete := non_html_seed}},
        crawl(#{<<"/">> => Invalid}, 1, 4)),
    ?assertMatch({_, #{complete := false, incomplete := partial_html}},
        crawl(#{<<"/">> => Partial}, 1, 4)).

oversize_reports_incomplete_without_leaks_test() ->
    Pages = #{<<"/">> => html(<<"<a href='/large?token=HIDDEN'>">>),
        <<"/large?token=HIDDEN">> => {error, response_too_large}},
    {_, R} = crawl(Pages, 2, 5),
    ?assertMatch(#{complete := false, stopped_at := <<"https://site.example/large?[redacted]">>,
        broken_count := 0, incomplete := response_too_large}, R),
    ?assertEqual(nomatch, binary:match(term_to_binary(assertion(R)), <<"HIDDEN">>)).
