-module(erm_passmenu_tests).
-include_lib("eunit/include/eunit.hrl").

default_store_test() ->
    fixture(fun(Dir) ->
        true = os:putenv("HOME", Dir),
        true = os:unsetenv("PASSWORD_STORE_DIR"),
        ?assertMatch({error, _}, erm_passmenu:items()),
        file(Dir, ".password-store/personal.gpg"),
        ?assertMatch({ok, [#{label := <<"personal">>}]}, erm_passmenu:items())
    end).

metadata_only_test() ->
    fixture(fun(Dir) ->
        ?assertEqual({ok, []}, erm_passmenu:items()),
        file(Dir, "mail/work.gpg"),
        file(Dir, ".git/ignored.gpg"),
        file(Dir, "not-a-key.txt"),
        file(Dir, "bad\nname.gpg"),
        ok = file:make_symlink(Dir, filename:join(Dir, "cycle")),
        ok = file:make_symlink("mail/work.gpg", filename:join(Dir, "link.gpg")),
        {ok, [Row]} = erm_passmenu:items(),
        ?assertMatch(#{label := <<"work">>, detail := <<"mail">>, keywords := <<"mail/work">>}, Row),
        ?assertEqual(nomatch, binary:match(term_to_binary(Row), <<"mock-data">>)),
        ?assertNot(filelib:is_file(filename:join(Dir, "pass.args"))),
        ok = file:rename(filename:join(Dir, "mail"), filename:join(Dir, "moved")),
        ok = file:make_symlink("moved", filename:join(Dir, "mail")),
        ?assertMatch({error, _}, erm_passmenu:activate(maps:get(value, Row), copy, undefined)),
        ?assertMatch({error, _}, erm_passmenu:activate({Dir, "../outside"}, copy, undefined)),
        ?assertNot(filelib:is_file(filename:join(Dir, "pass.args")))
    end).

type_test() ->
    fixture(fun(Dir) ->
        Name = "-example; 'quoted' $HOME",
        Value = entry(Dir, Name),
        {ok, Target} = erm_passmenu:target(),
        ?assertEqual(ok, erm_passmenu:activate(Value, type, Target)),
        ?assertEqual({ok, iolist_to_binary(["show\n--\n", Name, "\n"])}, read(Dir, "pass.args")),
        ?assertEqual({ok, <<"type --window 12345 --clearmodifiers --delay 1 --file -\n">>},
                     read(Dir, "type.args")),
        %% Only the first line, with spaces intact, no CR, Return or notes.
        ?assertEqual({ok, <<"  mock-data $HOME -%  ">>}, read(Dir, "typed"))
    end).

copy_test() ->
    fixture(fun(Dir) ->
        Value = entry(Dir, "folder/name"),
        ?assertEqual(ok, erm_passmenu:activate(Value, copy, undefined)),
        ?assertEqual({ok, <<"show\n-c\n--\nfolder/name\n">>}, read(Dir, "pass.args")),
        ?assertEqual({error, enoent}, read(Dir, "typed"))
    end).

focus_lost_test() ->
    fixture(fun(Dir) ->
        Value = entry(Dir, "changed"),
        ?assertMatch({error, _}, erm_passmenu:activate(Value, type, 777)),
        ?assertEqual({error, enoent}, read(Dir, "pass.args")),
        {ok, Target} = erm_passmenu:target(),
        %% The mock changes focus during decryption as a GPG dialog might.
        ?assertMatch({error, _}, erm_passmenu:activate(Value, type, Target)),
        ?assertEqual({ok, <<"show\n--\nchanged\n">>}, read(Dir, "pass.args")),
        ?assertEqual({error, enoent}, read(Dir, "typed")),
        ok = file:write_file(filename:join(Dir, "focus"), <<"1\n">>),
        ?assertMatch({error, _}, erm_passmenu:target())
    end).

failure_test() ->
    fixture(fun(Dir) ->
        lists:foreach(fun(Name) ->
            Value = entry(Dir, Name),
            {error, Message} = erm_passmenu:activate(Value, type, 12345),
            ?assertEqual(nomatch, binary:match(Message, <<"mock-data">>)),
            ?assertEqual({error, enoent}, read(Dir, "typed"))
        end, ["empty", "control", "failed"]),
        file(Dir, "reject"),
        {error, Message} = erm_passmenu:activate(entry(Dir, "normal"), type, 12345),
        ?assertEqual(nomatch, binary:match(Message, <<"mock-data">>))
    end).

entry(Dir, Name) ->
    file(Dir, Name ++ ".gpg"),
    {ok, Rows} = erm_passmenu:items(),
    [Value] = [V || #{keywords := K, value := V} <- Rows, K =:= list_to_binary(Name)],
    Value.

file(Dir, Name) ->
    Path = filename:join(Dir, Name),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, <<"mock-data">>).

read(Dir, Name) -> file:read_file(filename:join(Dir, Name)).

fixture(Fun) ->
    Dir = filename:join(os:getenv("TMPDIR", "/tmp"), "erm-passmenu-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok = file:make_dir(Dir),
    ok = file:change_mode(Dir, 8#700),
    Old = [{K, os:getenv(K)} || K <- ["HOME", "PATH", "PASSWORD_STORE_DIR"]],
    try
        script(Dir, "pass",
            "printf '%s\\n' \"$@\" >pass.args\n"
            "[ \"$2\" = -c ] && exit 0\n"
            "case \"$3\" in\n"
            " changed) echo 54321 >focus ;;\n"
            " failed) echo mock-data; exit 1 ;;\n"
            " empty) printf '\\nmock-data'; exit ;;\n"
            " control) printf 'mock-data\\t'; exit ;;\n"
            "esac\n"
            "printf '%s\\r\\nignore notes\\n' '  mock-data $HOME -%  '\n"),
        script(Dir, "xdotool",
            "case \"$1\" in\n"
            " getactivewindow) cat focus ;;\n"
            " type) echo \"$*\" >type.args; cat >typed; "
            "if [ -f reject ]; then echo mock-data >&2; exit 1; fi ;;\n"
            " *) exit 1 ;;\n"
            "esac\n"),
        ok = file:write_file(filename:join(Dir, "focus"), <<"12345\n">>),
        true = os:putenv("PASSWORD_STORE_DIR", Dir),
        true = os:putenv("PATH", Dir ++ ":/usr/bin:/bin"),
        Fun(Dir)
    after
        lists:foreach(fun({K, false}) -> os:unsetenv(K); ({K, V}) -> os:putenv(K, V) end, Old),
        file:del_dir_r(Dir)
    end.

script(Dir, Name, Body) ->
    Path = filename:join(Dir, Name),
    ok = file:write_file(Path, ["#!/bin/sh\ncd \"$PASSWORD_STORE_DIR\" || exit 1\n", Body]),
    ok = file:change_mode(Path, 8#700).
