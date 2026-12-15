-module(ecai_repair_git_tests).

-include_lib("eunit/include/eunit.hrl").

successful_commands_release_ports_test() ->
    check_owner(16, fun() ->
        ?assertMatch(
            {ok, <<_, _/binary>>},
            ecai_repair_git:run(".", ["--version"], 5000)
        )
    end).

failed_commands_release_ports_test() ->
    check_owner(16, fun() ->
        ?assertMatch(
            {error, {git_exit, Status, <<_, _/binary>>}} when Status > 0,
            ecai_repair_git:run(".", ["--invalid-ecai-option"], 5000)
        )
    end).

timeouts_release_ports_test() ->
    %% This command waits for input until the port closes its stdin.
    check_owner(3, fun() ->
        ?assertEqual(
            {error, git_timeout},
            ecai_repair_git:run(".", ["hash-object", "--stdin"], 50)
        )
    end).

check_owner(Count, Command) ->
    %% Keep a single owner alive, as in the learner's status updates.
    Previous = process_flag(trap_exit, true),
    try
        Before = owner_state(),
        lists:foreach(fun(_) -> Command() end, lists:seq(1, Count)),
        ?assertEqual(Before, owner_state())
    after
        process_flag(trap_exit, Previous)
    end.

owner_state() ->
    %% Check connections as well as messages. Unlinking a port alone
    %% would hide it from process_info(self(), links) without closing it.
    Ports = [
        P
     || P <- erlang:ports(),
        erlang:port_info(P, connected) =:= {connected, self()}
    ],
    {messages, Messages} = process_info(self(), messages),
    {lists:sort(Ports), [M || M <- Messages, port_message(M)]}.

port_message({P, _}) when is_port(P) -> true;
port_message({'EXIT', P, _}) when is_port(P) -> true;
port_message(_) -> false.
