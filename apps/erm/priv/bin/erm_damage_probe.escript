#!/usr/bin/env escript
%%! +S 1:1 +A 1 -start_epmd false
%% Read-only preflight for erm_damage_shell. Exit 10 indicates an active target.
main(_) ->
    %% erl_epmd:names/1 has no receive deadline if the daemon stops responding.
    {ok, _} = timer:apply_after(5000, erlang, halt, [11]),
    case erl_epmd:names({127,0,0,1}) of
        {ok, Names} ->
            case lists:keymember("damage", 1, Names) orelse lists:keymember("damagebdd", 1, Names) of
                true -> busy("A local Damage node is already registered.~n", []);
                false -> ok
            end;
        _ -> ok
    end,
    Settings = read_settings("config/sys.config", [], #{}),
    check_port(maps:get(ip, Settings, {127,0,0,1}), maps:get(port, Settings, 4888)).

%% rebar3 shell expands string includes from the project root in order, then
%% applies each application's settings in order. Never apply kernel/other app
%% settings to this probe or print configuration values on a parse error.
read_settings(Path, Parents, Settings) ->
    case lists:member(Path, Parents) of
        true -> halt(11);
        false -> ok
    end,
    case file:consult(Path) of
        {ok, [Apps]} when is_list(Apps) ->
            lists:foldl(fun
                ({damage, Options}, Acc) when is_list(Options) ->
                    Endpoint = [{K,V} || {K,V} <- Options, K =:= ip orelse K =:= port],
                    maps:merge(Acc, maps:from_list(Endpoint));
                (Include, Acc) when is_list(Include) ->
                    Config = case lists:suffix(".config", Include) of
                        true -> Include;
                        false -> Include ++ ".config"
                    end,
                    read_settings(Config, [Path | Parents], Acc);
                (_, Acc) -> Acc
            end, Settings, Apps);
        {ok, []} -> Settings;
        {error, enoent} -> Settings;
        _ -> halt(11)
    end.

check_port(_, 0) -> ok;
check_port(Ip, Port) when is_integer(Port), Port > 0, Port =< 65535 ->
    Target = case Ip of
        {0,0,0,0} -> {127,0,0,1};
        any -> {127,0,0,1};
        {0,0,0,0,0,0,0,0} -> {0,0,0,0,0,0,0,1};
        _ -> Ip
    end,
    case gen_tcp:connect(Target, Port, [binary, {active,false}], 500) of
        {ok, Socket} ->
            gen_tcp:close(Socket),
            busy("The configured Damage HTTP endpoint ~p:~p is occupied.~n", [Ip, Port]);
        {error, econnrefused} -> ok;
        {error, _} -> halt(11)
    end;
check_port(_, _) -> halt(11).

busy(Format, Args) ->
    io:format(standard_error, Format, Args),
    halt(10).
