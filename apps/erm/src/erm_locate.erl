%% Owner of the local ECAI Locate window. Keep filesystem work out of GTKGS
%% and out of the system node. Each lane has at most one outstanding port.
-module(erm_locate).
-behaviour(gen_server).
-export([show/0, close/0, start_link/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(LIMIT, 100).

show() ->
    case whereis(?MODULE) of
        undefined ->
            case whereis(gtknode4) of
                undefined -> _ = erm_sup:start_gtknode4_on_demand();
                _ -> ok
            end,
            case gtknode4:await_ready(15000) of
                ok -> open();
                Error -> Error
            end;
        Pid -> gen_server:call(Pid, show)
    end.

open() ->
    Result = case whereis(erm_sup) of
        undefined -> gen_server:start({local, ?MODULE}, ?MODULE, [], []);
        Sup -> supervisor:start_child(Sup, #{id => ?MODULE, restart => temporary,
                                             start => {?MODULE, start_link, []}})
    end,
    case Result of
        {error, {already_started, Pid}} -> gen_server:call(Pid, show);
        Other -> Other
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
close() -> case whereis(?MODULE) of undefined -> ok; Pid -> gen_server:stop(Pid) end.

init([]) ->
    process_flag(sensitive, true),
    Monitor = monitor(process, gtkgs:start()),
    try
        ok = gtkgs:set_stylesheet(locate_style, css()),
        Window = build(),
        reveal(),
        {ok, scan(status, #{window => Window, monitor => Monitor, scan => idle,
            read => idle, timer => none, view => none, roots => [], hash => false,
            panel => closed, watch => idle, watch_timer => none, autostart => true,
            rows => [], selected => undefined})}
    catch _:_ ->
        cleanup(),
        {stop, locate_window_unavailable}
    end.

handle_call(show, _, S) ->
    reveal(),
    {reply, ok, scan(status, S)};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, locate_window, Event, _, _}, S) when Event =:= hidden; Event =:= destroy ->
    {stop, normal, S};
