%%% Optional local review of explicit shell snippets in assistant replies.
%%% Detection only decides when to offer review. Commands run as the user.
-module(erm_chat_terminal).

-export([candidate/1, review/1]).

-type command() :: #{shell := sh | bash, command := binary()}.
-define(MAX_BYTES, 4096).

-spec candidate(map()) -> {ok, command()} | none.
candidate(#{closed := false}) -> none;
candidate(#{kind := code, lang := Lang, text := Text}) when is_binary(Lang) ->
    case string:lowercase(Lang) of
        <<"sh">> -> parse(sh, script, Text);
        <<"bash">> -> parse(bash, script, Text);
        <<"shell">> -> parse(bash, script, Text);
        <<"console">> -> parse(bash, prompts, Text);
        <<"shell-session">> -> parse(bash, prompts, Text);
        <<>> -> parse(bash, prompts, Text);
        _ -> none
    end;
candidate(#{kind := paragraph, text := <<"$ ", _/binary>> = Text, markup := _} = Block)
        when byte_size(Text) =< ?MAX_BYTES ->
    %% Formatting, links and Markdown escapes can conceal parts of a command.
    case erm_chat_markdown:plain([Block]) of
        Text -> parse(bash, prompts, Text);
        _ -> none
    end;
candidate(_) -> none.

parse(Shell, Mode, Text) when is_binary(Text), byte_size(Text) =< ?MAX_BYTES ->
    Script = binary:replace(Text, <<"\r\n">>, <<"\n">>, [global]),
    Lines = binary:split(Script, <<"\n">>, [global]),
    %% A transcript with output interleaved must never become a script.
    case Mode =:= prompts orelse lists:any(fun prompted/1, Lines) of
        false -> validate(Shell, Script);
        true ->
            Commands = [Cmd || <<"$ ", Cmd/binary>> <- Lines],
            case length(Commands) =:= length([L || L <- Lines, L =/= <<>>]) of
                true -> validate(Shell, iolist_to_binary(lists:join(<<"\n">>, Commands)));
                false -> none
            end
    end;
parse(_, _, _) -> none.

prompted(<<"$ ", _/binary>>) -> true;
prompted(_) -> false.

%% Keep the preview within one ordinary terminal screen. Other snippets
%% remain copyable. Only visible ASCII and LF can reach the terminal.
validate(Shell, Script) when (Shell =:= bash orelse Shell =:= sh),
                             is_binary(Script), byte_size(Script) =< ?MAX_BYTES ->
    Rows = lists:sum([1 + byte_size(L) div 80 || L <- binary:split(Script, <<"\n">>, [global])]),
    case Rows =< 20 andalso re:run(Script, <<"[^ -~\\n]">>) =:= nomatch andalso
         re:run(Script, <<"^ *[^ #\\n]">>, [multiline, {capture, none}]) =:= match of
        true -> {ok, #{shell => Shell, command => Script}};
        false -> none
    end;
validate(_, _) -> none.

-spec review(command()) -> ok | {error, binary()}.
review(#{shell := Shell, command := Script}) ->
    case validate(Shell, Script) of
        {ok, _} -> launch(Shell, Script);
        none -> {error, <<"This snippet can only be copied.">>}
    end;
review(_) -> {error, <<"No shell command to review.">>}.

launch(Shell, Script) ->
    Terminal = case os:find_executable("st") of
        false -> os:find_executable("xterm");
        St -> St
    end,
    case {Terminal, os:getenv("DISPLAY", ""), os:getenv("HOME", "")} of
        {false, _, _} -> {error, <<"Install st or xterm to review commands.">>};
        {_, "", _} -> {error, <<"No X display available for a terminal.">>};
        {_, _, ""} -> {error, <<"No home directory available for a terminal.">>};
        {Exe, _, Home} ->
            Interpreter = case Shell of sh -> "/bin/sh"; bash -> "/bin/bash" end,
            Args = ["-g", "100x30", "-e", "/bin/bash", "--noprofile", "--norc",
                    "-c", reviewer(), "erm-chat", Interpreter],
            try open_port({spawn_executable, Exe}, [binary, exit_status, stderr_to_stdout,
                    {cd, Home}, {env, environment(Script)}, {args, Args}]) of
                _ -> ok
            catch error:_ -> {error, <<"Could not open a terminal for review.">>}
            end
    end.

%% Drop application credentials and shell startup hooks. Keep untrusted text
%% out of argv and the wrapper source, then unset it before starting children.
environment(Script) ->
    Keep = ["HOME", "USER", "LOGNAME", "PATH", "LANG", "LC_ALL", "LC_CTYPE",
            "DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR", "ERM_CHAT_REVIEW"],
    [{"ERM_CHAT_REVIEW", "data:" ++ binary_to_list(Script)} |
     [{Key, false} || {Key, _} <- os:env(), not lists:member(Key, Keep)]].

reviewer() ->
    "[[ -t 0 && $ERM_CHAT_REVIEW == data:* ]] || exit 1\n"
    "cmd=${ERM_CHAT_REVIEW#data:}\n"
    "unset ERM_CHAT_REVIEW\n"
    "printf '\\033[1mUntrusted ECAI reply. Review every line before running.\\033[0m\\n\\n'\n"
    "printf '%s\\n' \"$cmd\"\n"
    "printf '\\n\\033[1mRun with %s in your home directory? This can change files or expose data.\\033[0m\\n' \"$1\"\n"
    "printf 'Type RUN and press Enter to execute, or press Enter alone to cancel. '\n"
    "IFS= read -r answer && [[ $answer == RUN ]] || exit 0\n"
    "\"$1\" <(printf '%s' \"$cmd\")\n"
    "status=$?\n"
    "printf '\\nExit status %s. Press Enter to close. ' \"$status\"\n"
    "IFS= read -r _\n"
    "exit \"$status\"\n".
