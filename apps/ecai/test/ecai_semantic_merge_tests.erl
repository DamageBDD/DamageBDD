-module(ecai_semantic_merge_tests).
-include_lib("eunit/include/eunit.hrl").
-import(ecai_semantic_merge, [merge/4, plan/3]).

file_fast_paths_test() ->
    %% One-sided changes and convergence preserve opaque bytes, even on .erl.
    Path = <<"src/p.erl">>,
    A = <<0, 255>>, B = <<1, 255>>,
    lists:foreach(fun({Base, Left, Right, Out, How}) ->
        ?assertEqual({ok, Out, #{strategy => How}}, merge(Path, Base, Left, Right))
    end, [
        {A, B, B, B, identical},
        {A, absent, absent, absent, identical},
        {absent, <<>>, <<>>, <<>>, identical},
        {A, B, A, B, keep_current},
        {A, absent, A, absent, keep_current},
        {A, A, B, B, fast_forward},
        {A, A, absent, absent, fast_forward},
        {absent, absent, <<>>, <<>>, fast_forward}
    ]).

file_conflicts_test() ->
    A = <<"a">>, B = <<"b">>, C = <<"c">>,
    lists:foreach(fun({Path, Base, Left, Right, Why}) ->
        ?assertEqual({conflict, #{reason => Why}}, merge(Path, Base, Left, Right))
    end, [
        {"m.erl", absent, B, C, add_add},
        {"m.erl", A, absent, C, delete_modify},
        {"m.erl", A, B, absent, modify_delete},
        {<<"m.erl.bak">>, A, B, C, content_overlap},
        {"include/config.hrl", A, B, C, content_overlap}
    ]).

plan_success_test() ->
    Current = #{<<"keep">> => <<"data">>, <<"gone">> => <<"old">>},
    Changes = #{<<"gone">> => {<<"old">>, absent}, <<"new">> => {absent, <<>>}},
    Reads = #{<<"keep">> => <<"data">>, <<"new">> => absent},
    {ok, Tree, Report} = plan(Current, Changes, Reads),
    ?assertEqual(#{<<"keep">> => <<"data">>, <<"new">> => <<>>}, Tree),
    ?assertEqual(maps:from_keys(maps:keys(Changes), #{strategy => fast_forward}), Report),
    ?assertEqual({ok, Tree, #{}}, plan(Tree, #{}, #{})).

plan_conflicts_are_atomic_test() ->
    %% A valid addition must not escape in a partial plan. All independent
    %% stale reads and conflicting writes are returned for review together.
    Current = #{<<"changed">> => <<"now">>, <<"added">> => <<>>, <<"x">> => <<"one">>},
    Changes = #{<<"ok">> => {absent, <<"new">>}, <<"x">> => {absent, <<"two">>}},
    Reads = #{<<"changed">> => <<"old">>, <<"added">> => absent, <<"gone">> => <<>>},
    Stale = maps:from_keys(maps:keys(Reads), #{reason => stale_read}),
    ?assertEqual({conflict, Stale}, plan(Current, maps:without([<<"x">>], Changes), Reads)),
    ?assertEqual({conflict, Stale#{<<"x">> => #{reason => add_add}}},
                 plan(Current, Changes, Reads)).

%% Reduced ecai_sup fixture. The Stellar service is wired into init/1,
%% while the compute workers are introduced in maybe_compute_specs/0.
supervisor(Stellar, Compute) ->
    iolist_to_binary([
        "-module(ecai_sup).\n-include_lib(\"kernel/include/logger.hrl\").\n",
        "-export([init/1]).\ninit([]) ->\n    ?LOG_DEBUG(\"Starting workers\"),\n",
        "    PoolSpecs0 = ecai_flight_service:child_specs() ++\n",
        ["        ecai_stellar_service:child_specs() ++\n" || Stellar],
        "        maybe_compute_specs(),\n    {ok, {{one_for_one, 10, 10}, PoolSpecs0}}.\n",
        "\nmaybe_compute_specs() ->\n    case application:get_env(ecai, compute_settings_enabled, true) of\n",
        "        true -> [\n",
        ["            #{id => ecai_account_compute, start => {ecai_account_compute, start_link, []}},\n"
         "            #{id => ecai_compute_meter, start => {ecai_compute_meter, start_link, []}},\n" || Compute],
        "            #{id => ecai_compute_settings, start => {ecai_compute_settings, start_link, []}}];\n",
        "        false -> []\n    end.\n"
    ]).

supervisor_merge_test() ->
    P = <<"apps/ecai/src/ecai_sup.erl">>,
    Base = supervisor(false, false), Left = supervisor(true, false),
    Right = supervisor(false, true), Both = supervisor(true, true),
    {ok, #{P := Both}, #{P := Info}} = plan(#{P => Left}, #{P => {Base, Right}}, #{}),
    ?assertEqual(#{strategy => erlang_forms, module => ecai_sup,
                   forms => #{{function, init, 1} => current,
                              {function, maybe_compute_specs, 0} => incoming}}, Info),
    ?assertMatch({ok, Both, _}, merge(P, Base, Right, Left)),
    ?assertMatch({ok, Both, _}, merge(P, Base, Both, Right)),
    %% An explicit read on the same file is stricter than a mergeable write.
    ?assertEqual({conflict, #{P => #{reason => stale_read}}},
                 plan(#{P => Left}, #{P => {Base, Right}}, #{P => Base})).

src(S) -> iolist_to_binary(["-module(m).\n", S, "\n"]).

both(B, L, R, Goal) ->
    Out = src(Goal),
    ?assertMatch({ok, Out, _}, merge("m.erl", src(B), src(L), src(R))),
    ?assertMatch({ok, Out, _}, merge("m.erl", src(B), src(R), src(L))).

review(B, L, R) ->
    {conflict, #{reason := Why}} = merge("m.erl", src(B), src(L), src(R)),
    Why.

overloads_preserve_bytes_test() ->
    both("f()->a.\r\nf(X)->X.",
         "f()->b.\r\nf(X)->X.",
         "f()->a.\r\n%% identity\r\nf(Y) -> Y.",
         "f()->b.\r\n%% identity\r\nf(Y) -> Y.").

function_insertions_test() ->
    both("f()->a.", "g()->ok.\nf()->a.", "f()->b.\nh()->ok.",
         "g()->ok.\nf()->b.\nh()->ok."),
    both("f()->a.", "f()->a.\ny()->1.", "f()->a.\nx()->2.",
         "f()->a.\nx()->2.\ny()->1."),
    both("f()->a.", "f()->a.\ny()->1.", "f()->b.\ny()->1.", "f()->b.\ny()->1.").

function_deletion_test() ->
    B = "f()->a.\ng()->b.",
    both(B, "g()->b.", "f()->a.\ng()->c.", "g()->c."),
    ?assertEqual({{function, f, 0}, delete_modify}, review(B, "g()->b.", "f()->c.\ng()->b.")),
    ?assertEqual({{function, f, 0}, modify_delete}, review(B, "f()->c.\ng()->b.", "g()->b.")).

overlaps_test() ->
    F = {function, f, 0},
    ?assertMatch({F, _}, review("f()->a.", "f()->b.", "f()->c.")),
    ?assertEqual({{function, g, 0}, add_add},
                 review("f()->a.", "f()->a.\ng()->1.", "f()->a.\ng()->2.")),
    ?assertEqual({{function, g, 0}, different_anchors},
                 review("f()->a.", "f()->a.\ng()->1.", "g()->1.\nf()->a.")),
    ?assertEqual(reordered_forms, review("f()->a.\ng()->1.", "g()->1.\nf()->a.",
                                         "f()->b.\ng()->1.")).

attribute_context_test() ->
    lists:foreach(fun({A, B}) ->
        ?assertEqual(attribute_context_changed,
                     review([A, "f()->a."], [B, "f()->a."], [A, "f()->b."]))
    end, [
        {"-define(X, 1).\n", "-define(X, 2).\n"},
        {"-record(r, {a}).\n", "-record(r, {a,b}).\n"},
        {"-spec f() -> atom().\n", "-spec f() -> term().\n"},
        {"-include(\"a.hrl\").\n", "-include(\"b.hrl\").\n"},
        {"-ifdef(TEST).\n-export([f/0]).\n-endif.\n", "-ifdef(DEBUG).\n-export([f/0]).\n-endif.\n"}
    ]),
    ?assertEqual(attribute_layout_changed,
                 review("f()->a.", "-export([f/0]).\nf()->a.", "f()->b.")).

invalid_sources_test() ->
    A = src("f()->a."), B = src("f()->b."),
    ?assertMatch({conflict, #{reason := {base, missing_module}}},
                 merge("m.erl", <<"f()->ok.">>, A, B)),
    ?assertMatch({conflict, #{reason := {current, invalid_utf8}}},
                 merge("m.erl", A, <<255>>, B)),
    ?assertMatch({conflict, #{reason := {incoming, {syntax_error, _}}}},
                 merge("m.erl", A, B, src("f()->."))),
    ?assertMatch({conflict, #{reason := module_changed}},
                 merge("m.erl", A, B, <<"-module(other).">>)),
    ?assertMatch({conflict, #{reason := {too_large, incoming}}},
                 merge("m.erl", A, B, binary:copy(<<" ">>, 4194305))).
