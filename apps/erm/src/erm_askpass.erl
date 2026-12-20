%% Apache-2.0
%% Author: Steven Joseph <steven@stevenjoseph.in>
-module(erm_askpass).

-export([ask_password/1, ask_text/1]).

%% Damage's key import and migration paths both require a password binary.
%% Preserve every character, including leading and trailing spaces.
-spec ask_password(unicode:chardata()) -> binary().
ask_password(Prompt) -> ask(password, Prompt).

-spec ask_text(unicode:chardata()) -> string().
ask_text(Prompt) -> ask(text, Prompt).

ask(Mode, Prompt) ->
    Previous = process_flag(sensitive, true),
    try
        case erm_gtk_session:ensure_ready() of
            ok -> dialog(gtkgs:server(), Mode, Prompt);
            {error, _} -> terminal(Mode, Prompt)
        end
    catch
        throw:cancel -> error({user_cancelled, Mode});
        %% Do not attach backend replies or entry values to caller errors.
        _:_ -> error({no_user_input_available, Mode})
    after
        process_flag(sensitive, Previous)
    end.

dialog(Server, Mode, Prompt) ->
    %% Data tags are scoped to this invocation. Never consume another
    %% widget's messages or stale clicks queued for a previous prompt.
    Ref = monitor(process, Server),
    try
        {ok, [Window]} = gtkgs:create_tree(Server, tree(Mode, Prompt, Ref)),
        try
            %% An older native peer may ignore secret. Require confirmation
            %% before the field becomes visible or can accept any input.
            ok = check_mask(Mode),
            ok = gtkgs:config(Window, {show, true}),
            ok = gtkgs:config(askpass_entry, [{enable, true}, {setfocus, true}]),
            wait(Ref, Mode)
        after
            try gtkgs:config(askpass_entry, {text, <<>>}) catch _:_ -> ok end,
            try gtkgs:destroy(Window) catch _:_ -> ok end
        end
    after
        demonitor(Ref, [flush])
    end.

tree(Mode, Prompt, Ref) ->
    Title = case Mode of password -> "Authentication"; text -> "Input required" end,
    [{window, askpass_window, [{title, Title}, {width, 340}, {height, 210},
        {show, false}, {modal, true}, {chat_shortcuts, true}, {data, Ref}], [
        {frame, [{orient, vertical}, {spacing, 10}, {margin, 14}], [
            {label, [{text, Prompt}, {wrap, true}]},
            {entry, askpass_entry, [{secret, Mode =:= password}, {enable, false},
                {height, 48}, {hexpand, true}, {data, Ref}]},
            {frame, [{orient, horizontal}, {spacing, 8}], [
                {button, askpass_cancel, [{label, "Cancel"}, {height, 48}, {hexpand, true}, {data, Ref}]},
                {button, askpass_submit, [{label, "OK"}, {height, 48}, {hexpand, true}, {data, Ref}]}
            ]}
        ]}
    ]}].

wait(Ref, Mode) ->
    receive
        {gtkgs, askpass_submit, click, Ref, _} -> submit(Ref, Mode);
        {gtkgs, askpass_entry, keypress, Ref, ['Return' | _]} -> submit(Ref, Mode);
        {gtkgs, askpass_cancel, click, Ref, _} -> throw(cancel);
        {gtkgs, askpass_window, keypress, Ref, [escape | _]} -> throw(cancel);
        {gtkgs, askpass_window, hidden, Ref, _} -> throw(cancel);
        {gtkgs, askpass_window, destroy, Ref, _} -> throw(cancel);
        {'DOWN', Ref, process, _, _} -> error(gtk_closed)
    after 300000 -> throw(cancel)
    end.

check_mask(text) -> ok;
check_mask(password) ->
    true = gtkgs:read(askpass_entry, secret),
    ok.

submit(Ref, Mode) ->
    ok = check_mask(Mode),
    case gtkgs:read(askpass_entry, text) of
        Empty when Empty =:= <<>>; Empty =:= [] ->
            ok = gtkgs:config(askpass_entry, {setfocus, true}),
            wait(Ref, Mode);
        Value -> result(Mode, Value)
    end.

%% Only a local, interactive Erlang I/O server may handle the fallback.
%% Never substitute an echoing line read, a pipe or a log for password input.
terminal(Mode, Prompt) ->
    true = node(group_leader()) =:= node(),
    %% -noshell can report a terminal and even a width while rejecting
    %% get_password. Check the interactive line editor before prompting.
    Opts = io:getopts(),
    true = lists:all(fun(Key) -> proplists:get_value(Key, Opts) =:= true end,
                     [terminal, stdin, stdout, echo]),
    case Mode of
        password ->
            ok = io:put_chars(Prompt),
            result(password, io:get_password(group_leader()));
        text ->
            Line = io:get_line(Prompt),
            result(text, string:trim(Line, trailing, "\r\n"))
    end.

result(password, Value) ->
    case unicode:characters_to_binary(Value) of
        Bin when is_binary(Bin), byte_size(Bin) > 0 -> Bin;
        _ -> error(invalid_input)
    end;
result(text, Value) ->
    case unicode:characters_to_list(Value) of
        [_ | _] = Text -> Text;
        _ -> error(invalid_input)
    end.
