%% Edit one application at a time or the complete Erlang sys.config term.
-module(erm_config).
-author("Steven Joseph <steven@stevenjoseph.in>").
-behaviour(gen_server).

-include_lib("kernel/include/file.hrl").

-export([start/1, show/0, close/0, load/1, save/1, save/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {file, monitor, data, index = 0}).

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

init(Config) ->
    process_flag(sensitive, true),
    File = proplists:get_value(file, Config, "./sys.config"),
    Server = gtkgs:server(),
    case gtkgs:create_tree(Server, tree(File)) of
        {ok, [_]} ->
            State = reload(#state{file = File, monitor = monitor(process, Server)}),
            ok = gtkgs:config(config_window, {show, true}),
            {ok, State};
        {error, Reason} -> {stop, Reason}
    end.

tree(File) ->
    {W, H} = case os:getenv("ERM_LAYOUT_PROFILE") of
        "pinephone" -> {360, 640};
        _ -> {700, 600}
    end,
    [{window, config_window, [{title, "ECAI Configuration"}, {wm_class, "erm_config"},
        {width, W}, {height, H}, {show, false}], [
        {frame, [{orient, vertical}, {spacing, 8}, {margin, 12}], [
            {label, [{label, File}, {wrap, true}]},
            {listbox, config_apps, [{items, []}, {height, 110}, {selection, single}]},
            {scrolled, [{orient, vertical}, {expand, true}, {hscroll, never}, {vscroll, automatic}], [
                {editor, config_editor, [{wrap, true}, {expand, true}, {editable, true}, {class, "monospace"}]}
            ]},
            {label, config_status, [{wrap, true}]},
            {frame, [{orient, horizontal}, {spacing, 8}], [
                {button, config_save, [{label, "Save"}, {hexpand, true}, {enable, false}]},
                {button, config_reload, [{label, "Reload"}, {hexpand, true}]}
            ]}
        ]}
    ]}].

handle_call(show, _, S) -> {reply, gtkgs:config(config_window, {show, true}), S};
handle_call(get_state, _, S) -> {reply, S, S};
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, config_apps, select, _, [I, _, true]}, #state{index = Old} = S)
        when is_integer(I), I >= 0, I =/= Old ->
    case collect(S) of
        {ok, Next} -> {noreply, display(Next, I)};
        error ->
            gtkgs:config(config_apps, {selected_index, Old}),
            {noreply, S}
    end;
handle_info({gtkgs, config_save, click, _, _}, S) ->
    case collect(S) of
        {ok, Next} ->
            case save(Next) of
                ok -> status("Saved.");
                {error, Reason} -> report("Save failed", Reason)
            end,
            {noreply, display(Next, Next#state.index)};
        error -> {noreply, S}
    end;
handle_info({gtkgs, config_reload, click, _, _}, S) -> {noreply, reload(S)};
handle_info({gtkgs, config_window, Event, _, _}, S) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, _, _}, #state{monitor = Mon} = S) -> {stop, normal, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, _) ->
    try gtkgs:destroy(config_window) catch _:_ -> ok end.

reload(S) ->
    case load(S#state.file) of
        {ok, Data} ->
            gtkgs:config(config_save, {enable, true}),
            status("Edit the Erlang term, then save."),
            display(S#state{data = Data}, 0);
        {error, Reason} ->
            %% Never replace a failed read with a writable empty configuration.
            gtkgs:config(config_save, {enable, false}),
            report("Load failed", Reason),
            S#state{data = undefined}
    end.

display(#state{data = Data} = S, Requested) ->
    I = case Requested =< length(Data) of true -> Requested; false -> 0 end,
    Term = case I of 0 -> Data; _ -> lists:nth(I, Data) end,
    Labels = ["All applications" | [label(Item) || Item <- Data]],
    gtkgs:config(config_apps, [{items, Labels}, {selected_index, I}]),
    gtkgs:config(config_editor, {text, io_lib:format("~tp.", [Term])}),
    S#state{index = I}.

label({App, _}) -> atom_to_binary(App, utf8);
label(Path) -> Path.

collect(#state{data = undefined}) -> error;
collect(#state{index = I, data = Data} = S) ->
    case parse(gtkgs:read(config_editor, text)) of
        {ok, Term} ->
            New = case I of
                0 -> Term;
                _ ->
                    {Head, [_ | Tail]} = lists:split(I - 1, Data),
                    Head ++ [Term | Tail]
            end,
            case normalize(New) of
                {ok, Valid} -> {ok, S#state{data = Valid}};
                {error, _} -> status("Expected application settings or a config file path."), error
            end;
        {error, Reason} -> report("Invalid term", Reason), error
    end.

parse(Text) when is_binary(Text) ->
    case erl_scan:string(unicode:characters_to_list(Text)) of
        {ok, Tokens, _} -> erl_parse:parse_term(Tokens);
        {error, Reason, _} -> {error, Reason}
    end;
parse(_) -> {error, editor_unavailable}.

%% Avoid printing configuration values, which can include secrets, in errors.
report(Message, {Line, _, _}) when is_integer(Line) ->
    status(io_lib:format("~s on line ~B.", [Message, Line]));
report(Message, Reason) when is_atom(Reason) ->
    status(io_lib:format("~s (~p).", [Message, Reason]));
report(Message, _) -> status(Message).

status(Text) -> gtkgs:config(config_status, {label, Text}).

load(File) ->
    case file:consult(File) of
        {ok, [Data]} when is_list(Data) -> normalize(Data);
        {ok, Terms} -> normalize(Terms);
        Error -> Error
    end.

%% Accept both a single sys.config list and legacy individual app terms.
%% Preserve includes, application order, duplicate keys and nested values.
normalize(Data) when is_list(Data) ->
    try {ok, lists:map(fun normalize_app/1, Data)}
    catch error:_ -> {error, invalid_config} end;
normalize(_) -> {error, invalid_config}.

normalize_app({App, Map}) when is_atom(App), is_map(Map) -> {App, maps:to_list(Map)};
normalize_app({App, Options}) when is_atom(App), is_list(Options) ->
    {App, lists:map(fun
        ({_, _} = Pair) -> Pair;
        (Flag) when is_atom(Flag) -> {Flag, true}
    end, Options)};
normalize_app([_ | _] = Path) ->
    true = io_lib:printable_unicode_list(Path),
    Path.

save(#state{file = File, data = Data}) -> save(File, Data).

save(File, Data) ->
    case normalize(Data) of
        {ok, Valid} ->
            Bytes = unicode:characters_to_binary(io_lib:format("~tp.~n", [Valid])),
            case file:read_link_info(File) of
                {ok, #file_info{type = regular, mode = Mode}} -> replace(File, Bytes, Mode);
                {error, enoent} -> replace(File, Bytes, new);
                {ok, _} -> {error, not_regular};
                Error -> Error
            end;
        Error -> Error
    end.

%% Write privately in the destination directory. A hard link retains the
%% original inode and its access permissions when the replacement is renamed.
replace(File, Bytes, Mode) ->
    Stamp = integer_to_binary(erlang:system_time(nanosecond)),
    Base = unicode:characters_to_binary(File),
    Temp = <<Base/binary, ".", Stamp/binary, ".tmp">>,
    Backup = <<Base/binary, ".", Stamp/binary, ".bak">>,
    case file:open(Temp, [raw, write, binary, exclusive]) of
        {ok, Fd} ->
            try
                try
                    ok = file:change_mode(Temp, 8#600),
                    ok = file:write(Fd, Bytes),
                    ok = file:sync(Fd)
                after ok = file:close(Fd) end,
                case Mode of
                    new -> ok;
                    _ ->
                        ok = file:change_mode(Temp, Mode band 8#777),
                        ok = file:make_link(File, Backup)
                end,
                file:rename(Temp, File)
            catch
                error:{badmatch, {error, _} = Error} -> Error
            after file:delete(Temp) end;
        Error -> Error
    end.
