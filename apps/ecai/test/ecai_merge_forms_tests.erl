-module(ecai_merge_forms_tests).
-include_lib("eunit/include/eunit.hrl").

split(Bin) ->
    {ok, Forms} = ecai_merge_forms:split(Bin),
    ?assertEqual(Bin, iolist_to_binary([B || {_, B} <- Forms])),
    Forms.

lossless_test() ->
    M = <<"%% ECAI ", 16#1F310/utf8, "\r\n-module('manual.test').">>,
    E = <<"\r\n-export([decode/1]).">>,
    F = <<"\r\n\t%% dot.\r\ndecode(A) -> {A#rec.field, $. , 1.0, \". \", 'a.b'}.">>,
    T = <<" % trailing\r\n">>,
    Forms = split(<<M/binary, E/binary, F/binary, T/binary>>),
    ?assertEqual([{{attribute, module, 1}, M}, {{attribute, export, 1}, E},
                  {{function, decode, 1}, F}, {footer, T}], Forms),
    ?assertEqual({ok, 'manual.test'}, ecai_merge_forms:module(Forms)).

multiple_clauses_and_arities_test() ->
    F = <<"\nfoo(A) when A > 0 -> ok;\nfoo(_) -> error.">>,
    G = <<"% comment\nfoo() -> foo(1).">>,
    Forms = split(<<"-module(m).", F/binary, G/binary>>),
    ?assertEqual([{{function, foo, 1}, F}, {{function, foo, 0}, G}, {footer, <<>>}],
                 tl(Forms)).

bom_and_macros_test() ->
    Forms = split(<<16#EF,16#BB,16#BF, "-module(m).\n"
                    "-include_lib(\"never/read/this.hrl\").\n"
                    "-compile({parse_transform, never_loaded}).\n"
                    "-define(SERVER, ?MODULE).\n"
                    "-define(F(X), {X,?SERVER}).\n"
                    "go(A) -> ?LOG_DEBUG(\"value ~p\", [A]), ?F(A).">>),
    ?assertEqual({ok, m}, ecai_merge_forms:module(Forms)),
    ?assert(lists:keymember({attribute, define, 2}, 1, Forms)),
    ?assert(lists:keymember({function, go, 1}, 1, Forms)).

opaque_conditional_test() ->
    C = <<"\n-ifdef(TEST).\n-export([f/0]).\n-else.\n-export([g/0]).\n-endif.">>,
    D = <<"\n-if(?X > 0).\n-export([f/0]).\n-elif(?Y > 0).\n-endif.">>,
    Forms = split(<<"-module(m).", C/binary, D/binary, "\n-export([go/0]).\n"
                    "go() -> ok.\n">>),
    ?assertEqual({{attribute, conditional, 1}, C}, lists:nth(2, Forms)),
    ?assertEqual({{attribute, conditional, 2}, D}, lists:nth(3, Forms)),
    ?assert(lists:keymember({attribute, export, 1}, 1, Forms)),
    ?assertNot(lists:keymember({attribute, export, 2}, 1, Forms)).

reject_bad_sources_test_() ->
    [?_assertMatch({error, _}, ecai_merge_forms:split(Bin))
     || Bin <- [
         <<"-module(m).\n", 255>>,
         <<"%% coding: latin-1\n-module(m).">>,
         <<"-module(a).\n-module(a).">>,
         <<"-module(?NAME).">>,
         <<"go() -> ok.\ngo() -> again.">>,
         <<"foo() -> .">>,
         <<"foo() -> \"unterminated.">>,
         <<"foo() -> ok">>,
         <<"foo(A) -> ok; foo(A,B) -> ok.">>,
         <<"foo(?ARGS) -> ok.">>,
         <<"?FUN(A) -> ok.">>,
         <<"-ifdef(X).\nfoo() -> ok.\n-endif.">>,
         <<"-ifdef(X).\n-ifdef(Y).\n-endif.\n-endif.">>,
         <<"-ifndef(X).\n-define(X, true).">>,
         <<"-endif.">>,
         <<"-ifdef(TEST).\n-else.\n-else.\n-endif.">>,
         <<"-ifdef(TEST).\n-module(m).\n-endif.">>,
         <<"-ifdef().\n-endif.">>,
         <<"-define(X(A, B)).">>,
         <<"-undef(A, B).">>,
         <<"-define(X, ok.">>
     ]].

no_module_test() ->
    ?assertEqual({error, missing_module}, ecai_merge_forms:module(split(<<"foo() -> ok.">>))),
    ?assertEqual([{footer, <<>>}], split(<<>>)).
