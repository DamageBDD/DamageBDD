#!/usr/bin/env escript
%%! +S 1:1 +A 1 -noshell
main([Root, Kind, Kit]) ->
    {ok, Meta} = file:read_file(filename:join([Root, "releases", "start_erl.data"])),
    [_, Vsn] = string:lexemes(binary_to_list(Meta), " \r\n\t"),
    {ok, Bytes} = file:read_file(filename:join([Root, "releases", Vsn, "start.boot"])),
    {script, _, Ops} = binary_to_term(Bytes),
    clean_boot(filename:join([Root, "releases", Vsn, "start_clean.boot"])),
    Boot = filename:join([Root, "releases", Vsn, "start.boot"]),
    {script, Tag, _} = binary_to_term(Bytes),
    ok = file:write_file(Boot, term_to_binary({script, Tag, no_rc(Ops)})),
    audit(Root),
    Apps = [App || {apply, {application, Start, [App|_]}} <- Ops,
                   Start =:= start_boot orelse Start =:= start],
    [] = [A || A <- Apps, lists:member(A, [erm_user,nosternity,bop,wx])],
    {Required, Absent, ConfigPath, Modules, Ports} = case Kind of
        "damage_phone_node" ->
            {[damage, ecai], [erm], "config/sys.config",
             [damage, damage_pkg_http, damage_erm_bridge, damage_phone_setup,
              damage_phone_dashboard, secrets, formatter, ecai],
             [{damage,4888}, {ecai,9003}]};
        "erm_phone" ->
            {[erm], [damage,ecai], "session/sys.config.template",
             [erm_launcher, erm_launcher_catalog, erm_launcher_settings, erm_appmenu,
              erm_cli_apps, erm_cli_server, erm_phone_bridge, erm_phone_session,
              erm_phone_dashboard, erm_pinephone, erm_chat, erm_node_unlock, gtkgs], []}
    end,
    Required = [A || A <- Apps, lists:member(A, [damage,ecai,erm])],
    lists:foreach(fun(App) ->
        [] = filelib:wildcard(filename:join([Root,"lib","*","ebin",atom_to_list(App) ++ ".app"]))
    end, Absent),
    {ok,[Config]} = file:consult(filename:join(Kit, ConfigPath)),
    {127,0,0,1} = proplists:get_value(inet_dist_use_interface, proplists:get_value(kernel,Config)),
    false = proplists:get_value(http_enabled, proplists:get_value(erm,Config)),
    lists:foreach(fun({App,Port}) ->
        Opts = proplists:get_value(App, Config),
        Port = proplists:get_value(port, Opts),
        {127,0,0,1} = proplists:get_value(ip, Opts)
    end, Ports),
    lists:foreach(fun(Mod) ->
        [File] = filelib:wildcard(filename:join([Root,"lib","*","ebin",atom_to_list(Mod) ++ ".beam"])),
        {ok,{Mod,_}} = beam_lib:chunks(File,[exports])
    end, Modules),
    io:format("Verified ~s boot, modules and phone configuration.~n", [Kind]).

no_rc(Ops) -> [Op || Op <- Ops, Op =/= {apply, {c, erlangrc, []}}].

clean_boot(Path) ->
    {ok, Bytes} = file:read_file(Path),
    {script, Tag, Original} = binary_to_term(Bytes),
    Ops = no_rc(Original),
    [] = [App || {apply, {application, F, [App|_]}} <- Ops,
                 (F =:= start_boot orelse F =:= start),
                 App =/= kernel, App =/= stdlib],
    ok = file:write_file(Path, term_to_binary({script, Tag, Ops})).

%% AArch64 little-endian ELF64 has e_machine 183. Examine all files, even
%% native plugins lacking executable bits and nested addon prebuilds.
audit(Root) ->
    Count = filelib:fold_files(Root, ".*", true, fun(Path, N) ->
        {ok, Fd} = file:open(Path, [read, raw, binary]),
        Header = try file:read(Fd, 20) after file:close(Fd) end,
        case Header of
            {ok, <<127,"ELF",2,1,_:12/binary,183:16/little>>} -> N + 1;
            {ok, <<127,"ELF",_/binary>>} -> error({non_aarch64_elf, Path});
            {error, E} -> error({read_failed, Path, E});
            _ -> N
        end
    end, 0),
    true = Count >= 5,
    io:format("Verified ~B AArch64 ELF files.~n", [Count]).
