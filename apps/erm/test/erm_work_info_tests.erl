-module(erm_work_info_tests).
-include_lib("eunit/include/eunit.hrl").

clean_log_test() ->
    B = <<16#80, "\e[1;31mfailed\e[0m\r\n?[32m.?[0m \e]0;title", 7,
          16#202e/utf8, 0, "λ"/utf8, 16#e2>>,
    ?assertEqual(<<"�failed\n. λ�"/utf8>>, erm_work_info:clean_log(B)).

report_test() ->
    SHA = binary:copy(<<"a">>, 40),
    Item = #{<<"candidate">> => SHA, <<"scope">> => <<"apps/damage">>, <<"state">> => <<"review">>,
             <<"auto_profile">> => <<"compile">>, <<"token">> => <<"PRIVATE-TOKEN">>,
             <<"preview_log">> => <<"/home/steven/out.log">>, <<"detail">> => <<"/home/steven/out.log">>},
    Noise = binary:copy(<<"src/foo.erl:57: warning about unused variable\n">>, 1100),
    Log = <<"Candidate ", SHA/binary, "  profile eunit\n", Noise/binary,
            "wallet_tests: balance_test...?[31m*failed*?[0m\n**error:{assertEqual,\n"
            " {expected,42},\n {value,0}}\n", Noise/binary, "Failed: 1. Skipped: 0. Passed: 300.\n">>,
    Text = erm_work_info:report(Item, Log),
    lists:foreach(fun(T) -> ?assertNotEqual(nomatch, binary:match(Text,T)) end,
        [SHA, <<"Scope apps/damage">>, <<"State review">>, <<"merged preview">>, <<"Profile eunit">>,
         <<"untrusted">>, <<"balance_test">>, <<"{expected,42}">>, <<"{value,0}">>, <<"Failed: 1">>]),
    ?assertEqual(nomatch, binary:match(Text,[<<"steven">>,<<"PRIVATE-TOKEN">>,<<"?[31m">>])),
    ?assert(byte_size(Text) < 2048).

