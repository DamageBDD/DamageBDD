%% Synchronous ModemManager adapter for the dialer's monitored worker.
-module(erm_modem).
-export([run/1, valid/1]).

valid(N) when is_list(N) ->
    re:run(N, "\\A\\+?[0-9]{1,15}\\z", [{capture, none}]) =:= match;
valid(_) -> false.

run(Request) ->
    try execute(Request, fun mm/1)
    catch
        throw:Message -> {error, Message};
        _:_ -> {error, "Check ModemManager and voice permissions"}
    end.

execute(poll, MM) ->
    case paths(MM(["-L"]), "Modem") of
        [] -> throw("No modem detected");
        [M] -> inspect(M, MM);
        _ -> throw("Multiple modems connected")
    end;
execute({dial, M, Number}, MM) ->
    true = valid(Number),
    case execute(poll, MM) of
        {ready, M} ->
            Created = MM(["-m", M, "--voice-create-call=number=" ++ Number]),
            [Call] = paths(Created, "Call"),
            MM(["-o", Call, "--start"]),
            ok;
        _ -> throw("Modem changed or busy")
    end;
execute({Action, Call}, MM) when Action =:= answer; Action =:= hangup ->
    true = paths(list_to_binary(Call), "Call") =:= [Call],
    Flag = case Action of answer -> "--accept"; hangup -> "--hangup" end,
    MM(["-o", Call, Flag]),
    ok.

inspect(M, MM) ->
    case field(MM(["-m", M, "-K"]), "state") of
        "locked" -> throw("Unlock the SIM first");
        "disabled" -> throw("Enable the modem first");
        "searching" -> throw("Searching for network");
        State when State =:= "registered"; State =:= "connected";
                   State =:= "connecting"; State =:= "disconnecting" ->
            current(paths(MM(["-m", M, "--voice-list-calls"]), "Call"), M, MM);
        _ -> throw("Waiting for network registration")
    end.

current([], M, _) -> {ready, M};
current([Call | Rest], M, MM) ->
    Info = MM(["-o", Call, "-K"]),
    case field(Info, "state") of
        "terminated" -> current(Rest, M, MM);
        State ->
            Raw = field(Info, "number"),
            Number = case valid(Raw) of true -> Raw; false -> "Private number" end,
            {call, Call, State, Number}
    end.

paths(Output, Kind) ->
    Pattern = "/org/freedesktop/ModemManager1/" ++ Kind ++ "/[0-9]+\\b",
    case re:run(Output, Pattern, [global, {capture, first, list}]) of
        nomatch -> [];
        {match, Matches} -> [P || [P] <- Matches]
    end.

field(Output, Name) ->
    case re:run(Output, "\\." ++ Name ++ "[ \\t]*:[ \\t]*([^\\r\\n]*)",
                [{capture, [1], list}]) of
        {match, [Value]} -> string:trim(Value);
        nomatch -> ""
    end.

%% No shell, no privilege escalation, no raw diagnostics in the UI.
mm(Args) ->
    case os:find_executable("mmcli") of
        false -> throw("Install ModemManager for calls");
        Exe ->
            Port = open_port({spawn_executable, Exe},
                [binary, exit_status, stderr_to_stdout, {env, [{"LC_ALL", "C"}]},
                 {args, ["--timeout=8" | Args]}]),
            try collect(Port, <<>>, erlang:monotonic_time(millisecond) + 10000)
            after
                try erlang:port_close(Port) catch error:badarg -> ok end
            end
    end.

collect(Port, Data, Deadline) when byte_size(Data) < 131072 ->
    receive
        {Port, {data, Bin}} -> collect(Port, <<Data/binary, Bin/binary>>, Deadline);
        {Port, {exit_status, 0}} -> Data;
        {Port, {exit_status, _}} -> throw("Check modem, voice support and permissions")
    after max(0, Deadline - erlang:monotonic_time(millisecond)) ->
        throw("Modem timed out. Check call status")
    end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

call_test() ->
    M = "/org/freedesktop/ModemManager1/Modem/7",
    C = "/org/freedesktop/ModemManager1/Call/42",
    Ready = fun
        (["-L"]) -> list_to_binary(M);
        (["-m", Id, "-K"]) when Id =:= M -> <<"modem.generic.state : registered">>;
        (["-m", Id, "--voice-list-calls"]) when Id =:= M -> <<"No calls">>;
        (["-m", Id, "--voice-create-call=number=+123"]) when Id =:= M ->
            list_to_binary("Created call: " ++ C);
        (["-o", Id, "--start"]) when Id =:= C -> <<"Started">>
    end,
    ?assertEqual({ready, M}, execute(poll, Ready)),
    ?assertEqual(ok, execute({dial, M, "+123"}, Ready)),
    Incoming = fun
        (["-m", Id, "--voice-list-calls"]) when Id =:= M -> list_to_binary(C);
        (["-o", Id, "-K"]) when Id =:= C ->
            <<"call.properties.state : ringing-in\ncall.properties.number : +123">>;
        (["-o", Id, "--accept"]) when Id =:= C -> <<"Accepted">>;
        (["-o", Id, "--hangup"]) when Id =:= C -> <<"Ended">>;
        (Args) -> Ready(Args)
    end,
    ?assertEqual({call, C, "ringing-in", "+123"}, execute(poll, Incoming)),
    ?assertThrow("Modem changed or busy", execute({dial, M, "+123"}, Incoming)),
    ?assertEqual(ok, execute({answer, C}, Incoming)),
    ?assertEqual(ok, execute({hangup, C}, Incoming)).

number_test() ->
    ?assert(valid("+61412345678")),
    ?assert(valid("123")),
    [?assertNot(valid(N)) || N <- ["", "+", "1+2", "1\n", "12,foo=1", "*21#", "1234567890123456"]].

output_test() ->
    P = "/org/freedesktop/ModemManager1/Call/12",
    ?assertEqual([P], paths(list_to_binary("Created call: " ++ P ++ "\n"), "Call")),
    ?assertEqual([], paths(<<"No calls were found">>, "Call")),
    ?assertEqual("ringing-in", field(<<"call.properties.state : ringing-in\n">>, "state")),
    ?assertEqual("connected", field(<<"modem.generic.state : connected\n">>, "state")).
-endif.
