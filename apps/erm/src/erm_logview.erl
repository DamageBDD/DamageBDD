%% GTKGS log viewer. Keep the visible tail bounded even during long sessions.
-module(erm_logview).
-author("Steven Joseph <steven@stevenjoseph.in>").
-behaviour(gen_server).

-include_lib("kernel/include/file.hrl").

-export([start/1, show/0, open/1, close/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(TAIL_BYTES, 65536).
-define(POLL_MS, 500).

-record(state, {
    monitor, timer, picker, upload, cid,
    path, inode, size = 0, cleared = 0, limit = ?TAIL_BYTES
}).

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

open(Path) when is_binary(Path); is_list(Path) ->
    case show() of
        {error, {already_started, Pid}} -> gen_server:call(Pid, {open, Path});
        {error, _} = Error -> Error;
        _ -> gen_server:call(?MODULE, {open, Path})
    end.

close() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:stop(Pid)
    end.

init(Config) ->
    process_flag(sensitive, true),
    Server = gtkgs:server(),
    case gtkgs:create_tree(Server, tree()) of
        {ok, [_]} ->
            S = #state{monitor = monitor(process, Server)},
            case proplists:get_value(file, Config) of
                undefined -> {ok, S};
                Path -> {_, Next} = open_file(Path, S), {ok, Next}
            end;
        {error, Reason} -> {stop, Reason}
    end.

tree() ->
    {W, H} = case os:getenv("ERM_LAYOUT_PROFILE") of
        "pinephone" -> {360, 640};
        _ -> {900, 640}
    end,
    [{window, log_window, [{title, "ERM Log Viewer"}, {wm_class, "erm_logview"},
        {width, W}, {height, H}, {show, true}], [
        {frame, [{orient, vertical}, {spacing, 8}, {margin, 10}], [
            {frame, [{orient, horizontal}, {spacing, 6}], [
                {entry, log_path, [{placeholder, "Log file path"}, {hexpand, true}, {width_chars, 8}]},
                {button, log_browse, [{label, "Browse"}]},
                {button, log_open, [{label, "Open"}]}
            ]},
            {frame, [{orient, horizontal}, {spacing, 6}], [
                {label, [{label, "Tail bytes"}]},
                {entry, log_limit, [{text, integer_to_binary(?TAIL_BYTES)},
                    {width_chars, 7}, {hexpand, true}]},
                {button, log_follow, [{label, "Follow"}, {enable, false}]},
                {button, log_clear, [{label, "Clear"}]}
            ]},
            {scrolled, log_scroll, [{orient, vertical}, {expand, true}, {hscroll, never}, {vscroll, automatic}], [
                {editor, log_text, [{editable, false}, {expand, true}, {wrap, true}, {class, "monospace"}]}
            ]},
            {label, log_status, [{label, "Choose a log or enter a file path."}, {wrap, true}]},
            {frame, [{orient, horizontal}, {spacing, 6}], [
                {button, log_save, [{label, "Save to IPFS"}, {enable, false}, {hexpand, true}]},
                {button, log_copy, [{label, "Copy CID"}, {enable, false}, {hexpand, true}]}
            ]}
        ]}
    ]}].

handle_call(show, _, S) -> {reply, gtkgs:config(log_window, {show, true}), S};
handle_call({open, Path}, _, S) ->
    {Reply, Next} = open_file(Path, S),
    {reply, Reply, Next};
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, log_window, Event, _, _}, S) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, _, _}, #state{monitor = Mon} = S) ->
    {stop, normal, S};
handle_info({gtkgs, log_open, click, _, _}, S) -> open_path(S);
handle_info({gtkgs, Entry, keypress, _, ['Return' | _]}, S) when Entry =:= log_path; Entry =:= log_limit ->
    open_path(S);
