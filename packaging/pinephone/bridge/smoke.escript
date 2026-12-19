#!/usr/bin/env escript
%%! +S 1:1 +A 1
%% Run in a fresh, non-distributed VM with the release as the only argument.
%% As in the packaging build, run as a non-root user with a local login.
-mode(compile).
-include_lib("kernel/include/file.hrl").

main([Root]) ->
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
    lists:foreach(fun load_fixture/1, [secrets, damage_app, cowboy_req]),
    Client = filename:join(filename:dirname(escript:script_name()), "erm_phone_bridge.erl"),
    {ok, erm_phone_bridge, Beam} = compile:file(Client,
        [binary, {d, 'TEST'}, warnings_as_errors, report]),
    {module, erm_phone_bridge} = code:load_binary(erm_phone_bridge, Client, Beam),
    lists:foreach(fun(Module) ->
        {module, Module} = code:load_abs(filename:join(Damage, atom_to_list(Module)))
    end, [damage_accounts, damage_node_unlock, damage_erm_bridge, damage_http_unlock]),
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
        try exercise(Path, Uid, User)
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
    end,
    io:format("Phone bridge, role, setup, unlock and HTTP denial tests passed.~n").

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