report_redaction_test() ->
    Raw = <<"Authorization: Bearer private1\n{\"api_key\": \"private2\"}\n"
            "https://user:private3@example.invalid/\nX-ERM-Export: private4\n"
            "password='private5 has spaces'\nxprvprivate6aabbccdd\n"
            "nsec1private7aabbccdd\nseed phrase: private8\n"
            "/home/steven/project/apps/erm/example.erl\n"
            "Bearer \e[32mprivate9\e[0m\nordinary message\n">>,
    Report = erm_work_info:report(#{}, Raw),
    ?assertEqual(nomatch, binary:match(Report,[<<"private">>,<<"steven">>,<<"Bearer">>])),
    ?assertNotEqual(nomatch, binary:match(Report, <<"ordinary message">>)),
    Pem = <<"-----BEGIN RSA PRIVATE KEY-----\nsuper-secret\n-----END RSA PRIVATE KEY-----\n">>,
    ?assertEqual(nomatch, binary:match(erm_work_info:report(#{}, Pem), <<"super-secret">>)).

report_bound_test() ->
    Noise = binary:copy(<<"**error: 漢字🧰"/utf8, "\n">>, 4500),
    Text = erm_work_info:report(#{<<"report_profile">> => <<"eunit">>},
                                <<"first *failed*\n",Noise/binary,"5000 tests, 1 failure\n">>),
    ?assert(byte_size(Text) =< 10240),
    ?assertEqual(Text, unicode:characters_to_binary(Text)),
    lists:foreach(fun(T) -> ?assertNotEqual(nomatch,binary:match(Text,T)) end,
                  [<<"first *failed*">>,<<"excerpt shortened">>,<<"5000 tests, 1 failure">>]).

sample() ->
    #{<<"producer">> => <<"erm_work_ecai">>, <<"schema">> => 1, <<"branch">> => <<"main">>,
      <<"head">> => binary:copy(<<"a">>, 40), <<"created_at">> => erlang:system_time(second),
      <<"learner">> => #{<<"ready">> => false}, <<"integration">> => [], <<"repairs">> => [],
      <<"vulnerabilities">> => [#{<<"id">> => <<"item">>, <<"module">> => <<"erm_voice">>, <<"app">> => <<"erm">>}],
      <<"modules">> => [#{<<"module">> => <<"erm_panel">>, <<"app">> => <<"erm">>,
                          <<"related">> => [<<"erm_clock">>, <<"bad/names">>]}]}.

snapshot_test() ->
    Saved = os:getenv("ERM_WORK_ECAI"),
    Tmp = filename:join(<<"/tmp">>, <<"erm-snapshot-", (erm_work_os:key())/binary>>),
    ok = erm_work_os:mkdir(Tmp),
    Path = filename:join(Tmp, <<"ecai.json">>),
    true = os:putenv("ERM_WORK_ECAI", binary_to_list(Path)),
    try
        Data = sample(),
        Head = maps:get(<<"head">>, Data),
        ok = erm_work_os:atomic_write(Path, json:encode(Data)),
        ?assertEqual(Data, erm_work_info:snapshot()),
        ?assertMatch(#{<<"current">> := true}, erm_work_info:summary(Data, Head)),
        ?assertMatch(#{<<"current">> := false}, erm_work_info:summary(Data, <<"other">>)),
        ?assertMatch(#{<<"current">> := false}, erm_work_info:summary(Data#{<<"created_at">> := 10}, Head)),
        ok = file:change_mode(Path, 8#644),
        ?assertEqual(#{}, erm_work_info:snapshot()),
        ok = erm_work_os:atomic_write(Path, json:encode(Data#{<<"branch">> := <<"feature">>})),
        ?assertEqual(#{}, erm_work_info:snapshot()),
        ok = erm_work_os:atomic_write(Path, json:encode(Data#{<<"modules">> := [null]})),
        ?assertEqual(#{}, erm_work_info:snapshot()),
        ok = erm_work_os:atomic_write(Path, <<"{">>),
        ?assertEqual(#{}, erm_work_info:snapshot())
    after
        case Saved of false -> os:unsetenv("ERM_WORK_ECAI"); _ -> os:putenv("ERM_WORK_ECAI", Saved) end,
        file:del_dir_r(Tmp)
    end.

ranking_test() ->
    Data = sample(),
    ?assertEqual(<<"Fix Panel">>, erm_work_info:display(<<" Fix\n Panel ">>, 10)),
    ?assertEqual([<<"erm_panel">>, <<"erm_clock">>], erm_work_info:hints(<<"fix PANEL">>, Data)),
    I = #{<<"intent">> => <<"panel clicks">>, <<"title">> => <<"Fix Panel">>,
          <<"aliases">> => <<"[\"latency\"]">>, <<"modules">> => <<"[\"erm_clock\"]">>},
    ?assertMatch([#{<<"score">> := 2}], erm_work_info:rank(<<"continue clock">>, [I], Data)),
    ?assertMatch([#{<<"score">> := 5}], erm_work_info:rank(<<"latency">>, [I], Data)),
    ?assertMatch([#{<<"score">> := 61}], erm_work_info:rank(<<"Panel">>, [I], Data)),
    ?assertEqual([], erm_work_info:rank(<<"unrelated">>, [I], Data)),
    ?assertEqual(none, erm_work_info:suggest(<<"security">>, [], true)).

guidance_test() ->
    Root = filename:join(<<"/tmp">>, <<"erm-meta-", (erm_work_os:key())/binary>>),
    ok = erm_work_os:mkdir(Root),
    try
        Repo = filename:join(Root, <<"repo '$HOME">>),
        ok = erm_work_os:mkdir(Repo),
        erm_work_git:git(Repo, ["init", "-q", "-b", "main"]),
        erm_work_git:git(Repo, ["-c", "user.name=Test", "-c", "user.email=test@example.org",
                                "-c", "commit.gpgSign=false", "commit", "-qm", "base", "--allow-empty"]),
        Branch = <<"erm/test">>,
        Path = filename:join(Root, <<"task">>),
        erm_work_git:git(Repo, ["worktree", "add", "-qb", Branch, Path]),
        Id = erm_work_os:key(),
        Head = erm_work_git:oid(Repo, <<"HEAD">>),
        S = #{repo => Repo, via_registry => true, events => [], exports => [], inbox => [],
              home => filename:join(Repo, <<".git/erm-work">>), main => Head, learning => []},
        I = #{<<"title">> => <<"$(touch injected)">>, <<"state">> => <<"active">>, <<"path">> => Path,
              <<"id">> => Id, <<"branch">> => Branch, <<"base">> => Head, <<"candidate">> => Head},
        #{<<"command">> := Cmd} = erm_work_info:enrich(S, I),
        ?assertNotEqual(nomatch, binary:match(Cmd, <<" export ", Id/binary>>)),
        ?assertEqual(nomatch, binary:match(Cmd, <<"injected">>)),
        ?assertNotEqual(nomatch, binary:match(Cmd, <<"repo '\\''$HOME'">>)),
        ?assertMatch(#{<<"command">> := <<>>}, erm_work_info:enrich(S, I#{<<"id">> := <<"invalid id">>})),
        Q = I#{<<"state">> := <<"queued">>},
        ?assertMatch(#{<<"detail">> := Repo}, erm_work_info:enrich(S, Q)),
        ok = file:write_file(filename:join(Repo, <<"untracked">>), <<>>),
        ?assertMatch(#{<<"hint">> := <<"Preserve uncommitted changes in main", _/binary>>},
                     erm_work_info:enrich(S, Q)),
        Review = I#{<<"state">> := <<"review">>},
        Event = fun(N, Act, Detail) -> #{<<"item">> => Id, <<"seq">> => N, <<"action">> => Act,
                                         <<"detail">> => iolist_to_binary(json:encode(Detail))} end,
        Events = [Event(1, <<"verification">>, #{log => <<"failure.log">>}),
                  Event(2, <<"verify_failed">>, #{}), Event(3, <<"renamed">>, #{})],
        ?assertMatch(#{<<"detail">> := <<"failure.log">>}, erm_work_info:enrich(S#{events := Events}, Review)),
        Token = erm_work_os:key(),
        Archive = filename:join(Root, <<"archive.tar.gz">>),
        ok = file:write_file(Archive, <<>>),
        Export = #{<<"token">> => Token, <<"item">> => Id, <<"archive">> => Archive},
        Pending = #{<<"token">> => null, <<"dismissed">> => null, <<"data">> => <<"diff --git ">>},
        S1 = S#{exports := [Export], inbox := [Pending]},
        I1 = I#{<<"state">> := <<"exported">>, <<"token">> => Token},
        ?assertMatch(#{<<"hint">> := <<"Check the unlabelled", _/binary>>}, erm_work_info:enrich(S1, I1)),
        ok = file:delete(Archive),
        ?assertMatch(#{<<"hint">> := <<"Export again", _/binary>>}, erm_work_info:enrich(S1, I1))
    after file:del_dir_r(Root) end.
