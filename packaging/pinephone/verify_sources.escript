#!/usr/bin/env escript
%%! +S 1:1 +A 1 -noshell -start_epmd false
%% Host checks and disposable configuration for the native release smoke test.
-mode(compile).
-include_lib("kernel/include/file.hrl").

main([]) ->
    Kit = filename:dirname(filename:absname(escript:script_name())),
    sources(Kit),
    feature(filename:join([filename:dirname(filename:dirname(Kit)),
                           "features/devops/docker_build_manjaro_arm_aarch64.feature"]));
main(["smoke", Config, Root, Scratch]) ->
    smoke(consult(Config), filename:absname(Root), filename:absname(Scratch));
main(["manifest", Dir, Revision]) ->
    Sha = list_to_binary(Revision),
    #{<<"git_sha">> := Sha, <<"node">> := Node, <<"session">> := Session, <<"dm">> := DM} =
        json:decode(read(filename:join(Dir, "pinephone.json"))),
    asset(Dir, <<"damage-pinephone-node.pkg.tar.zst">>, Node),
    asset(Dir, <<"erm-phone-aarch64.run">>, Session),
    asset(Dir, <<"erm-pinephone-dm.pkg.tar.zst">>, DM).

read(Path) ->
    {ok, Data} = file:read_file(Path),
    Data.

consult(Path) ->
    {ok, [Term]} = file:consult(Path),
    Term.

require(Data, Text) ->
    case binary:match(Data, Text) of
        nomatch -> error({missing, Text});
        {Pos, _} -> Pos
    end.

sources(Kit) ->
    Load = fun(Path) -> read(filename:join(Kit, Path)) end,
    Unit = Load("node/damage-pinephone-node.service"),
    [Header, _] = binary:split(Unit, <<"[Service]">>),
    require(Header, <<"ConditionPathExists=/etc/damage-pinephone/owner.config">>),
    nomatch = binary:match(Unit, <<"Conflicts=damage.service">>),
    [require(Unit, T) || T <- [<<"User=damage\nGroup=damage">>, <<"damage-phone-setup --check">>,
                                <<"RuntimeDirectory=damage-erm">>, <<"StateDirectory=damage-pinephone">>]],
    require(Load("node/PKGBUILD"), <<"conflicts=('damage')">>),
    User = Load("session/erm-phone.service"),
    require(User, <<"WantedBy=graphical-session.target">>),
    nomatch = binary:match(User, [<<"damage">>, <<"ecai">>]),
    Profile = Load("config/sys.config"),
    nomatch = binary:match(Profile, [<<"node_admins">>, <<"phone_owner">>]),
    nomatch = re:run(Profile, <<"/var/lib/damage(?!-pinephone)">>),
    Config = consult(filename:join(Kit, "config/sys.config")),
    Session = consult(filename:join(Kit, "session/sys.config.template")),
    check(Config, damage, {127,0,0,1}, [ip]),
    check(Config, ecai, {127,0,0,1}, [ip]),
    check(Config, damage, false, [phone_distribution, smtp_server_enabled, cln_enabled,
                                  setup_lightpanda, phone_auto_contracts]),
    check(Config, ecai, false, [code_security_enabled, aws_setup_enabled, index_jobs_enabled,
                                eval_enabled, phone_background_workers, market_maker_enabled]),
    check(Config, ecai, true, [phone_chat_pool, conversation_history_enabled, ecai_chat_enabled]),
    check(Config, erm, false, [enabled, http_enabled]),
    check(Session, erm, true, [enabled]),
    check(Session, erm, false, [http_enabled]),
    false = lists:keymember(damage, 1, Session) orelse lists:keymember(ecai, 1, Session),
    require(Profile, <<"/run/damage-erm/bridge.sock">>),
    Layout = Load("ui/pinephone.layout.config"),
    [require(Layout, T) || T <- [<<"{width, 360}">>, <<"{height, 640}">>, <<"vscroll, automatic">>]],
    3 = length(binary:matches(Layout, <<"{min_height, 56}">>)),
    {match, [[<<"phone_chat">>], [<<"phone_unlock">>], [<<"phone_damage">>]]} =
        re:run(Layout, <<"{button, (\\w+),">>, [global, {capture, [1], binary}]),
    nomatch = binary:match(Layout, <<"Open in browser">>),
    Home = Load("ui/erm_pinephone.erl"),
    require(Home, <<"open(\"dashboard\")">>),
    require(Home, <<"erm_phone_bridge:role()">>),
    lists:foreach(fun(Data) -> nomatch = binary:match(Data, <<"xdg-open">>) end,
                  [Home, Load("session/erm-phone"), Load("ui/erm_phone_dashboard.erl")]).

check(Config, App, Expected, Keys) ->
    Options = proplists:get_value(App, Config),
    lists:foreach(fun(Key) ->
        case proplists:get_all_values(Key, Options) of
            [Expected] -> ok;
            _ -> error({unexpected_option, App, Key})
        end
    end, Keys).