handle_info({'DOWN', M, process, _, _}, #{monitor := M} = S) ->
    {stop, normal, S};
handle_info({gtkgs, locate_dir, change, _, _}, S) ->
    Dir = input(locate_dir),
    case [R || #{<<"path">> := Path} = R <- maps:get(roots, S), Dir =:= Path] of
        [#{<<"hash">> := Hash}] -> {noreply, hash_mode(Hash, S)};
        _ -> {noreply, S}
    end;
handle_info({gtkgs, locate_query, change, _, _}, S) ->
    S1 = reset(S),
    case string:length(input(locate_query)) of
        0 -> {noreply, S1};
        N when N < 3 ->
            label(locate_message, "Press Enter to search for a short path fragment."),
            {noreply, S1};
        _ ->
            {noreply, S1#{timer := erlang:start_timer(200, self(), search)}}
    end;
handle_info({timeout, Ref, search}, #{timer := Ref} = S) ->
    {noreply, click(locate_search, S#{timer := none})};
handle_info({timeout, Ref, watch}, #{watch_timer := Ref, panel := schedule} = S) ->
    {noreply, watch_job(watch_poll, S#{watch_timer := none})};
handle_info({gtkgs, locate_query, keypress, _, ['Return' | _]}, S) ->
    {noreply, click(locate_search, S)};
handle_info({gtkgs, locate_results, select, _, [I | _]}, S) ->
    {noreply, select(at(I, maps:get(rows, S)), S)};
handle_info({gtkgs, locate_roots, select, _, [I | _]}, S) ->
    case at(I, maps:get(roots, S)) of
        #{<<"path">> := Path, <<"hash">> := Hash} ->
            set(locate_dir, {text, Path}),
            {noreply, hash_mode(Hash, S)};
        _ -> {noreply, S}
    end;
handle_info({gtkgs, Name, click, _, _}, S) ->
    {noreply, click(Name, S)};
handle_info({locate_done, Pid, Result}, S) ->
    {noreply, finish(Pid, Result, S)};
handle_info({'DOWN', _, process, Pid, _}, S) ->
    {noreply, finish(Pid, {error, <<"The local search worker stopped. Try again.">>}, S)};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) ->
    cancel_timer(S),
    cancel_poll(S),
    %% Explicit scans can finish after the window is closed.
    case maps:get(read, S) of {Pid, _, _} -> exit(Pid, kill); _ -> ok end,
    cleanup().

cleanup() ->
    try gtkgs:destroy(locate_window) catch _:_ -> ok end,
    try gtkgs:remove_stylesheet(locate_style) catch _:_ -> ok end.

reveal() ->
    set(locate_window, {show, true}),
    set(locate_query, {setfocus, true}).

click(locate_folders, S) -> toggle(folders, S);
click(locate_schedule, S) -> toggle(schedule, S);
click(locate_autostart, S) -> autostart(not maps:get(autostart, S), S);
click(locate_watch_save, S) -> save_schedule(S);
click(locate_watch_reload, S) -> watch_job(watch_reload, S);
click(locate_hash, S) -> hash_mode(not maps:get(hash, S), S);
click(locate_index, S) ->
    case input(locate_dir) of
        <<"/", _/binary>> = Path -> scan({index, Path, maps:get(hash, S)}, S);
        _ -> label(locate_summary, "Enter an absolute folder path beginning with /."), S
    end;
click(locate_update, S) -> scan(update, S);
click(locate_search, S) -> query(search, S);
click(locate_history, S) -> query(history, S);
click(locate_duplicates, S) -> request(duplicates, S);
click(locate_same, #{selected := #{<<"event">> := _, <<"sha256">> := Sha}} = S) when is_binary(Sha) ->
    request({version, Sha}, S);
click(locate_same, #{selected := #{<<"path">> := Path, <<"kind">> := <<"file">>} = Row} = S) when not is_map_key(<<"event">>, Row) ->
    request({same, Path}, S);
click(locate_copy, #{selected := #{<<"path">> := Path}} = S) ->
    copy(Path, "Path copied."), S;
click(locate_digest, #{selected := #{<<"sha256">> := Sha}} = S) when is_binary(Sha) ->
    copy(Sha, "SHA-256 copied."), S;
click(_, S) -> S.

copy(Text, Message) ->
    case gtkgs:config(locate_window, {clipboard_text, Text}) of
        ok -> label(locate_message, Message);
        _ -> label(locate_message, "Clipboard unavailable.")
    end.

toggle(Tab, #{panel := Tab} = S) -> panel(closed, S);
toggle(Tab, S) -> panel(Tab, S).

panel(Tab, S) ->
    cancel_poll(S),
    set(locate_panel, {show, Tab =:= folders}),
    set(locate_schedule_panel, {show, Tab =:= schedule}),
    label(locate_folders, case Tab of folders -> "Hide folders"; _ -> "Folders" end),
    label(locate_schedule, case Tab of schedule -> "Close schedule"; _ -> "Schedule" end),
    S1 = S#{panel := Tab, watch_timer := none},
    case Tab of
        schedule -> watch_job(watch_load, S1);
        folders -> set(locate_dir, {setfocus, true}), S1;
        closed -> set(locate_query, {setfocus, true}), S1
    end.

autostart(On, S) ->
    label(locate_autostart, case On of
        true -> "Start with ERM · On";
        false -> "Start with ERM · Off"
    end),
    S#{autostart := On}.

save_schedule(S) ->
    Seconds = string:trim(input(locate_interval)),
    Daily = string:trim(input(locate_daily)),
    Valid = re:run(Seconds, <<"^[0-9]{1,5}$">>, [{capture, none}]) =:= match
            andalso binary_to_integer(Seconds) >= 1 andalso binary_to_integer(Seconds) =< 86400,
    Time = Daily =:= <<>> orelse
        re:run(Daily, <<"^([01][0-9]|2[0-3]):[0-5][0-9]$">>, [{capture, none}]) =:= match,
    case {Valid, Time} of
        {false, _} -> label(locate_schedule_note, "Enter a rescan interval from 1 to 86400 seconds."), S;
        {_, false} -> label(locate_schedule_note, "Enter local time as HH:MM, or leave it blank."), S;
        _ -> watch_job({watch_save, #{enabled => maps:get(autostart, S),
                interval => binary_to_integer(Seconds), rescan_at => Daily}}, S)
    end.

cancel_poll(#{watch_timer := none}) -> ok;
cancel_poll(#{watch_timer := T}) -> erlang:cancel_timer(T).

%% UI polling only reads the ERM worker's status. It never launches a scan
%% or replaces edits while the user is typing.
watch_job(Job, #{watch := {Pid, Ref, watch_poll}} = S) ->
    demonitor(Ref, [flush]), exit(Pid, kill),
    watch_job(Job, S#{watch := idle});
watch_job(Job, #{watch := idle} = S) ->
    cancel_poll(S),
    case Job of
        watch_poll -> ok;
        _ ->
            watch_controls(false),
            label(locate_schedule_note, case Job of
                watch_load -> "Reading schedule…";
                watch_reload -> "Reloading saved settings…";
                _ -> "Saving schedule…"
            end)
    end,
    S#{watch := worker(Job), watch_timer := none};
watch_job(_, S) -> S.

watch_controls(On) ->
    [enable(W, On) || W <- [locate_autostart, locate_interval, locate_daily,
                            locate_watch_save, locate_watch_reload]].

watch_reply(Job, Reply, S) ->
    case Job of watch_poll -> ok; _ -> watch_controls(true) end,
    S1 = case Reply of
        #{state := State, enabled := Enabled, interval := Secs, rescan_at := At} = Info ->
            label(locate_watch_state, watch_state(State, maps:get(last_scan, Info, undefined))),
            case Job of
                watch_poll -> S;
                _ ->
                    label(locate_schedule_note, case Job of
                        {watch_save, _} -> "Schedule saved.";
                        watch_reload -> "Saved settings reloaded.";
                        _ -> "Only indexed folders are watched. Leave daily time blank to skip the extra scan."
                    end),
                    set(locate_interval, {text, integer_to_binary(Secs)}),
                    set(locate_daily, {text, At}),
                    autostart(Enabled, S)
            end;
        _ ->
            case Job of
                watch_poll -> label(locate_watch_state, "Watcher unavailable");
                watch_load ->
                    label(locate_watch_state, "Watcher unavailable"),
                    label(locate_schedule_note, "Start the ERM desktop and reopen Schedule.");
                _ -> label(locate_schedule_note, watch_failure(Reply))
            end,
            S
    end,
    case maps:get(panel, S1) of
        schedule -> S1#{watch_timer := erlang:start_timer(3000, self(), watch)};
        _ -> S1
    end.

watch_failure({error, not_started}) -> "Watcher unavailable. Start the ERM desktop and reload.";
watch_failure({error, invalid_schedule}) -> "Invalid schedule. Check the saved settings or save a new schedule.";
watch_failure({error, schedule_write_failed}) -> "Could not save. Check access to the ERM configuration folder.";
watch_failure({error, Message}) when is_binary(Message) -> single_line(Message);
watch_failure(_) -> "Could not apply schedule settings. Check the ERM watcher and reload.".

watch_state(State, Last) ->
    Label = case State of
        running -> "Watching";
        starting -> "Starting watcher";
        stopping -> "Stopping watcher";
        retrying -> "Retrying watcher";
        disabled -> "Automatic scans off";
        external -> "Another watcher is active";
        stopped -> "Watcher stopped";
        error -> "Check saved schedule";
        _ -> "Watcher unavailable"
    end,
    case Last of
        N when is_integer(N) ->
            {{Y,M,D}, {H,Min,Sec}} = calendar:system_time_to_local_time(N, second),
            fmt("~ts  ·  Last scan ~4..0B-~2..0B-~2..0B  ~2..0B:~2..0B:~2..0B",
                [Label, Y, M, D, H, Min, Sec]);
        _ -> Label
    end.

hash_mode(Hash, S) ->
    label(locate_hash, case Hash of true -> "SHA-256 on"; false -> "SHA-256 off" end),
    label(locate_hash_hint, case Hash of
        true -> "SHA-256 reads each file to find matching copies. The setting is saved per folder.";
        false -> "Index paths only. Turning off hashing keeps earlier digests in history."
    end),
    S#{hash := Hash}.

scan(Job, #{scan := idle} = S) ->
    label(locate_summary, case Job of
        status -> "Reading the local index…";
        _ -> "Indexing… You can keep searching the last completed scan."
    end),
    enable(locate_index, false), enable(locate_update, false),
    S#{scan := worker(Job)};
scan(_, S) -> S.

query(Kind, S) ->
    case input(locate_query) of
        <<>> -> reset(S);
        Q -> request({Kind, Q}, S)
    end.

cancel_timer(#{timer := none}) -> ok;
cancel_timer(#{timer := T}) -> erlang:cancel_timer(T).

reset(S) ->
    cancel_timer(S),
    set(locate_results, [{items, []}, {selected_index, -1}]),
    label(locate_message, "Enter part of a filename or path to search."),
    select(undefined, S#{timer := none, rows := [], view := none}).

%% Keep just the latest requested view. A late reply, including one from
%% before a committed scan, never replaces a more recent selection.
request(View, S) ->
    S1 = reset(S),
    label(locate_message, case View of
        duplicates -> "Checking duplicate files…";
        {same, _} -> "Checking file contents…";
        {version, _} -> "Looking for this version…";
        _ -> "Searching…"
    end),
    start_read(S1#{view := {make_ref(), View}}).

start_read(#{view := none} = S) -> S;
start_read(#{read := idle, view := View} = S) -> S#{read := worker(View)};
start_read(S) -> S.

worker(Job) ->
    Owner = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Result = try run(Job)
            catch error:undef -> {error, <<"Install the ECAI Locate client with ERM.">>};
                  _:_ -> {error, <<"The local Locate service is unavailable.">>}
            end,
        Owner ! {locate_done, self(), Result}
    end),
    {Pid, Ref, Job}.

run(Job) when Job =:= watch_load; Job =:= watch_poll -> erm_locate_watch:status();
run(watch_reload) -> watch_result(erm_locate_watch:reload());
run({watch_save, Opts}) -> watch_result(erm_locate_watch:configure(Opts));
run(status) -> ecai_locate:status();
run(update) -> ecai_locate:update();
run({index, Path, Hash}) -> ecai_locate:index(Path, #{hash => Hash});
run({_, {search, Q}}) -> ecai_locate:search(Q, #{ignore_case => true, limit => ?LIMIT});
run({_, {history, Q}}) -> ecai_locate:history(Q, #{ignore_case => true, limit => ?LIMIT});
run({_, {version, Sha}}) -> ecai_locate:sha256(Sha, #{limit => ?LIMIT});
run({_, {same, Path}}) -> ecai_locate:same_as(Path, #{limit => ?LIMIT});
run({_, duplicates}) -> ecai_locate:duplicates(#{min_size => 1, limit => ?LIMIT}).

watch_result(ok) -> erm_locate_watch:status();
watch_result(Error) -> Error.

finish(Pid, Reply, #{watch := {Pid, Ref, Job}} = S) ->
    demonitor(Ref, [flush]),
    watch_reply(Job, Reply, S#{watch := idle});
finish(Pid, Reply, #{scan := {Pid, Ref, Job}} = S) ->
    demonitor(Ref, [flush]),
    enable(locate_index, true),
    S1 = S#{scan := idle},
    case Reply of
        {ok, #{<<"roots">> := Roots} = Info} ->
            render_summary(Info),
            enable(locate_update, Roots =/= []),
            S2 = S1#{roots := Roots},
            S3 = case {maps:get(panel, S2), Job, Roots} of
                {schedule, _, _} -> S2;
                {_, _, []} -> panel(folders, S2);
                {_, status, _} -> S2;
                _ -> panel(closed, S2)
            end,
            case {Job, Roots, maps:get(view, S3)} of
                {status, _, _} -> S3;
                {_, [], _} -> S3;
                {_, _, none} -> S3;
                {_, _, {_, View}} -> request(View, S3)
            end;
        _ ->
            enable(locate_update, maps:get(roots, S1) =/= []),
            label(locate_summary, failure(Reply)), S1
    end;
finish(Pid, Reply, #{read := {Pid, Ref, View}} = S) ->
    demonitor(Ref, [flush]),
    S1 = S#{read := idle},
    case maps:get(view, S) of
        View -> render_results(element(2, View), Reply, S1);
        _ -> start_read(S1)
    end;
finish(_, _, S) -> S.

failure({error, Message}) when is_binary(Message) -> single_line(Message);
failure(_) -> "Unexpected response from ECAI Locate.".

render_summary(#{<<"roots">> := Roots} = Info) ->
    Text = case Roots of
        [] -> "Add a folder to start searching.";
        _ -> fmt("~B paths  ·  ~B hashed  ·  ~B skipped", [maps:get(<<"count">>, Info),
             maps:get(<<"hashed">>, Info), maps:get(<<"skipped">>, Info, 0)])
    end,
    label(locate_summary, Text),
    set(locate_roots, [{items, [root_line(R) || R <- Roots]}, {selected_index, -1},
                       {show, Roots =/= []}]).

root_line(R) ->
    fmt("~ts~ts  ·  ~B paths  ·  ~ts", [
        case maps:get(<<"online">>, R, true) of true -> ""; _ -> "Offline  ·  " end,
        single_line(maps:get(<<"path">>, R)), maps:get(<<"count">>, R),
        case maps:get(<<"hash">>, R) of true -> "SHA-256"; _ -> "Paths only" end]).

render_results(View, {ok, #{<<"results">> := Rows} = Page}, S) ->
    Count = length(Rows),
    Items = [item(View, R) || R <- Rows],
    set(locate_results, [{items, Items}, {selected_index, case Rows of [] -> -1; _ -> 0 end},
                         {scroll_y, 0}]),
    Title = case View of
        duplicates -> "Duplicates by SHA-256";
        {history, _} -> "Path history";
        {same, _} -> "Matching content";
        {version, _} -> "Current copies of the recorded version";
        _ -> "Matching paths"
    end,
    Message = case {View, Count, maps:get(<<"truncated">>, Page, false)} of
        {duplicates, 0, _} -> "No duplicates found. Turn on SHA-256 and index the folders to compare.";
        {_, _, true} -> fmt("~ts  ·  showing the first ~B", [Title, Count]);
        _ -> fmt("~ts  ·  ~B", [Title, Count])
    end,
    label(locate_message, Message),
    select(at(0, Rows), S#{rows := Rows});
render_results(_, Error, S) ->
    label(locate_message, failure(Error)), S.

item(View, #{<<"path">> := Path} = R) ->
    Tag = case View of
        {history, _} -> fmt("~ts  ~ts", [stamp(maps:get(<<"at">>, R, 0)), maps:get(<<"event">>, R)]);
        duplicates -> binary:part(maps:get(<<"sha256">>, R), 0, 12);
        _ -> case maps:get(<<"kind">>, R) of
            <<"dir">> -> "Folder";
            _ -> size_label(maps:get(<<"size">>, R, 0))
        end
    end,
    fmt("~ts   ·   ~ts", [Tag, single_line(Path)]).

stamp(Sec) -> calendar:system_time_to_rfc3339(Sec, [{unit, second}, {offset, "Z"}]).

size_label(B) when B >= 1073741824 -> fmt("~.1f GiB", [B / 1073741824]);
size_label(B) when B >= 1048576 -> fmt("~.1f MiB", [B / 1048576]);
size_label(B) when B >= 1024 -> fmt("~.1f KiB", [B / 1024]);
size_label(B) -> fmt("~B B", [B]).

at(I, Rows) when is_integer(I), I >= 0, I < length(Rows) -> lists:nth(I + 1, Rows);
at(_, _) -> undefined.

select(Row, S) ->
    HasRow = is_map(Row),
    Digest = case HasRow of true -> maps:get(<<"sha256">>, Row, null); false -> null end,
    enable(locate_copy, HasRow),
    enable(locate_digest, is_binary(Digest)),
    Historical = HasRow andalso maps:is_key(<<"event">>, Row),
    label(locate_same, case Historical of true -> "Find this version"; false -> "Same content" end),
    enable(locate_same, HasRow andalso maps:get(<<"kind">>, Row, <<>>) =:= <<"file">>
                       andalso (not Historical orelse is_binary(Digest))),
    case HasRow of
        true ->
            Path = single_line(maps:get(<<"path">>, Row)),
            label(locate_detail, case is_binary(Digest) of
                true ->
                    State = case maps:get(<<"verified">>, Row, false) of
                        true -> "Verified"; _ -> "Recorded"
                    end,
                    fmt("~ts~n~ts SHA-256  ~ts", [Path, State, Digest]);
                false -> Path
            end);
        false -> label(locate_detail, "Select a result to view its full path and any recorded digest.")
    end,
    S#{selected := Row}.

%% Preserve the original bytes for actions. Embedded tabs or newlines must
%% never turn a single filename into additional apparent rows.
single_line(B) -> re:replace(B, <<"[\\x00-\\x1f\\x7f]">>, <<"�"/utf8>>, [global, {return, binary}]).

build() ->
    W = widget(window, locate_window, gtkgs:server(), [
        {title, "ECAI Locate"}, {width, 960}, {height, 680}, {min_width, 600}, {min_height, 500},
        {class, "erm_locate"}, {wm_class, "erm_locate"}, {wm_instance, "erm_locate"}]),
    Root = widget(frame, undefined, W, [{orient, vertical}, {spacing, 12}, {margin, 20}, {expand, true}]),
    Header = row(Root),
    widget(label, undefined, Header, [{label, "ECAI Locate"}, {class, "locate_title"}]),
    text(Header, locate_summary, "Reading the local index…", "locate_muted"),
    button(Header, locate_folders, "Folders", []),
    button(Header, locate_schedule, "Schedule", []),
    button(Header, locate_update, "Update all", [{enable, false}]),
    schedule_panel(Root),
    Panel = widget(frame, locate_panel, Root, [{orient, vertical}, {spacing, 8}, {class, "locate_panel"},
                                             {show, false}]),
    text(Panel, locate_hash_hint, "Index paths only. Turn on SHA-256 to find duplicate files.", "locate_muted"),
    Form = row(Panel),
    entry(Form, locate_dir, "Absolute folder path", [{change_events, true}]),
    button(Form, locate_hash, "SHA-256 off", [{tooltip, "Toggle content hashing for this folder"}]),
    button(Form, locate_index, "Index folder", [{class, "locate_primary"}]),
    widget(listbox, locate_roots, Panel, [{items, []}, {min_height, 75}, {vexpand, false},
                                         {show, false}, {accessible_label, "Indexed folders"}]),
    Bar = row(Root),
    entry(Bar, locate_query, "Find a filename or path…", [{change_events, true}]),
    button(Bar, locate_search, "Search", [{class, "locate_primary"}]),
    button(Bar, locate_history, "History", [{tooltip, "Recorded changes for paths matching this text"}]),
    button(Bar, locate_duplicates, "Duplicates", [{tooltip, "Check non-empty files across hashed folders"}]),
    text(Root, locate_message, "Enter part of a filename or path to search.", "locate_message"),
    widget(listbox, locate_results, Root, [{items, []}, {expand, true}, {min_height, 115},
                                           {accessible_label, "Search results"}]),
    Details = widget(scrolled, undefined, Root, [{orient, vertical}, {min_height, 56},
                                                 {vexpand, false}, {class, "locate_panel"}]),
    widget(label, locate_detail, Details, [{label, "Select a result to view its full path and any recorded digest."},
        {align, fill}, {wrap, true}, {max_width_chars, 90}, {selectable, true}, {class, "locate_detail"}]),
    Actions = row(Root),
    button(Actions, locate_copy, "Copy path", [{enable, false}]),
    button(Actions, locate_digest, "Copy SHA-256", [{enable, false}]),
    button(Actions, locate_same, "Same content", [{enable, false}, {tooltip, "Find matching indexed copies of this file or recorded version"}]),
    W.

schedule_panel(Root) ->
    Panel = widget(frame, locate_schedule_panel, Root, [{orient, vertical}, {spacing, 8},
                                                        {class, "locate_panel"}, {show, false}]),
    Controls = row(Panel),
    button(Controls, locate_autostart, "Start with ERM · On", [{enable, false}]),
    text(Controls, locate_watch_state, "Checking watcher…", "locate_message"),
    button(Controls, locate_watch_reload, "Reload", [{enable, false},
        {tooltip, "Discard unsaved edits and reload the saved schedule"}]),
    button(Controls, locate_watch_save, "Save", [{enable, false}, {class, "locate_primary"}]),
    Fields = row(Panel),
    widget(label, undefined, Fields, [{label, "Rescan every"}]),
    entry(Fields, locate_interval, "Seconds", [{width_chars, 6}, {text, "300"}, {enable, false}]),
    widget(label, undefined, Fields, [{label, "seconds"}]),
    widget(label, undefined, Fields, [{label, "Daily at"}]),
    entry(Fields, locate_daily, "HH:MM", [{width_chars, 6}, {enable, false}]),
    widget(label, undefined, Fields, [{label, "local time"}]),
    text(Panel, locate_schedule_note, "Reading schedule…", "locate_muted").

widget(Type, Name, Parent, Options) ->
    {gtkgs_ref, _, _} = gtkgs:create(Type, Name, Parent, Options).

row(P) -> widget(frame, undefined, P, [{orient, horizontal}, {spacing, 8}, {hexpand, true}]).
text(P, Name, Label, Class) ->
    widget(label, Name, P, [{label, Label}, {class, Class}, {align, fill}, {wrap, true},
                            {hexpand, true}, {max_width_chars, 80}]).
button(P, Name, Label, Opts) -> widget(button, Name, P, [{label, Label} | Opts]).
entry(P, Name, Hint, Opts) ->
    widget(entry, Name, P, [{placeholder, Hint}, {accessible_label, Hint}, {hexpand, true} | Opts]).
set(Name, Options) -> ok = gtkgs:config(Name, Options).
label(Name, Text) -> set(Name, {label, Text}).
enable(Name, Enabled) -> set(Name, {enable, Enabled}).
input(Name) -> case gtkgs:read(Name, text) of B when is_binary(B) -> B; _ -> <<>> end.
fmt(F, Args) -> unicode:characters_to_binary(io_lib:format(F, Args)).

css() -> <<".erm_locate { background: #101820; color: #f4f7fc; }"
".erm_locate label { color: #e7eef5; }"
".erm_locate .locate_title { font-weight: 700; font-size: 22px; margin-right: 8px; }"
".erm_locate .locate_muted { color: #b6c7d6; }"
".erm_locate .locate_panel { background: #192632; padding: 10px; border-radius: 10px; }"
".erm_locate .locate_message { color: #89e3ce; font-weight: 600; }"
".erm_locate .locate_detail { font-family: monospace; font-size: 13px; }"
".erm_locate list { background: #15212c; border-radius: 8px; }"
".erm_locate row { border-bottom: 1px solid #21313d; }"
".erm_locate row:hover { background: #203440; }"
".erm_locate row:selected { background: #214c51; }"
".erm_locate button, .erm_locate entry { background: #21323f; color: #f4f7fc; border-radius: 8px;"
" border: 1px solid #385062; padding: 7px 12px; box-shadow: none; }"
".erm_locate entry { background: #0e171f; min-height: 25px; caret-color: #89e3ce; }"
".erm_locate entry:focus-within { border-color: #6bceb9; }"
".erm_locate button:hover { background: #304758; }"
".erm_locate button.locate_primary { background: #89e3ce; border-color: #89e3ce; }"
".erm_locate button.locate_primary:hover { background: #a6efdf; }"
".erm_locate .locate_primary label { color: #10262b; font-weight: 600; }"
".erm_locate button:disabled { opacity: 0.48; }">>.
