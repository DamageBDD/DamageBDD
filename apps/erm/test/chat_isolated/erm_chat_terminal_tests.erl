-module(erm_chat_terminal_tests).
-include_lib("eunit/include/eunit.hrl").

shell_blocks_test() ->
    ?assertMatch({ok, #{shell := sh, command := <<"echo a\necho b\n">>}},
                 block(<<"sh">>, <<"echo a\r\necho b\r\n">>)),
    ?assertMatch({ok, #{shell := bash, command := <<"git status\npwd">>}},
                 block(<<"console">>, <<"$ git status\n$ pwd\n">>)),
    ?assertMatch({ok, #{shell := bash}}, block(<<"Bash">>, <<"ls -al">>)),
    ?assertMatch({ok, #{command := <<"pwd">>}}, block(<<>>, <<"$ pwd\n">>)),
    ?assertEqual(none, erm_chat_terminal:candidate(#{kind => code, closed => false,
                                                  lang => <<"sh">>, text => <<"ls">>})).

paragraph_test() ->
    ?assertMatch({ok, #{command := <<"ls && pwd">>}}, paragraph(<<"$ ls && pwd">>)),
    ?assertEqual(none, paragraph(<<"$ **ls**">>)),
    ?assertEqual(none, paragraph(<<"$ [ls](file)">>)),
    ?assertEqual(none, paragraph(<<"Try this: ls">>)).

copy_only_test() ->
    lists:foreach(fun({Lang, Text}) -> ?assertEqual(none, block(Lang, Text)) end,
        [{<<>>, <<"ls">>}, {<<"python">>, <<"$ ls">>}, {<<"console">>, <<"pwd">>},
         {<<"shell">>, <<"$ git status\nOn branch main\n">>},
         {<<"sh">>, <<"# comment\n \n">>}, {<<"bash">>, <<>>},
         {<<"bash">>, <<"ls", 0, "pwd">>}, {<<"sh">>, <<"echo a\rhidden">>},
         {<<"bash">>, <<"ls", 27, "[2J">>}, {<<"sh">>, <<"ls", 16#202E/utf8, "pwd">>},
         {<<"sh">>, <<"ls", 16#200B/utf8>>}, {<<"shell">>, binary:copy(<<"a">>, 4097)},
         {<<"shell">>, binary:copy(<<"ls\n">>, 40)}]),
    ?assertMatch({error, _}, erm_chat_terminal:review(#{shell => bash, command => <<27>>})).

block(Lang, Text) ->
    erm_chat_terminal:candidate(#{kind => code, lang => Lang, text => Text}).

paragraph(Text) ->
    [Block] = erm_chat_markdown:blocks(Text),
    erm_chat_terminal:candidate(Block).

%% A stand-in st uses util-linux script for a real PTY without opening a
%% window. The input is the keystrokes, never the proposed command.
terminal_confirmation_test_() ->
    {timeout, 15, fun() ->
        Dir = filename:join("/tmp", "erm-review-" ++ os:getpid() ++ "-" ++
                           integer_to_list(erlang:unique_integer([positive]))),
        ok = file:make_dir(Dir),
        Env = [{"DISPLAY", ":0"}, {"HOME", Dir}, {"PATH", Dir ++ ":/usr/bin:/bin"},
               {"ECAI_API_TOKEN", "private"}, {"BASH_ENV", "/dev/null"}],
        Old = [{K, os:getenv(K)} || {K, _} <- Env],
        try
            [true = os:putenv(K, V) || {K, V} <- Env],
            Fake = filename:join(Dir, "st"),
            ok = file:write_file(Fake,
                <<"#!/bin/bash\n"
                  "[[ ! -v ECAI_API_TOKEN && ! -v BASH_ENV && $3 == -e ]] || exit 11\n"
                  "shift 3\n"
                  "printf '%s\\n' \"$@\" > argv\n"
                  "printf -v launch '%q ' \"$@\"\n"
                  "export SHELL=/bin/bash\n"
                  "exec script -qec \"$launch\" /dev/null < keys > preview 2>&1\n">>),
            ok = file:change_mode(Fake, 8#700),
            Cmd = <<"printf '%s\\n' \"$(printf nested; touch expanded)\" '`literal`' > proof\n"
                    "test -z \"$ECAI_API_TOKEN$ERM_CHAT_REVIEW\"\n">>,
            {ok, Spec} = block(<<"bash">>, Cmd),
            run(Dir, Spec, <<"RUN \n">>),
            ?assertNot(filelib:is_file(filename:join(Dir, "expanded"))),
            ?assertNot(filelib:is_file(filename:join(Dir, "proof"))),
            ?assertEqual(nomatch, binary:match(read(Dir, "argv"), <<"touch expanded">>)),
            ?assertNotEqual(nomatch, binary:match(read(Dir, "preview"), <<"touch expanded">>)),
            run(Dir, Spec, <<"RUN\n\n">>),
            ?assertEqual(<<"nested\n`literal`\n">>, read(Dir, "proof")),
            %% Feeding the script on a separate descriptor leaves stdin interactive.
            {ok, Sh} = block(<<"sh">>, <<"read word; printf '%s' \"$word\" > response">>),
            run(Dir, Sh, <<"RUN\ninteractive\n\n">>),
            ?assertEqual(<<"interactive">>, read(Dir, "response"))
        after
            [case V of false -> os:unsetenv(K); _ -> os:putenv(K, V) end || {K, V} <- Old],
            file:del_dir_r(Dir)
        end
    end}.

run(Dir, Spec, Keys) ->
    ok = file:write_file(filename:join(Dir, "keys"), Keys),
    ?assertEqual(ok, erm_chat_terminal:review(Spec)),
    receive {Port, {exit_status, Status}} when is_port(Port) -> ?assertEqual(0, Status)
    after 5000 -> error(terminal_timeout)
    end.

read(Dir, Name) ->
    {ok, Data} = file:read_file(filename:join(Dir, Name)),
    Data.
