-module(ecai_merge_clauses_tests).
-include_lib("eunit/include/eunit.hrl").

f(B, L, R) ->
    ecai_merge_clauses:merge({function, f, 1}, B, L, R).

insert(Base, Extra) ->
    Anchor = <<"f(_) -> no.">>,
    binary:replace(Base, Anchor, <<Extra/binary, Anchor/binary>>).

simple(Extra) -> insert(<<"f(old) -> yes; f(_) -> no.">>, Extra).

same_anchor_test() ->
    B = simple(<<>>),
    X = <<"f(z) -> new; f(a) -> one; ">>,
    Y = <<"f(p) -> another; ">>,
    Expected = simple(<<Y/binary, X/binary>>),
    ?assertEqual({ok, Expected}, f(B, simple(X), simple(Y))),
    ?assertEqual({ok, Expected}, f(B, simple(Y), simple(X))).

fallback_only_test() ->
    B = <<"f(_) -> no.">>,
    X = <<"f(x) -> yes;\n">>,
    Y = <<"f(y) -> other;\n">>,
    ?assertEqual({ok, insert(B, <<X/binary,Y/binary>>)}, f(B, insert(B,X), insert(B,Y))).

guards_comments_and_nested_semicolons_test() ->
    Prefix = <<"%% héader\r\nf(x) -> case x of x -> ok; _ -> bad end; % end x\r\n"/utf8>>,
    Middle = <<"%% comment\r\nf(y) -> <<\";\">>;\r\n">>,
    Tail = <<"f(_) -> no.\r\n">>,
    X = <<"  %% new α\r\n  f(z) when false; false -> none;\r\n  f(z) -> yes;\r\n"/utf8>>,
    Y = <<"f(new) -> \"quoted ; text\";\r\n">>,
    Fun = fun(A, D) -> <<Prefix/binary,A/binary,Middle/binary,D/binary,Tail/binary>> end,
    ?assertEqual({ok, Fun(X,Y)}, f(Fun(<<>>,<<>>),Fun(X,<<>>),Fun(<<>>,Y))).

dashboard_test() ->
    B = <<"render_component(page, Ctx) -> render_tpl(?TPL(\"page.mustache\"), Ctx);\n"
          "render_component(admin, #{admin := true} = Ctx) -> show(Ctx);\n"
          "render_component(admin, _) -> <<>>;\n">>,
    X = <<"render_component(account, #{admin := true} = Ctx) -> show(Ctx);\n"
          "render_component(account, _) -> <<>>;\n">>,
    Y = <<"render_component(wallet, Ctx) -> render_tpl(?TPL(\"wallet.mustache\"), Ctx);\n">>,
    Fun = fun(Features) -> <<B/binary,Features/binary,"render_component(_, _) -> <<>>.">> end,
    K = {function,render_component,2},
    ?assertEqual({ok, Fun(<<X/binary,Y/binary>>)},
        ecai_merge_clauses:merge(K, Fun(<<>>), Fun(Y), Fun(X), trusted_dashboard_tpl)),
    ?assertEqual({conflict,unsupported}, ecai_merge_clauses:merge(K, Fun(<<>>), Fun(X), Fun(Y))),
    ?assertEqual({conflict,unsupported}, ecai_merge_clauses:merge(K, Fun(<<>>), Fun(X),
        Fun(<<"render_component(other, Ctx) -> ?TPL(Ctx);\n">>), trusted_dashboard_tpl)).

ordinary_function_test() ->
    ?assertEqual({conflict, unsupported}, f(<<"f(X) -> X.">>, <<"f(X) -> x.">>, <<"f(X) -> y.">>)),
    ?assertEqual({conflict, unsupported}, ecai_merge_clauses:merge({function,f,0},
        <<"f() -> #{}.">>, <<"f() -> #{a => 1}.">>, <<"f() -> #{b => 2}.">>)).

overlapping_insertions_test() ->
    L = simple(<<"f(x) -> yes; ">>),
    R = simple(<<"f('x') -> other; ">>),
    ?assertEqual({conflict,{overlapping_clause,{atom,x}}}, f(simple(<<>>), L, R)),
    ?assertMatch({conflict,_}, f(simple(<<>>), L, L)).

unsafe_test_() ->
    B = simple(<<>>),
    R = simple(<<"f(new) -> ok; ">>),
    [?_assertMatch({conflict,_}, f(B, L, R)) || L <- [
        simple(<<"f(old) -> altered; ">>),
        simple(<<"f(newer) -> 1; f(old) -> 2; ">>),
        simple(<<"f(alternate) -> 1; f(second) -> 2; f(alternate) -> 3; ">>),
        simple(<<"f(A) when is_atom(A) -> changed; ">>),
        simple(<<"f(#{key := K}) -> K; ">>),
        simple(<<"f(?UNKNOWN) -> yes; ">>),
        simple(<<"f(a) -> ?TPL(\"evil\"); ">>),
        simple(<<"f(b) -> ; ">>),
        <<"f(other) -> foo; f(_) -> no.">>,
        <<"f(old) -> yes; f(_) -> no; f(other) -> foo.">>,
        <<"f(old) -> yes; f(other) -> foo; f(_) -> modified.">>,
        <<"f(old) -> yes; f(other) -> foo; f(_) when true -> no.">>,
        <<"f(old) -> yes; f(other) -> foo; f(_) -> no. g() -> x.">>,
        <<"f(old) -> yes; f(other) -> foo; f(_) -> no.",255>>
    ]].

moved_existing_key_test() ->
    B = <<"f(x) -> 1; f(y) -> 2; f(_) -> no.">>,
    L = <<"f(y) -> 2; f(x) -> 1; f(_) -> no.">>,
    ?assertMatch({conflict,_}, f(B, L, insert(B, <<"f(b) -> ab; ">>))).

three_sessions_any_order_test() ->
    Base = simple(<<>>),
    A = simple(<<"f(a) -> 1; ">>),
    B = simple(<<"f(b) -> 2; ">>),
    C = simple(<<"f(c) -> 3; ">>),
    Goal = simple(<<"f(a) -> 1; f(b) -> 2; f(c) -> 3; ">>),
    lists:foreach(fun([X,Y,Z]) ->
        {ok, XY} = f(Base,X,Y),
        ?assertEqual({ok, Goal}, f(Base,XY,Z))
    end, [[A,B,C],[A,C,B],[B,A,C],[B,C,A],[C,A,B],[C,B,A]]).
