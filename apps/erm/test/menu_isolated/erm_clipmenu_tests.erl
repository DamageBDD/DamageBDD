-module(erm_clipmenu_tests).
-include_lib("eunit/include/eunit.hrl").

recent_test() ->
    fixture(fun(_, Dir) ->
        index(Dir, <<"2 simple\n10 first (2 lines)\n1 first (2 lines)\n"
                     "no-time invalid\n9 Café\n"/utf8, "3 ",255,"\n">>),
        {ok, Rows} = erm_clipmenu:items(),
        ?assertEqual([<<"first (2 lines)">>, <<"Café"/utf8>>, <<"simple">>],
                     [Label || #{label := Label} <- Rows])
    end).

restore_test() ->
    fixture(fun(Root, Dir) ->
        %% POSIX cksum vectors, including a byte count with two octets.
        Vectors = [{<<"first (2 lines)">>, "736924714 16", <<"first\nsecond\n">>},
                   {<<"Café"/utf8>>, "1371599688 6", <<"Café"/utf8>>},
                   {<<"$(touch BAD)\t* #">>, "434237080 17", <<"$(touch BAD)\t* #">>},
                   {binary:copy(<<"a">>, 300), "4090040733 301", binary:copy(<<"a">>, 700)}],
        executable(Root, "xclip",
            "[ \"$#\" = 4 ] && [ \"$1\" = -selection ] && [ \"$2\" = clipboard ] && "
            "[ \"$3\" = -in ] || exit 1\n/bin/cat \"$4\" > \"$CM_DIR/result\"\n"),
        lists:foreach(fun({Line, File, Data}) ->
            index(Dir, ["123 ", Line, "\n"]),
            ok = file:write_file(filename:join(Dir, File), Data),
            {ok, [#{value := V}]} = erm_clipmenu:items(),
            ?assertEqual(ok, erm_clipmenu:activate(V)),
            ?assertEqual({ok, Data}, file:read_file(filename:join(Root, "result")))
        end, Vectors)
    end).

stale_or_unsafe_test() ->
    fixture(fun(Root, Dir) ->
        ?assertEqual({ok, []}, erm_clipmenu:items()),
        executable(Root, "xclip", "exit 0\n"),
        index(Dir, "123 simple\n"),
        File = filename:join(Dir, "1853437630 7"),
        {ok, [#{value := V}]} = erm_clipmenu:items(),
        ?assertMatch({error, _}, erm_clipmenu:activate(V)),
        ok = file:make_symlink(filename:join(Dir, "line_cache"), File),
        ?assertMatch({error, _}, erm_clipmenu:activate(V)),
        ok = file:delete(File),
        ok = file:write_file(File, "simple"),
        index(Dir, "123 simple\n456 simple\n"),
        ?assertMatch({error, _}, erm_clipmenu:activate(V)),
        ?assertMatch({error, _}, erm_clipmenu:activate(<<"../../other">>)),
        ok = file:change_mode(Dir, 8#755),
        ?assertMatch({error, _}, erm_clipmenu:items())
    end).

copyq_test() ->
    fixture(fun(Root, Dir) ->
        ok = file:del_dir(Dir),
        ?assertMatch({error, _}, erm_clipmenu:items()),
        executable(Root, "copyq",
            "case $1 in\n"
            " size) echo 3 ;;\n"
            " separator) [ \"$3 $4 $5 $6\" = 'read 0 1 2' ] || exit 1\n"
            "    printf 'top%s%smulti\\nline\\n' \"$2\" \"$2\" ;;\n"
            " read) [ \"$2\" = 2 ] || exit 1\n"
            "    if [ -e \"$CM_DIR/result\" ]; then echo changed; else printf 'multi\\nline\\n'; fi ;;\n"
            " select) echo \"$2\" >> \"$CM_DIR/result\" ;;\n"
            " *) exit 1 ;; esac\n"),
        {ok, [#{label := <<"top">>}, #{label := <<"multi line ">>, value := V}]} =
            erm_clipmenu:items(),
        ?assertEqual(ok, erm_clipmenu:activate(V)),
        ?assertMatch({error, _}, erm_clipmenu:activate(V)),
        ?assertEqual({ok, <<"2\n">>}, file:read_file(filename:join(Root, "result")))
    end).

index(Dir, Data) -> ok = file:write_file(filename:join(Dir, "line_cache"), Data).

executable(Root, Name, Script) ->
    File = filename:join(Root, Name),
    ok = file:write_file(File, ["#!/bin/sh\n", Script]),
    ok = file:change_mode(File, 8#700).

fixture(Fun) ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"), "erm clipmenu " ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    Dir = filename:join(Root, "clipmenu.6.tester"),
    ok = file:make_dir(Root),
    ok = file:change_mode(Root, 8#700),
    ok = file:make_dir(Dir),
    ok = file:change_mode(Dir, 8#700),
    Env = [{"CM_DIR", Root}, {"USER", "tester"}, {"PATH", Root}],
    Old = [{K, os:getenv(K)} || {K, _} <- Env],
    try
        lists:foreach(fun({K, V}) -> true = os:putenv(K, V) end, Env),
        Fun(Root, Dir)
    after
        lists:foreach(fun({K, false}) -> os:unsetenv(K); ({K, V}) -> os:putenv(K, V) end, Old),
        file:del_dir_r(Root)
    end.