feature(Path) ->
    [_, Block, _, Metadata, Tail] = binary:split(read(Path), <<"\"\"\"">>, [global]),
    Shell = re:replace(Block, <<"^    ">>, <<>>, [global, multiline, {return, binary}]),
    lists:foreach(fun(Name) ->
        Port = open_port({spawn_executable, os:find_executable(Name)},
                         [exit_status, {args, ["-n", "-c", binary_to_list(Shell)]}]),
        receive {Port, {exit_status, Status}} -> 0 = Status after 5000 -> error(shell_timeout) end
    end, ["sh", "bash"]),
    #{<<"package_path">> := <<"damage.pkg.tar.zst">>,
      <<"pinephone_dm">> := <<"erm-pinephone-dm.pkg.tar.zst">>,
      <<"pinephone_archive">> := <<"damage-pinephone-aarch64.tar">>} = Meta = json:decode(Metadata),
    [require(Shell, <<"test -s ", (maps:get(Key, Meta))/binary>>) ||
        Key <- [<<"pinephone_node">>, <<"pinephone_session">>, <<"pinephone_dm">>,
                <<"pinephone_manifest">>, <<"pinephone_archive">>]],
    true = require(Shell, <<"packaging/pinephone/build.sh build">>) <
           require(Shell, <<"sha256sum --check SHA256SUMS.pinephone">>),
    require(Shell, <<"sha256sum damage.pkg.tar.zst > SHA256SUMS">>),
    require(Tail, <<"manifest path \"installation.json\"">>),
    require(Tail, <<"latest installable build release">>).

%% Rewrite parsed values so even quotes and backslashes in build paths remain data.
smoke(Config, Root, Scratch) ->
    {ok, #file_info{uid = Uid}} = file:read_file_info("/proc/self"),
    true = Uid > 0,
    Id = integer_to_binary(Uid),
    [User] = [binary_to_list(Name) || Line <- binary:split(read("/etc/passwd"), <<"\n">>, [global]),
                  [Name, _, Number, _, _, _, _] <- [binary:split(Line, <<":">>, [global])], Number =:= Id],
    check(Config, damage, "damage", [run_user]),
    check(Config, damage, 4888, [port]),
    check(Config, ecai, 9003, [port]),
    check(Config, damage, "/var/lib/damage-pinephone", [state_dir]),
    check(Config, damage, "/opt/damage-pinephone/damage-priv/contracts", [contracts_dir]),
    Damage = proplists:get_value(damage, Config),
    #{socket := "/run/damage-erm/bridge.sock"} = proplists:get_value(erm_bridge, Damage),
    Copy = rewrite(Config, Root, Scratch, User),
    %% Public test vector only. The smoke VM starts with no private identity.
    Address = <<"ak_16qJFWMMHFy3xDdLmvUeyc2S6FrWRhJP51HsvDYdz9d1FsYG">>,
    Owner = [{damage, [{phone_owner, {Uid, User}}, {node_admins, [Address]}]}],
    lists:foreach(fun({File, Data}) ->
        Path = filename:join(Scratch, File),
        ok = file:write_file(Path, io_lib:format("~0p.~n", [Data]), [exclusive]),
        Data = consult(Path)
    end, [{"sys.config", Copy}, {"owner.config", Owner}]).

rewrite("/opt/damage-pinephone" ++ Rest, Root, _, _) -> Root ++ Rest;
rewrite("/var/lib/damage-pinephone" ++ Rest, _, Scratch, _) -> Scratch ++ "/state" ++ Rest;
rewrite("/run/damage-erm/bridge.sock", _, Scratch, _) -> Scratch ++ "/socket/test.sock";
rewrite({run_user, "damage"}, _, _, User) -> {run_user, User};
rewrite({port, P}, _, _, _) when P =:= 4888; P =:= 9003 -> {port, 0};
rewrite(L, R, S, U) when is_list(L) -> [rewrite(V, R, S, U) || V <- L];
rewrite(T, R, S, U) when is_tuple(T) -> list_to_tuple(rewrite(tuple_to_list(T), R, S, U));
rewrite(M, R, S, U) when is_map(M) -> maps:map(fun(_, V) -> rewrite(V, R, S, U) end, M);
rewrite(V, _, _, _) -> V.

asset(Dir, Name, #{<<"asset_path">> := Name, <<"sha256">> := Digest}) ->
    Path = filename:join(Dir, Name),
    {ok, #file_info{type = regular, size = Size}} = file:read_link_info(Path),
    true = Size > 0,
    {ok, Fd} = file:open(Path, [raw, binary, read]),
    try Digest = hash(Fd, crypto:hash_init(sha256))
    after file:close(Fd)
    end.

hash(Fd, State) ->
    case file:read(Fd, 1048576) of
        eof -> binary:encode_hex(crypto:hash_final(State), lowercase);
        {ok, Data} -> hash(Fd, crypto:hash_update(State, Data))
    end.
