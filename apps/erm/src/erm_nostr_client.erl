%% NostrMini is a local composer demo. Example accounts have no signing
%% identities. Neither a GTK event nor post_note/1,2 opens a relay.
-module(erm_nostr_client).
-behaviour(gen_server).

-export([start/1, show/0, close/0, post_note/1, post_note/2, update_font/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record(state, {window, monitor, notes = []}).

start(Config) ->
    case erm_gtk_session:ensure_ready() of
        ok -> gen_server:start_link({local, ?MODULE}, ?MODULE, Config, []);
        {error, _} = Error -> Error
    end.

show() ->
    case whereis(?MODULE) of
        undefined -> start([]);
        Pid -> gen_server:call(Pid, show)
    end.

close() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:stop(Pid)
    end.

%% Keep the public entry points for adding local previews. No relay receipt
%% can be inferred from 'ok'. All widget reads stay with the GTKGS owner.
post_note(Text) -> post_note(selected, Text).
post_note(Account, Text) ->
    case whereis(?MODULE) of
        undefined -> {error, not_started};
        Pid -> gen_server:call(Pid, {preview, Account, Text})
    end.

%% Let the desktop font settings and GTK scaling drive the editor.
update_font(_Frame, Editor) -> gtkgs:config(Editor, {class, "monospace"}).

init(_Config) ->
    Server = gtkgs:server(),
    case gtkgs:create_tree(Server, tree()) of
        {ok, [Window]} ->
            ok = update_font(Window, nostr_editor),
            ok = show_window(Window),
            {ok, #state{window = Window, monitor = monitor(process, Server)}};
        {error, Reason} -> {stop, Reason}
    end.

show_window(Window) ->
    ok = gtkgs:config(Window, [{show, true}, {focus, true}]),
    gtkgs:config(nostr_editor, {focus, true}).

handle_call(show, _, #state{window = Window} = S) ->
    {reply, show_window(Window), S};
handle_call({preview, Account, Text}, _, S) ->
    {Reply, Next} = preview(Account, Text, S),
    {reply, Reply, Next};
handle_call(_, _, S) -> {reply, {error, unsupported_request}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, nostr_preview, click, _, _}, S) ->
    compose(gtkgs:read(nostr_editor, text), S);
handle_info({gtkgs, nostr_editor, keypress, _, ['Return', Text]}, S) ->
    compose(Text, S);
handle_info({gtkgs, nostr_clear, click, _, _}, S) ->
    clear_editor(),
    {noreply, S};
handle_info({gtkgs, nostr_window, keypress, _, [escape | _]}, S) ->
    _ = gtkgs:config(S#state.window, {show, false}),
    {noreply, S};
handle_info({gtkgs, nostr_window, Event, _, _}, S) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Ref, process, _, _}, #state{monitor = Ref} = S) ->
    {stop, normal, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, #state{window = Window}) ->
    try gtkgs:destroy(Window) catch _:_ -> ok end.
code_change(_, S, _) -> {ok, S}.

compose(Text, S) ->
    case preview(selected, Text, S) of
        {ok, Next} ->
            %% A queued key event must not erase text typed since Return.
            case gtkgs:read(nostr_editor, text) of
                Text -> clear_editor();
                _ -> ok
            end,
            {noreply, Next};
        {{error, _}, S} ->
            _ = gtkgs:config(nostr_status, {label, "Could not preview. Check the account and note."}),
            {noreply, S}
    end.

clear_editor() ->
    gtkgs:config(nostr_editor, [{text, <<>>}, {focus, true}]).

preview(selected, Text, S) ->
    Accounts = accounts(),
    case gtkgs:read(nostr_accounts, selected_index) of
        N when is_integer(N), N >= 0, N < length(Accounts) ->
            preview(lists:nth(N + 1, Accounts), Text, S);
        _ -> {{error, select_account}, S}
    end;
preview(Account, Text, S) ->
    case {plain_text(Account), plain_text(Text)} of
        {Name, Body} when is_binary(Name), is_binary(Body) ->
            Row = <<Name/binary, ": ", Body/binary>>,
            Notes = lists:sublist([Row | S#state.notes], 50),
            case gtkgs:config(nostr_notes, {items, Notes}) of
                ok ->
                    _ = gtkgs:config(nostr_status, {label, "Local preview only. No relay connected."}),
                    {ok, S#state{notes = Notes}};
                Error -> {Error, S}
            end;
        _ -> {{error, invalid_text}, S}
    end.

plain_text(Value) ->
    try unicode:characters_to_binary(Value) of
        B when is_binary(B), byte_size(B) =< 16384 ->
            case binary:match(B, <<0>>) =:= nomatch andalso string:trim(B) =/= <<>> of
                true -> B;
                false -> invalid
            end;
        _ -> invalid
    catch error:_ -> invalid end.

accounts() -> [<<"Account 1">>, <<"Account 2">>, <<"Account 3">>].

tree() ->
    {Width, Height} = case os:getenv("ERM_LAYOUT_PROFILE") of
        "pinephone" -> {360, 640};
        _ -> {820, 640}
    end,
    [{window, nostr_window, [{title, "NostrMini"}, {width, Width}, {height, Height},
             {min_width, -1}, {min_height, -1},
             {wm_class, "erm_nostr_client"}, {chat_shortcuts, true}], [
        {frame, nostr_root, [{orient, vertical}, {spacing, 8}, {margin, 10}, {expand, true}], [
            {label, nostr_heading, [{label, "What's on your mind?"}, {class, "title-3"}]},
            {listbox, nostr_accounts, [{items, accounts()}, {selected_index, 0}, {height, 88}]},
            {listbox, nostr_notes, [{items, []}, {expand, true}]},
            {scrolled, nostr_input, [{expand, true}, {hscroll, never}, {vscroll, automatic}], [
                {editor, nostr_editor, [{text, <<>>}, {editable, true}, {wrap, true}, {expand, true},
                    {submit_on_enter, true}, {tooltip, "Enter to preview, Shift+Enter for a new line"}]}
            ]},
            {frame, nostr_buttons, [{orient, horizontal}, {spacing, 8}], [
                {button, nostr_clear, [{label, "Clear"}, {hexpand, true}]},
                {button, nostr_preview, [{label, "Preview note"}, {hexpand, true}]}
            ]},
            {label, nostr_status, [{label, "Local preview only. No relay connected."}, {wrap, true}]}
        ]}
    ]}].
