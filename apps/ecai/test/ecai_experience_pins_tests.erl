-module(ecai_experience_pins_tests).
-ifdef(TEST).
-define(INTERNAL_PINS_TESTS, true).
-endif.
-include_lib("eunit/include/eunit.hrl").
-define(M, ecai_experience_pins).
-define(SOURCE, <<"apps/ecai/src/sample.erl">>).
-define(TEXT, <<"-module(sample).\n">>).
-define(TEST_FILE, <<"apps/ecai/test/sample test.erl">>).

digest(B) -> binary:encode_hex(crypto:hash(sha256, B), lowercase).

invalid_inputs_test() ->
    %% Rejected before any repository settings are loaded.
    C = binary:copy(<<"a">>, 40),
    H = digest(?TEXT),
    ?assertEqual({error, invalid_commit}, ?M:current(<<"main">>)),
    ?assertEqual({error, invalid_app}, ?M:check(other, sample, C, H, [])),
    ?assertEqual({error, invalid_module}, ?M:check(ecai, '../sample', C, H, [])),
    ?assertEqual({error, invalid_source_sha}, ?M:check(ecai, sample, C, <<"x">>, [])),
    ?assertEqual({error, invalid_dependencies},
                 ?M:check(ecai, sample, C, H, lists:duplicate(49, ?SOURCE))),
    lists:foreach(fun(Path) ->
        ?assertEqual({error, invalid_dependency_path}, ?M:check(ecai, sample, C, H, [Path]))
    end, [<<>>, <<"/tmp/foo">>, <<".git/config">>, <<"a/.GiT/config">>, <<"a//b">>,
          <<"../x">>, <<"a/./b">>, <<"a/..">>, <<"a\\b">>, <<":(glob)*">>, <<"bad\n">>,
          <<"bad", 0>>, <<"*">>, <<"a/">>, bad, binary:copy(<<"a">>, 1001)]).

-ifdef(INTERNAL_PINS_TESTS).
%% Deliberately bypass get/0 in the runtime configuration. It mutates application
%% settings. Git still checks the actual branch, head and cleanliness each time.
git(Root, Args) ->
    {ok, B} = ecai_repair_git:run(Root, ["-c", "core.hooksPath=/dev/null", "-c",
        "user.email=pins@example.invalid", "-c", "user.name=Pins", "-c", "commit.gpgSign=false",
        "-c", "core.autocrlf=false" | Args], 5000),
    B.
put_file(Root, Path, Bytes) ->
    Name = filename:join(Root, Path),
    ok = filelib:ensure_dir(Name),
    ok = file:write_file(Name, Bytes).
commit(Root) ->
    git(Root, ["add", "--all"]),
    git(Root, ["commit", "-q", "-m", "test"]),
    string:trim(git(Root, ["rev-parse", "HEAD"])).
admission(Root, C) ->
    fun() -> {ok, #{branch => <<"main">>, head => C, working_root => Root}} end.
check(Root, C, Paths) ->
    ?M:check_with(ecai, sample, C, digest(?TEXT), Paths, admission(Root, C)).

fixture(F) ->
    %% Refuse inherited repository overrides before any mutating Git command.
    [false = os:getenv(K) || K <- ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE",
                                   "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"]],
    Base = filename:absname(os:getenv("TMPDIR", "/tmp")),
    Name = "ecai-pins-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(10))),
    Temp = filename:join(Base, Name),
    ok = file:make_dir(Temp),
    try
        git(Temp, ["init", "-q", "-b", "main"]),
        Root = string:trim(git(Temp, ["rev-parse", "--show-toplevel"])),
        put_file(Root, ?SOURCE, ?TEXT),
        put_file(Root, ?TEST_FILE, <<"test\n">>),
        put_file(Root, <<"rebar.config">>, <<0, 1, 2>>),
        ok = file:make_symlink("rebar.config", filename:join(Root, <<"alias">>)),
        F(Root, commit(Root))
    after
        file:del_dir_r(Temp)
    end.

dependency_pins_test_() ->
    {timeout, 30, fun() -> fixture(fun(Root, C) ->
        Paths = [<<"rebar.config">>, ?TEST_FILE],
        {ok, Root, Pins} = check(Root, C, Paths),
        ?assertEqual([[<<"git/100644/apps/ecai/src/sample.erl">>, digest(?TEXT)],
                      [<<"git/100644/apps/ecai/test/sample test.erl">>, digest(<<"test\n">>)],
                      [<<"git/100644/rebar.config">>, digest(<<0, 1, 2>>)]], Pins),
        ?assertEqual({ok, Root, Pins}, check(Root, C, [?SOURCE | lists:reverse(Paths)])),
        ?assertEqual({error, stale_source}, ?M:check_with(ecai, sample, C, digest(<<"old">>),
                                                        [], admission(Root, C))),
        ?assertEqual({error, missing_dependency}, check(Root, C, [<<"missing">>])),
        ?assertEqual({error, non_regular_dependency}, check(Root, C, [<<"alias">>])),
        ?assertEqual({error, non_regular_dependency}, check(Root, C, [<<"apps">>])),
        put_file(Root, <<"unrelated">>, <<"more">>),
        C1 = commit(Root),
        ?assertEqual({ok, Root, Pins}, check(Root, C1, Paths)),
        ok = file:change_mode(filename:join(Root, ?TEST_FILE), 8#755),
        C2 = commit(Root),
        {ok, Root, ExecPins} = check(Root, C2, Paths),
        ?assertNotEqual(Pins, ExecPins),
        put_file(Root, <<"rebar.config">>, <<"new">>),
        C3 = commit(Root),
        {ok, Root, NewPins} = check(Root, C3, Paths),
        ?assertNotEqual(ExecPins, NewPins)
    end) end}.

admission_test_() ->
    {timeout, 30, fun() -> fixture(fun(Root, C) ->
        FalseHead = binary:copy(<<"a">>, byte_size(C)),
        ?assertEqual({error, stale_commit}, check(Root, FalseHead, [])),
        ?assertEqual({error, code_learning_disabled}, ?M:check_with(ecai, sample, C, digest(?TEXT),
                            [], fun() -> {error, code_learning_disabled} end)),
        git(Root, ["checkout", "-qb", "develop"]),
        ?assertEqual({error, main_required}, check(Root, C, [])),
        git(Root, ["checkout", "-q", "main"]),
        git(Root, ["config", "status.showUntrackedFiles", "no"]),
        put_file(Root, <<"untracked">>, <<"new">>),
        ?assertEqual({error, dirty_worktree}, check(Root, C, [])),
        git(Root, ["add", "untracked"]),
        ?assertEqual({error, dirty_worktree}, check(Root, C, [])),
        C1 = commit(Root),
        put_file(Root, ?SOURCE, <<"changed">>),
        ?assertEqual({error, dirty_worktree}, check(Root, C1, []))
    end) end}.
-endif.
