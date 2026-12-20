-module(erm_launcher_catalog_tests).
-include_lib("eunit/include/eunit.hrl").

catalog_test_() ->
    {foreach, fun setup/0, fun cleanup/1, [fun registry/0, fun phone/0, fun xdg/0]}.

setup() ->
    Root = filename:join(os:getenv("TMPDIR", "/tmp"),
                         "erm-catalog-" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8)))),
    ok = file:make_dir(Root),
    ok = file:make_dir(filename:join(Root, "applications")),
    Old = [{K, os:getenv(K)} || K <- ["ERM_LAYOUT_PROFILE", "XDG_DATA_HOME", "XDG_DATA_DIRS"]],
    true = os:putenv("XDG_DATA_HOME", Root),
    true = os:putenv("XDG_DATA_DIRS", filename:join(Root, "system")),
    {Root, Old}.

cleanup({Root, Old}) ->
    lists:foreach(fun
        ({K, false}) -> os:unsetenv(K);
        ({K, V}) -> os:putenv(K, V)
    end, Old),
    ok = file:del_dir_r(Root).

registry() ->
    true = os:unsetenv("ERM_LAYOUT_PROFILE"),
    Rows = erm_launcher_catalog:items(launcher, []),
    lists:foreach(fun({Name, _}) ->
        [#{target := Target, label := Label, icon := Icon, keywords := Keys}] =
            [R || #{id := Id} = R <- Rows, Id =:= list_to_binary(Name)],
        ?assertEqual({native, Name}, Target),
        ?assertNotEqual(<<>>, Icon),
        ?assertNotEqual(nomatch, binary:match(Keys, Label)),
        ?assertNotEqual(nomatch, binary:match(Keys, list_to_binary(Name)))
    end, erm_cli_apps:list()),
    ?assert(lists:member(<<"Dose">>, labels(Rows))),
    ?assertNot(lists:member(<<"Phone">>, labels(Rows))),
    ?assert(lists:member(<<"ECAI Operator">>, labels(Rows))),
    ?assertEqual({error, erm_not_started}, erm_launcher_catalog:activate({native, "chat"})).

phone() ->
    true = os:putenv("ERM_LAYOUT_PROFILE", "pinephone"),
    ?assert(lists:member(<<"Phone">>, labels(erm_launcher_catalog:items(desktop, [])))),
    write("erm-node-unlock", "Unlock alias", "security-high"),
    write("erm-phone", "Home alias", "go-home"),
    write("erm-chat", "Chat alias", "chat"),
    Chat = {phone_chat, "ECAI Chat", fun() -> chat end},
    Dashboard = {phone_damage, "DamageBDD dashboard", fun() -> dashboard end},
    Unlock = {phone_unlock, "Unlock node", fun() -> unlock end},
    Session = erm_launcher_catalog:items(desktop, [Chat, Dashboard]),
    ?assertEqual([<<"ECAI Chat">>, <<"DamageBDD dashboard">>],
                 [L || #{label := L, shortcut := true} <- Session]),
    ?assertEqual([], [I || #{id := I} <- Session,
        lists:member(I, [<<"node-unlock">>, <<"home">>, <<"xdg:erm-node-unlock">>,
                         <<"xdg:erm-phone">>, <<"xdg:erm-chat">>])]),
    [Action] = [A || #{id := <<"chat">>, target := A} <- Session],
    ?assertEqual(chat, erm_launcher_catalog:activate(Action)),
    Owner = erm_launcher_catalog:items(desktop, [Chat, Unlock, Dashboard]),
    [OwnerAction] = [A || #{id := <<"node-unlock">>, target := A} <- Owner],
    ?assertEqual(unlock, erm_launcher_catalog:activate(OwnerAction)),
    %% Without the bridge a standalone phone launcher must also fail closed.
    ?assertNot(lists:member(<<"Unlock DamageBDD node">>,
        labels(erm_launcher_catalog:items(launcher, [])))).

xdg() ->
    Path = write("first", "Same", "org.example.First"),
    write("second", "Same", "https://example.org/icon"),
    Rows = erm_launcher_catalog:items(desktop, []),
    [#{icon := A, target := Target}, #{icon := B}] =
        [R || #{label := <<"Same">>} = R <- Rows],
    ?assertEqual(<<"org.example.First">>, A),
    ?assertEqual(<<"application-x-executable-symbolic">>, B),
    ok = file:write_file(Path, <<"changed">>),
    ?assertMatch({error, _}, erm_launcher_catalog:activate(Target)).

window_icon_test() ->
    Icon = fun erm_launcher_catalog:window_icon/1,
    ?assertEqual(<<"chat-message-new-symbolic">>, Icon(<<"erm_chat">>)),
    ?assertEqual(<<"media-playback-start-symbolic">>, Icon(<<"ERM_MPV">>)),
    ?assertEqual(<<"firefox">>, Icon(<<"Firefox">>)),
    [?assertEqual(<<"application-x-executable-symbolic">>, Icon(X)) ||
        X <- [undefined, <<>>, <<"../bad">>, <<"file://path">>, <<255>>, binary:copy(<<"x">>, 256)]].

labels(Rows) -> [L || #{label := L} <- Rows].

write(Id, Label, Icon) ->
    File = filename:join([os:getenv("XDG_DATA_HOME"), "applications", Id ++ ".desktop"]),
    ok = file:write_file(File, ["[Desktop Entry]\nType=Application\nName=", Label,
        "\nIcon=", Icon, "\nExec=/bin/true\n"]),
    File.
