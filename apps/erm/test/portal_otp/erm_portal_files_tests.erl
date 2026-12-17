-module(erm_portal_files_tests).
-include_lib("eunit/include/eunit.hrl").
-define(F, erm_portal_files).

resolve_test() ->
    ?assertEqual(<<"/a/d">>, ?F:resolve(<<"/a/b">>, <<"../c//./../d">>)),
    ?assertEqual(<<"/x">>, ?F:resolve(<<"/a">>, <<"/../../x/">>)),
    ?assertEqual(<<"/">>, ?F:resolve(<<"/">>, <<>>)),
    ?assertEqual(<<"/ a ">>, ?F:resolve(<<"/">>, <<" a ">>)),
    {Home, <<>>} = ?F:initial(open, #{}),
    ?assertEqual(Home, ?F:resolve(<<"/">>, <<"~">>)),
    ?assertEqual(filename:join(Home, <<"data">>), ?F:resolve(<<"/a">>, <<"~/data">>)),
    [?assertEqual(<<>>, ?F:resolve(<<"/">>, Bad))
        || Bad <- [<<"a",0,"b">>, <<"//host/path">>, <<255>>]].

initial_test() ->
    temp(fun(D) ->
        Folder = filename:join(D, <<"Docs">>),
        ok = file:make_dir(Folder),
        Options = #{<<"current_folder">> => {<<"ay">>, <<D/binary,0>>},
                    <<"current_file">> => {<<"ay">>, <<Folder/binary,"/last",0>>}},
        ?assertEqual({D, <<>>}, ?F:initial(open, Options)),
        ?assertEqual({D, <<>>}, ?F:initial(save_files, Options)),
        ?assertEqual({Folder, <<"last">>}, ?F:initial(save, Options)),
        ?assertEqual({Folder, <<"next">>},
                     ?F:initial(save, Options#{<<"current_name">> => {<<"s">>, <<"next">>}})),
        ?assertEqual({Folder, <<"last">>},
                     ?F:initial(save, Options#{<<"current_name">> => {<<"s">>, <<"../x">>}})),
        ?assertEqual(?F:initial(open, #{}),
                     ?F:initial(open, #{<<"current_folder">> => {<<"ay">>, <<D/binary,0,0>>}}))
    end).

list_test() ->
    temp(fun(D) ->
        Folder = filename:join(D, <<"z">>),
        ok = file:make_dir(Folder),
        A = write(D, <<"a">>),
        write(D, <<"B">>),
        write(D, <<".hidden">>),
        ?assertMatch({ok, [#{kind := dir, path := Folder},
                           #{kind := file, path := A, size := 3},
                           #{name := <<"B">>}]}, ?F:list(D, false, none)),
        ?assertMatch({ok, [_, #{name := <<".hidden">>}, _, _]}, ?F:list(D, true, none)),
        ?assertEqual({error, enotdir}, ?F:list(A, false, none)),
        ?assertEqual({error, invalid_path}, ?F:list(<<"relative">>, false, none)),
        ?assertEqual({error, invalid_filter}, ?F:list(D, false, {<<"X">>, [{2, <<"*">>}]}))
    end).

filters_test() ->
    temp(fun(D) ->
        ok = file:make_dir(filename:join(D, <<"z">>)),
        [write(D, Name) || Name <- [<<"a.JPG">>, <<"b.jpg">>, <<"c.png">>, <<"d.pdf">>,
                                   <<"f+7.txt">>, <<"λ.txt"/utf8>>, <<".pdf">>]],
        Names = fun(Rules) ->
            {ok, [#{kind := dir} | Rest]} = ?F:list(D, false, {<<"Label">>, Rules}),
            [Name || #{name := Name} <- Rest]
        end,
        ?assertEqual([<<"a.JPG">>, <<"b.jpg">>, <<"c.png">>], Names([{1, <<"image/*">>}])),
        ?assertEqual([<<"a.JPG">>, <<"b.jpg">>, <<"d.pdf">>],
                     Names([{1, <<"image/jpeg">>}, {0, <<"*.pdf">>}])),
        ?assertEqual([<<"a.JPG">>, <<"b.jpg">>], Names([{0, <<"*.[Jj][Pp][Gg]">>}])),
        ?assertEqual([<<"f+7.txt">>], Names([{0, <<"f+[0-9].txt">>}])),
        ?assertEqual([<<"λ.txt"/utf8>>], Names([{0, <<"?.txt">>}])),
        ?assertEqual([], Names([{0, <<".*(pdf|txt)$">>}])),
        ?assertEqual(6, length(Names([{0, <<"*">>}])))
    end).

open_test() ->
    temp(fun(D) ->
        A = write(D, <<"ü #?%23"/utf8>>),
        B = write(D, <<"second">>),
        {ok, [URI, URI2]} = ?F:validate(open, false, [A, B]),
        ?assertMatch(<<"file:///", _/binary>>, URI),
        ?assertNotEqual(nomatch, binary:match(URI, <<"/%C3%BC%20%23%3F%2523">>)),
        ?assertEqual(B, uri_string:percent_decode(maps:get(path, uri_string:parse(URI2)))),
        ?assertMatch({ok, [_]}, ?F:validate(open, true, [D])),
        ?assertEqual({error, not_readable}, ?F:validate(open, false, [D])),
        ?assertEqual({error, not_readable}, ?F:validate(open, true, [A])),
        ok = file:delete(B),
        ?assertEqual({error, not_readable}, ?F:validate(open, false, [A, B])),
        ?assertEqual({error, invalid_selection}, ?F:validate(open, false, [])),
        ?assertEqual({error, invalid_path}, ?F:validate(open, false, [<<D/binary,0>>]))
    end).

save_test() ->
    temp(fun(D) ->
        Existing = write(D, <<"first">>),
        New = filename:join(D, <<"second">>),
        ?assertMatch({ok, [_]}, ?F:validate(save, false, [New])),
        ?assertMatch({confirm, [_]}, ?F:validate(save, false, [Existing])),
        ?assertMatch({confirm, [_, _]}, ?F:validate(save_files, false, [Existing, New])),
        ?assertEqual({error, invalid_selection}, ?F:validate(save, false, [Existing, New])),
        ?assertEqual({error, invalid_target}, ?F:validate(save, false, [D])),
        ?assertEqual({error, not_writable},
                     ?F:validate(save, false, [<<New/binary,"/missing">>])),
        ?assertEqual({error, enoent}, file:read_file(New)),
        ?assertEqual({ok, <<"abc">>}, file:read_file(Existing))
    end).

symlinks_test() ->
    temp(fun(D) ->
        File = write(D, <<"target">>),
        Link = filename:join(D, <<"link">>),
        ok = file:make_symlink(File, Link),
        ok = file:make_symlink(<<"/dev/null">>, filename:join(D, <<"device">>)),
        ok = file:make_symlink(<<"self">>, filename:join(D, <<"self">>)),
        ?assertMatch({ok, [#{path := Link}, #{path := File}]}, ?F:list(D, false, none)),
        ?assertMatch({ok, [_]}, ?F:validate(open, false, [Link])),
        ?assertEqual({error, invalid_target}, ?F:validate(save, false, [Link])),
        ok = file:delete(File),
        ?assertEqual({ok, []}, ?F:list(D, false, none)),
        ?assertEqual({error, invalid_target}, ?F:validate(save, false, [Link]))
    end).

targets_test() ->
    Targets = fun(Files) ->
        ?F:targets(<<"/docs">>, #{<<"files">> => {<<"aay">>, Files}})
    end,
    ?assertEqual({ok, [<<"/docs/b">>, <<"/docs/a">>]}, Targets([<<"b",0>>, <<"a",0>>])),
    ?assertEqual({error, invalid_selection}, Targets([])),
    ?assertEqual({error, invalid_target}, Targets([<<"a">>, <<"a",0>>])),
    [?assertEqual({error, invalid_target}, Targets([<<"ok">>, Name]))
        || Name <- [<<>>, <<0>>, <<".">>, <<"..">>, <<"/x">>, <<"../x">>, <<"a/b">>,
                    <<"a",0,"b">>, <<"a",0,0>>, <<255>>]].

write(D, Name) ->
    File = filename:join(D, Name),
    ok = file:write_file(File, <<"abc">>),
    File.

temp(Fun) ->
    Suffix = os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive])),
    D = unicode:characters_to_binary(filename:join(os:getenv("TMPDIR", "/tmp"), "erm-" ++ Suffix)),
    ok = file:make_dir(D),
    try Fun(D) after ok = file:del_dir_r(D) end.
