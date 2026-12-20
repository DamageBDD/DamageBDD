#!/usr/bin/env escript
%%! +S 1:1 +A 1
%% Run in a fresh, non-distributed VM with the two staged releases.
%% As in the packaging build, run as a non-root user with a local login.
-mode(compile).
-include_lib("kernel/include/file.hrl").

main([Root, Session]) ->
    false = is_alive(),
    {ok, #file_info{uid = Uid}} = file:read_file_info("/proc/self"),
    true = Uid > 0,
    {ok, Passwd} = file:read_file("/etc/passwd"),
    [User] = [Name || Line <- binary:split(Passwd, <<"\n">>, [global]),
                      [Name, _, Id, _, _, _, _] <- [binary:split(Line, <<":">>, [global])],
                      Id =:= integer_to_binary(Uid)],
    [Damage] = filelib:wildcard(filename:join([Root, "lib", "damage-*/ebin"])),
    [Jsx] = filelib:wildcard(filename:join([Root, "lib", "jsx-*/ebin"])),
    true = code:add_patha(Jsx),
    true = code:add_pathz(Damage),
    lists:foreach(fun(Dep) ->
        [Path] = filelib:wildcard(filename:join([Root, "lib", Dep ++ "-*/ebin"])),
        true = code:add_pathz(Path)
    end, ["base58", "aeserialization"]),
    [Erm] = filelib:wildcard(filename:join([Session, "lib", "erm-*/ebin"])),
    true = code:add_patha(Erm),
    lists:foreach(fun load_fixture/1, [secrets, damage_app, cowboy_req, identity_server,
                                      damage_balance_cache]),
    Client = filename:join(filename:dirname(escript:script_name()), "erm_phone_bridge.erl"),
    {ok, erm_phone_bridge, Beam} = compile:file(Client,
        [binary, {d, 'TEST'}, warnings_as_errors, report]),
    {module, erm_phone_bridge} = code:load_binary(erm_phone_bridge, Client, Beam),
    lists:foreach(fun(Module) ->
        {module, Module} = code:load_abs(filename:join(Damage, atom_to_list(Module)))
    end, [damage_accounts, damage_node_unlock, damage_erm_bridge, damage_http_unlock,
          damage_phone_dashboard, damage_auth, damage_browser_auth]),
    {ok, _} = damage_browser_auth:start_link(),
    lists:foreach(fun(A) ->
        Opts = #{action => A},
        {ok, {response, 403}, Opts} = damage_http_unlock:init(req, Opts)
    end, [set_password, unlock]),
    wallet_fixture = ets:new(wallet_fixture, [named_table, public]),
    Dir = filename:join("/tmp", "phone-bridge-test-" ++ os:getpid() ++ "-" ++
                        integer_to_list(erlang:system_time(nanosecond))),
    ok = file:make_dir(Dir),
    try
        ok = file:change_mode(Dir, 8#755),
        Path = filename:join(Dir, "test.sock"),
        {ok, Server} = damage_erm_bridge:start_link(
            #{socket => Path, enabled => true, max_clients => 2}),
        try
            exercise(Path, Uid, User),
            dashboard(Path, Uid, User)
        after gen_server:stop(Server)
        end
    after file:del_dir(Dir)
    end.

load_fixture(Module) ->
    Path = filename:join([filename:dirname(escript:script_name()), "test",
                          atom_to_list(Module) ++ ".erl"]),
    {ok, Module, Beam} = compile:file(Path, [binary, warnings_as_errors, report]),
    {module, Module} = code:load_binary(Module, Path, Beam).

exercise(Path, Uid, User) ->
    Role = #{<<"v">> => 1, <<"op">> => <<"role">>},
    Status = Role#{<<"op">> := <<"node_unlock">>},
    Init = Role#{<<"op">> := <<"node_init">>, <<"password">> => <<"Test!987">>},
    Unlock = Status#{<<"password">> => <<"Test!987">>},
    Session = #{<<"role">> => <<"session">>},
    {ok, Session} = wire(Path, Role),
    {error, <<"forbidden">>} = wire(Path, Init),
    {error, <<"forbidden">>} = wire(Path, Unlock),
    {error, <<"forbidden">>} = wire(Path, Status),
    {error, <<"forbidden">>} = wire(Path, Init#{<<"role">> => <<"owner">>}),
    {error, <<"forbidden">>} = wire(Path, Unlock#{<<"token">> => binary:copy(<<"a">>, 64)}),
    [] = ets:tab2list(wallet_fixture),
    ok = application:set_env(damage, phone_owner, {Uid, "wrong:user"}),
    {ok, Session} = wire(Path, Role),
    ok = application:set_env(damage, phone_owner, {Uid + 1, binary_to_list(User)}),
    {ok, Session} = wire(Path, Role),
    {error, <<"forbidden">>} = wire(Path, Init),
    ok = application:set_env(damage, phone_owner, {Uid, binary_to_list(User)}),
    {ok, #{<<"role">> := <<"owner">>}} = wire(Path, Role),
    {error, <<"invalid_request">>} = wire(Path, Status#{<<"token">> => binary:copy(<<"a">>, 64)}),
    {error, <<"invalid_request">>} = wire(Path, Init#{<<"op">> := <<"rpc">>}),
    {error, <<"invalid_request">>} = wire(Path, Init#{<<"uid">> => Uid}),
    {error, <<"invalid_request">>} = wire(Path, Init#{<<"password">> := binary:copy(<<"x">>, 4097)}),
    {ok, #{<<"state">> := <<"uninitialized">>}} = wire(Path, Status),
    {error, <<"invalid_password">>} = wire(Path, Init#{<<"password">> := <<"weak">>}),
    [] = ets:tab2list(wallet_fixture),
    Lock = {{damage_erm_bridge, node_init}, self()},
    true = global:set_lock(Lock, [node()], 0),
    try
        {error, <<"busy">>} = wire(Path, Init),
        [] = ets:tab2list(wallet_fixture)
    after global:del_lock(Lock, [node()])
    end,
    Unlocked = #{<<"state">> => <<"unlocked">>},
    {ok, Unlocked} = wire(Path, Init),
    {error, <<"already_initialized">>} = wire(Path, Init),
    {ok, Unlocked} = wire(Path, Status),
    {error, <<"invalid_password">>} = wire(Path, Unlock#{<<"password">> := <<"wrong">>}),
    {ok, Unlocked} = wire(Path, Unlock),
    [{resumed, 2}] = ets:lookup(wallet_fixture, resumed),
    ok = application:unset_env(damage, phone_owner),
    {ok, Session} = wire(Path, Role),
    {error, <<"forbidden">>} = wire(Path, Unlock),
    {ok, Socket} = connect(Path),
    try
        false = erm_phone_bridge:peer_matches(Socket, <<"wrong:user">>),
        true = erm_phone_bridge:peer_matches(Socket, User),
        {error, forbidden} = erm_phone_bridge:exchange(Socket, Status, 5000)
    after gen_tcp:close(Socket)
    end.

dashboard(Path, Uid, User) ->
    ok = application:set_env(erm, test_phone_peer, {Path, User}),
    {ok, Address} = secrets:node_wallet_address(),
    ok = application:set_env(damage, node_admins, [Address]),
    Pw = <<"Test!987">>,
    {error, forbidden} = erm_phone_session:unlock(Pw),
    {error, <<"forbidden">>} = wire(Path, #{<<"v">> => 1, <<"op">> => <<"refresh">>}),
    {error, <<"forbidden">>} = wire(Path, #{<<"v">> => 1, <<"op">> => <<"dashboard_login">>,
        <<"email">> => <<"user@example.invalid">>, <<"password">> => <<"Guest!987">>,
        <<"role">> => <<"admin">>}),
    ok = application:set_env(damage, phone_owner, {Uid, binary_to_list(User)}),
    {error, invalid_password} = erm_phone_session:unlock(<<"wrong">>),
    ok = application:set_env(damage, node_admins, [<<"ak_11111111111111111111111111111111273Yts">>]),
    {ok, unlocked} = erm_phone_session:unlock(Pw),
    ok = application:set_env(damage, node_admins, [Address]),
    {ok, Admin, #{<<"role">> := <<"admin">>, <<"address">> := Address,
                  <<"node">> := _} = A} = erm_phone_session:unlock(Pw),
    ok = erm_phone_session:attach(Admin),
    false = maps:is_key(<<"access_token">>, A),
    {ok, #{<<"damage">> := <<"1.00000001">>, <<"sats">> := <<"0.321">>,
           <<"ae">> := <<"1.23">>}} = erm_phone_session:refresh(Admin),
    true = ets:insert(wallet_fixture, {stale, true}),
    {ok, #{<<"damage">> := <<"Unavailable">>, <<"sats">> := <<"Unavailable">>,
           <<"ae">> := <<"Unavailable">>}} = erm_phone_session:refresh(Admin),
    true = ets:delete(wallet_fixture, stale),
    {ok, Other, View} = erm_phone_session:login(<<"user@example.invalid">>, <<"Guest!987">>),
    ok = erm_phone_session:attach(Other),
    <<"user">> = maps:get(<<"role">>, View),
    false = maps:is_key(<<"node">>, View),
    false = maps:is_key(<<"private_key">>, View),
    %% Two authenticated sessions must not consume the two acceptors.
    owner = erm_phone_bridge:role(),
    {error, busy} = erm_phone_session:unlock(Pw),
    ok = application:unset_env(damage, node_admins),
    {error, expired} = erm_phone_session:refresh(Admin),
    {ok, #{<<"role">> := <<"user">>}} = erm_phone_session:refresh(Other),
    ok = application:set_env(damage, node_admins, [Address]),
    ok = application:unset_env(damage, phone_owner),
    {error, expired} = erm_phone_session:refresh(Other),
    wait(fun() -> count_sessions() =:= 0 end),
    widget(Uid, User, Pw),
    io:format("Native dashboard sign-in, user isolation and sign-out passed.~n"),
    io:format("Phone bridge, role, setup, unlock and HTTP denial tests passed.~n").

count_sessions() -> map_size(maps:get(sessions, sys:get_state(damage_erm_bridge))).

widget(Uid, User, Pw) ->
    application:set_env(erm, log_to_file, false),
    {ok, Sup} = gtknode4_sup:start_link(#{mode => fake}),
    unlink(Sup),
    ok = gtknode4:await_ready(3000),
    try
        ok = erm_phone_dashboard:show(),
        true = gtkgs:read(widget_id(pd_password), secret),
        false = gtkgs:read(widget_id(pd_unlock), shown),
        ok = gtkgs:config(widget_id(pd_email), {text, <<"user@example.invalid">>}),
        ok = gtkgs:config(widget_id(pd_password), {text, <<"wrong">>}),
        click(pd_submit),
        expect(pd_notice, label, <<"Check your email and password.">>),
        expect(pd_password, text, <<>>),
        ok = gtkgs:config(widget_id(pd_password), {text, <<"Guest!987">>}),
        click(pd_submit),
        expect(pd_overview, shown, true),
        expect(pd_role, label, <<"User">>),
        expect(pd_node, shown, false),
        click(pd_logout),
        expect(pd_login, shown, true),
        wait(fun() -> count_sessions() =:= 0 end),
        ok = gen_server:stop(erm_phone_dashboard),
        ok = application:set_env(damage, phone_owner, {Uid, binary_to_list(User)}),
        ok = erm_node_unlock:show(),
        expect(node_unlock_submit, enabled, true),
        0 = count_sessions(),
        ok = gtkgs:config(widget_id(node_unlock_password), {text, Pw}),
        click(node_unlock_submit),
        wait(fun() -> is_pid(whereis(erm_phone_dashboard)) end),
        _ = sys:get_state(erm_phone_dashboard),
        expect(pd_window, shown, true),
        expect(pd_role, label, <<"Administrator">>),
        expect(pd_node, shown, true),
        click(pd_refresh),
        expect(pd_damage, label, <<"1.00000001">>),
        click(pd_logout),
        expect(pd_login, shown, true),
        expect(pd_node, shown, false),
        expect(pd_address, label, <<>>),
        wait(fun() -> count_sessions() =:= 0 end),
        {ok, unlocked} = erm_node_unlock_client:status(),
        ok = erm_phone_dashboard:show(),
        expect(pd_login, shown, true),
        0 = count_sessions(),
        ok = erm_node_unlock_client:unlock(Pw),
        expect(pd_node, shown, true),
        [Worker] = maps:keys(maps:get(sessions, sys:get_state(damage_erm_bridge))),
        exit(Worker, shutdown),
        expect(pd_login, shown, true),
        expect(pd_address, label, <<>>),
        wait(fun() -> count_sessions() =:= 0 end),
        Events = term_to_binary(gtkgs:events_since(0)),
        nomatch = binary:match(Events, [Pw, <<"Guest!987">>])
    after
        erm_node_unlock:close(),
        case whereis(erm_phone_dashboard) of undefined -> ok; P -> gen_server:stop(P) end,
        gen_server:stop(Sup)
    end.

widget_id(Name) ->
    Module = case Name of
        node_unlock_password -> erm_node_unlock;
        node_unlock_submit -> erm_node_unlock;
        _ -> erm_phone_dashboard
    end,
    gen_server:call(gtkgs:server(), {read, whereis(Module), Name, id}).

click(Name) -> ok = gtkgs:inject(widget_id(Name), clicked, #{}).
expect(Name, Key, Value) ->
    try wait(fun() -> gtkgs:read(widget_id(Name), Key) =:= Value end)
    catch error:wait_timeout -> error({unexpected_widget_state, Name, Key})
    end.
wait(Check) -> wait(Check, 300).
wait(_, 0) -> error(wait_timeout);
wait(Check, N) ->
    case Check() of
        true -> ok;
        _ -> timer:sleep(10), wait(Check, N - 1)
    end.

connect(Path) ->
    gen_tcp:connect({local, Path}, 0,
        [{inet_backend, inet}, binary, {active, false}, {packet, 4}], 1000).

wire(Path, Request) ->
    {ok, S} = connect(Path),
    try
        ok = gen_tcp:send(S, jsx:encode(Request)),
        {ok, Frame} = gen_tcp:recv(S, 0, 5000),
        decode(Frame)
    after gen_tcp:close(S)
    end.

decode(Frame) ->
    case jsx:decode(Frame, [return_maps]) of
        #{<<"v">> := 1, <<"ok">> := true, <<"result">> := Result} -> {ok, Result};
        #{<<"v">> := 1, <<"ok">> := false, <<"error">> := Code} -> {error, Code}
    end.
