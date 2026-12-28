%% Local command-line client for the installed ERM desktop session.
%% The wire format is deliberately small: no external terms, atoms or eval.
-module(erm_cli).
-include_lib("kernel/include/file.hrl").
-export([main/0, main/1, run/1, request/1, socket_path/0, socket_info/1]).
-ifdef(TEST).
-export([test_connect/2]).
test_connect(Port, Command) -> connect({127,0,0,1}, Port, Command).
-endif.

main(_Args) -> main().
main() ->
    {Status, Text} = run(init:get_plain_arguments()),
    Device = case Status of 0 -> standard_io; _ -> standard_error end,
    io:put_chars(Device, Text),
    halt(Status).

run(["apps"]) ->
    {0, ["ERM apps (open with: erm NAME)\n",
         [["  ", Name, "\t", Description, "\n"] ||
             {Name, Description} <- erm_cli_apps:commands()]]};
run(["open", Name]) ->
    case lists:keymember(Name, 1, erm_cli_apps:commands()) of
        false -> {64, "Unknown ERM app. Run `erm apps` to list available names.\n"};
        true ->
            case request(list_to_binary("open " ++ Name)) of
                {ok, <<"ok">>} -> {0, ["Opened ERM ", Name, ".\n"]};
                {ok, <<"error ", Reason/binary>>} ->
                    {69, ["ERM could not open ", Name, ": ", Reason, "\n"]};
                {ok, _} -> {76, "Unexpected response from ERM.\n"};
                {error, Reason} -> failure(Reason)
            end
    end;
run(["locate", "status"]) -> locate(<<"locate status">>);
run(["locate", "reload"]) -> locate(<<"locate reload">>);
run(_) -> {64, "usage: erm apps | erm open APP | erm APP | erm locate status|reload\n"}.

locate(Command) ->
    case request(Command) of
        {ok, <<"ok">>} when Command =:= <<"locate reload">> ->
            {0, "ERM Locate reload accepted. Check `erm locate status` for progress.\n"};
        {ok, <<"ok ", Status/binary>>} when Command =:= <<"locate status">> ->
            {0, [Status, "\n"]};
        {ok, <<"error ", Reason/binary>>} ->
            {69, ["ERM Locate request failed: ", Reason, "\n"]};
        {ok, _} -> {76, "Unexpected response from ERM.\n"};
        {error, timeout} -> {75, "ERM Locate did not reply in time. Check `erm logs`.\n"};
        {error, Reason} -> failure(Reason)
    end.

failure(unavailable) ->
    {69, "ERM desktop is not running. In your graphical session, run `erm start` first.\n"};
failure(timeout) ->
    {75, "ERM did not reply in time; the app may still be opening. Check `erm logs`.\n"};
failure(Reason) ->
    {73, io_lib:format("Cannot contact the local ERM desktop: ~p.~n", [Reason])}.

request(Command) when is_binary(Command), byte_size(Command) =< 256 ->
    case socket_path() of
        {ok, Path} ->
            case socket_info(Path) of
                {ok, _} -> connect({local, Path}, 0, Command);
                {error, enoent} -> {error, unavailable};
                {error, Reason} -> {error, Reason}
            end;
        {error, enoent} -> {error, unavailable};
        {error, Reason} -> {error, Reason}
    end.

connect(Address, Port, Command) ->
    Options = [{inet_backend, inet}, binary, {active, false},
               {packet, 4}, {packet_size, 4096}, {send_timeout, 2000}],
    case gen_tcp:connect(Address, Port, Options, 2000) of
        {ok, Socket} ->
            try
                case gen_tcp:send(Socket, Command) of
                    ok -> gen_tcp:recv(Socket, 0, 30000);
                    Error -> Error
                end
            after gen_tcp:close(Socket) end;
        {error, Reason} when Reason =:= enoent; Reason =:= econnrefused ->
            {error, unavailable};
        Error -> Error
    end.

%% Reuse exactly the runtime selected by erm-user.service/erm-user. The client
%% must never create a replacement directory while systemd is restarting it.
socket_path() ->
    Runtime = case os:getenv("ERM_USER_RUNTIME_DIR") of
        false -> case os:getenv("XDG_RUNTIME_DIR") of
            false -> undefined;
            Base -> filename:join(Base, "erm-user")
        end;
        Override -> Override
    end,
    case Runtime of
        undefined -> {error, missing_runtime_directory};
        _ -> case filename:pathtype(Runtime) of
            absolute -> private_runtime(Runtime);
            _ -> {error, runtime_directory_must_be_absolute}
        end
    end.

private_runtime(Runtime) ->
    case {file:read_file_info("/proc/self"), file:read_link_info(Runtime)} of
        {{ok, #file_info{uid = Uid}},
         {ok, #file_info{type = directory, uid = Uid, mode = Mode}}}
                when Mode band 8#777 =:= 8#700 ->
            Path = filename:join(Runtime, "cli.sock"),
            case byte_size(unicode:characters_to_binary(Path)) < 108 of
                true -> {ok, Path};
                false -> {error, runtime_socket_path_too_long}
            end;
        {_, {error, enoent}} -> {error, enoent};
        _ -> {error, unsafe_runtime_directory}
    end.

socket_info(Path) ->
    case {file:read_file_info("/proc/self"), file:read_link_info(Path)} of
        {{ok, #file_info{uid = Uid}},
         {ok, Info = #file_info{uid = Uid, mode = Mode}}}
                when Mode band 8#170000 =:= 8#140000,
                     Mode band 8#777 =:= 8#600 -> {ok, Info};
        {_, {error, Reason}} -> {error, Reason};
        _ -> {error, unsafe_runtime_socket}
    end.
