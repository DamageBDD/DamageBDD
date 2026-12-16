%% Password-store provider. Rows contain filenames only. Decrypt only after
%% acceptance, in the short-lived action worker, with the picker closed.
-module(erm_passmenu).
-include_lib("kernel/include/file.hrl").
-export([items/0, target/0, activate/3]).

-define(PASS_TIMEOUT, 120000).
-define(BAD_ENTRY, {error, <<"Password entry unavailable. Reopen the menu.">>}).
-define(FOCUS_CHANGED, {error, <<"Focus changed. No password was typed.">>}).
-define(TYPE_FAILED, {error, <<"Could not type the password with xdotool.">>}).

items() ->
    Root = store(),
    case file:list_dir(Root) of
        {ok, Names} ->
            Entries = walk(Root, Names, [], []),
            {ok, [row(Root, Name) || Name <- lists:sort(Entries)]};
        _ -> {error, <<"Could not read the password store. Check PASSWORD_STORE_DIR.">>}
    end.

store() ->
    case os:getenv("PASSWORD_STORE_DIR") of
        Path when is_list(Path), Path =/= [] -> filename:absname(Path);
        _ -> filename:join(os:getenv("HOME", "/"), ".password-store")
    end.

walk(_, [], _, Acc) -> Acc;
walk(Dir, [Name | Rest], Prefix, Acc) ->
    Path = filename:join(Dir, Name),
    Next = case valid_part(Name) andalso file:read_link_info(Path, [raw]) of
        {ok, #file_info{type = regular}} ->
            case filename:extension(Name) of
                ".gpg" -> [filename:join(Prefix ++ [filename:rootname(Name)]) | Acc];
                _ -> Acc
            end;
        {ok, #file_info{type = directory}} ->
            case file:list_dir(Path) of
                {ok, Names} -> walk(Path, Names, Prefix ++ [Name], Acc);
                _ -> Acc
            end;
        _ -> Acc
    end,
    walk(Dir, Rest, Prefix, Next).

valid_part([]) -> false;
valid_part([$. | _]) -> false;
valid_part(Name) -> lists:all(fun printable/1, Name).

printable(C) -> C >= 32 andalso (C < 127 orelse C >= 160).

row(Root, Name) ->
    Folder = case filename:dirname(Name) of
        "." -> <<"Password store">>;
        Dir -> unicode:characters_to_binary(Dir)
    end,
    #{label => unicode:characters_to_binary(filename:basename(Name)),
      detail => Folder, keywords => unicode:characters_to_binary(Name),
      icon => <<"dialog-password-symbolic">>, value => {Root, Name}}.

%% Capture the actual X input window before GTK takes focus. X11's None
%% and PointerRoot are sentinels, never valid recipients.
target() ->
    try
        Args = ["getactivewindow", "getwindowfocus", "-f"],
        {ok, Data} = erm_menu_exec:run("xdotool", Args, 1000, 64),
        Window = binary_to_integer(string:trim(Data)),
        true = Window > 1 andalso Window =< 16#ffffffff,
        {ok, Window}
    catch _:_ -> {error, <<"Select a window first and check that xdotool is installed.">>}
    end.

activate({Root, Name}, Action, Window) when is_list(Name) ->
    WasSensitive = process_flag(sensitive, true),
    try
        case Root =:= store() andalso exists(Root, string:split(Name, "/", all)) of
            true -> perform(Name, Action, Window);
            false -> ?BAD_ENTRY
        end
    catch _:_ -> {error, <<"Password action failed.">>}
    after process_flag(sensitive, WasSensitive)
    end;
activate(_, _, _) -> ?BAD_ENTRY.

%% Recheck each component in case the store changed while the menu was open.
exists(Dir, [Base]) ->
    valid_part(Base) andalso
        is_type(filename:join(Dir, Base ++ ".gpg"), regular);
exists(Dir, [Part | Rest]) ->
    Path = filename:join(Dir, Part),
    valid_part(Part) andalso is_type(Path, directory) andalso exists(Path, Rest).

is_type(Path, Type) ->
    case file:read_link_info(Path, [raw]) of
        {ok, #file_info{type = Type}} -> true;
        _ -> false
    end.

%% Copy is explicit only. Clipboard managers can retain copied passwords.
perform(Name, copy, _) ->
    case erm_menu_exec:status("pass", ["show", "-c", "--", Name], ?PASS_TIMEOUT) of
        ok -> ok;
        _ -> {error, <<"Could not copy the password using pass.">>}
    end;
perform(Name, type, Window) when is_integer(Window), Window > 1, Window =< 16#ffffffff ->
    case refocused(Window, 10) of
        false -> ?FOCUS_CHANGED;
        true ->
            case erm_menu_exec:run("pass", ["show", "--", Name], ?PASS_TIMEOUT, 1048576) of
                {ok, Data} -> type_first_line(Data, Window);
                _ -> {error, <<"Could not decrypt this entry. Check pass and GPG.">>}
            end
    end;
perform(_, _, _) -> ?FOCUS_CHANGED.

%% Allow the WM to finish unmapping the picker. Never force a focus change.
refocused(Window, Attempts) ->
    case target() of
        {ok, Window} -> true;
        _ when Attempts > 0 -> timer:sleep(25), refocused(Window, Attempts - 1);
        _ -> false
    end.

type_first_line(Data, Window) ->
    [First | _] = binary:split(Data, <<"\n">>),
    Line = string:trim(First, trailing, [$\r]),
    Valid = byte_size(Line) > 0 andalso byte_size(Line) =< 4096 andalso
        lists:all(fun printable/1, unicode:characters_to_list(Line)),
    %% Pinentry may have taken focus while GPG was running.
    case Valid andalso target() of
        {ok, Window} -> type_stdin(Line, Window);
        false -> {error, <<"The first line is empty or unsuitable for typing.">>};
        _ -> ?FOCUS_CHANGED
    end.

%% xdotool --file - needs EOF. Closing an Erlang port also discards its
%% exit status. This fixed pipeline closes the input after one line while
%% preserving the xdotool status. Only a numeric XID enters argv. No secret
%% is evaluated as shell text, submitted with Return or put on the clipboard.
type_stdin(Line, Window) ->
    Pipeline = "head -n 1 | tr -d '\\n' | "
               "xdotool type --window \"$1\" --clearmodifiers --delay 1 --file -",
    P = open_port({spawn_executable, "/bin/sh"},
        [binary, exit_status, stderr_to_stdout,
         {args, ["-c", Pipeline, "erm-passmenu", integer_to_list(Window)]},
         {env, [{"DEBUG", false}, {"BASH_ENV", false}, {"ENV", false}]}]),
    try
        true = port_command(P, [Line, $\n]),
        typed(P, erlang:monotonic_time(millisecond) + 15000)
    after
        try port_close(P) catch error:badarg -> ok end
    end.

typed(P, Deadline) ->
    receive
        {P, {exit_status, 0}} -> ok;
        {P, {exit_status, _}} -> ?TYPE_FAILED;
        {P, {data, _}} -> typed(P, Deadline)
    after max(0, Deadline - erlang:monotonic_time(millisecond)) -> ?TYPE_FAILED
    end.