handle_info({gtkgs, log_browse, click, _, _}, #state{picker = undefined} = S) ->
    gtkgs:config(log_browse, {enable, false}),
    {noreply, S#state{picker = spawn_monitor(fun browse/0)}};
handle_info({'DOWN', Mon, process, Pid, Result}, #state{picker = {Pid, Mon}} = S) ->
    gtkgs:config(log_browse, {enable, true}),
    Next = S#state{picker = undefined},
    case Result of
        {file, Path} -> {_, Opened} = open_file(Path, Next), {noreply, Opened};
        normal -> {noreply, Next};
        _ -> status("File chooser unavailable. Enter the log path."), {noreply, Next}
    end;
handle_info({gtkgs, log_follow, click, _, _}, #state{timer = undefined, path = Path} = S)
        when Path =/= undefined ->
    gtkgs:config(log_follow, {label, "Pause"}),
    status("Following log."),
    {noreply, schedule(S)};
handle_info({gtkgs, log_follow, click, _, _}, S) ->
    cancel(S#state.timer),
    gtkgs:config(log_follow, {label, "Follow"}),
    status("Paused."),
    {noreply, S#state{timer = undefined}};
handle_info({timeout, Ref, poll}, #state{timer = Ref} = S) when is_reference(Ref) ->
    {noreply, schedule(refresh(S))};
handle_info(bottom, S) ->
    case gtkgs:read(log_scroll, scroll_max) of
        N when is_number(N) -> gtkgs:config(log_scroll, {scroll_y, N});
        _ -> ok
    end,
    {noreply, S};
handle_info({gtkgs, log_clear, click, _, _}, S) ->
    gtkgs:config(log_text, {text, <<>>}),
    status("View cleared."),
    {noreply, S#state{cleared = S#state.size}};
handle_info({gtkgs, log_save, click, _, _}, #state{upload = undefined, path = Path} = S)
        when Path =/= undefined ->
    {noreply, confirm_upload(S)};
handle_info({'DOWN', Mon, process, Pid, Result}, #state{upload = {Pid, Mon}} = S) ->
    gtkgs:config(log_save, {enable, true}),
    Next = S#state{upload = undefined},
    case Result of
        {cid, CID} ->
            gtkgs:config(log_copy, {enable, true}),
            status(<<"Saved to IPFS: ", CID/binary>>),
            {noreply, Next#state{cid = CID}};
        _ -> status("IPFS add failed. Check the IPFS command and daemon."), {noreply, Next}
    end;
handle_info({gtkgs, log_copy, click, _, _}, #state{cid = CID} = S) when is_binary(CID) ->
    case gtkgs:config(log_window, {clipboard_text, CID}) of
        ok -> status("CID copied.");
        _ -> status("Clipboard unavailable.")
    end,
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, #state{timer = Timer, picker = Picker}) ->
    cancel(Timer),
    case Picker of {Pid, _} -> exit(Pid, shutdown); _ -> ok end,
    try gtkgs:destroy(log_window) catch _:_ -> ok end.

cancel(undefined) -> ok;
cancel(Ref) -> erlang:cancel_timer(Ref).

schedule(S) -> S#state{timer = erlang:start_timer(?POLL_MS, self(), poll)}.

status(Text) -> gtkgs:config(log_status, {label, Text}).

%% The desktop portal needs its own event loop. The path field also works
%% without the X11 portal, including on a standalone GTK session.
browse() ->
    case erm_portal_dialog:run(open, <<"erm">>, <<>>, <<"Open log file">>, #{}) of
        {0, #{<<"uris">> := {<<"as">>, [<<"file://", Encoded/binary>>]}}} ->
            exit({file, uri_string:unquote(Encoded)});
        {1, _} -> ok;
        _ -> exit(unavailable)
    end.

open_path(S) ->
    {_, Next} = open_file(gtkgs:read(log_path, text), S),
    {noreply, Next}.

open_file(Path, S) ->
    case string:to_integer(gtkgs:read(log_limit, text)) of
        {Limit, <<>>} when Limit >= 1024, Limit =< 104857600 ->
            Pending = S#state{path = Path, limit = Limit, inode = undefined, cleared = 0},
            case read_tail(Pending) of
                {ok, Next} ->
                    gtkgs:config(log_path, {text, Path}),
                    gtkgs:config(log_follow, {enable, true}),
                    gtkgs:config(log_save, {enable, S#state.upload =:= undefined}),
                    status(io_lib:format("Opened ~ts (~B bytes).", [Path, Next#state.size])),
                    {ok, Next};
                {error, _} = Error ->
                    status("Cannot read this log file."),
                    {Error, S}
            end;
        _ ->
            status("Enter a tail size from 1024 to 104857600 bytes."),
            {{error, invalid_tail_size}, S}
    end.

refresh(S) ->
    case read_tail(S) of
        {ok, Next} -> Next;
        {error, _} -> status("Waiting for the log file."), S
    end.

%% Reopen only when the file changes. On rotation or truncation a previous
%% clear action must not suppress the beginning of the new file.
read_tail(#state{path = Path, inode = OldInode, size = OldSize, limit = Limit} = S) ->
    case file:read_file_info(Path) of
        {ok, #file_info{type = regular, inode = OldInode, size = OldSize}} -> {ok, S};
        {ok, #file_info{type = regular, inode = Inode, size = Size}} ->
            Cleared = case Inode =/= OldInode orelse Size < OldSize of
                true -> 0;
                false -> S#state.cleared
            end,
            Offset = max(Cleared, Size - Limit),
            case OldInode =/= undefined andalso gtkgs:read(log_text, selected_text) of
                <<_, _/binary>> -> {ok, S};
                _ ->
                    case read_range(Path, Offset, Size - Offset) of
                        {ok, Bytes} ->
                            gtkgs:config(log_text, {text, display_text(Bytes)}),
                            erlang:send_after(50, self(), bottom),
                            {ok, S#state{inode = Inode, size = Size, cleared = Cleared}};
                        Error -> Error
                    end
            end;
        {ok, _} -> {error, not_regular};
        Error -> Error
    end.

read_range(Path, Offset, Size) ->
    case file:open(Path, [read, raw, binary]) of
        {ok, Fd} ->
            try
                case file:pread(Fd, Offset, Size) of
                    eof -> {ok, <<>>};
                    Result -> Result
                end
            after file:close(Fd) end;
        Error -> Error
    end.

%% A byte-limited tail can start or end inside a UTF-8 code point.
display_text(<<2#10:2, _:6, Rest/binary>>) -> display_text(Rest);
display_text(Bytes) ->
    Text = case unicode:characters_to_binary(Bytes) of
        {incomplete, Prefix, _} -> Prefix;
        {error, _, _} -> unicode:characters_to_binary(Bytes, latin1);
        Valid -> Valid
    end,
    binary:replace(Text, <<0>>, <<16#FFFD/utf8>>, [global]).

confirm_upload(#state{path = Path} = S) ->
    case gtkgs:read(log_text, selected_text) of
        <<>> -> confirm_upload({file, Path}, ["Publish the entire log file to IPFS?\n", Path], S);
        Selection when is_binary(Selection) ->
            confirm_upload({selection, Selection}, "Publish the selected log text to IPFS?", S);
        _ ->
            %% An old renderer must never cause a selection to become a full upload.
            status("Cannot read the selection. Update the GTK renderer."),
            S
    end.

confirm_upload(Source, Prompt, S) ->
    case gtkgs:message_dialog(log_window, Prompt, [{style, [yes_no, warning]},
            {caption, "Save to IPFS"}, {detail, "Logs can contain private information."},
            {default_response, no}]) of
        yes ->
            gtkgs:config(log_save, {enable, false}),
            status("Saving to IPFS..."),
            S#state{upload = spawn_monitor(fun() -> exit(upload(Source)) end)};
        _ -> S
    end.

upload({file, Path}) -> ipfs_add(Path);
upload({selection, Text}) ->
    Name = <<"erm-log-", (binary:encode_hex(crypto:strong_rand_bytes(16)))/binary>>,
    Temp = filename:join(os:getenv("XDG_RUNTIME_DIR", "/tmp"), Name),
    case file:open(Temp, [write, raw, binary, exclusive]) of
        {ok, Fd} ->
            try
                try
                    ok = file:change_mode(Temp, 8#600),
                    ok = file:write(Fd, Text)
                after ok = file:close(Fd) end,
                ipfs_add(Temp)
            after file:delete(Temp) end;
        Error -> Error
    end.

ipfs_add(Path) ->
    Absolute = unicode:characters_to_list(filename:absname(Path)),
    Args = ["add", "--cid-version=1", "--raw-leaves", "-Q", "--", Absolute],
    case erm_menu_exec:run("ipfs", Args, 60000, 256) of
        {ok, Output} ->
            case string:trim(Output) of
                <<>> -> {error, no_cid};
                CID -> {cid, CID}
            end;
        Error -> Error
    end.
