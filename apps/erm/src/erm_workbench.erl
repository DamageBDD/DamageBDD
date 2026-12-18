%% Native view of the local Workbench ledger. The desktop can request status,
%% recall and explicit worktree creation. It never executes model suggestions.
-module(erm_workbench).
-behaviour(gen_server).
-export([show/0, start_link/0, close/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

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
    case whereis(erm_sup) of
        undefined -> gen_server:start({local, ?MODULE}, ?MODULE, [], []);
        Sup -> supervisor:start_child(Sup, #{id => ?MODULE, restart => temporary,
                                             start => {?MODULE, start_link, []}})
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
close() -> case whereis(?MODULE) of undefined -> ok; Pid -> gen_server:stop(Pid) end.

init([]) ->
    process_flag(sensitive, true),
    Monitor = monitor(process, gtkgs:start()),
    try
        ok = gtkgs:set_themed_stylesheet(workbench_style, css()),
        Repo = os:getenv("ERM_WORK_REPO", ""),
        W = build(Repo),
        reveal(),
        S = #{window => W, monitor => Monitor, job => idle, rows => [], repos => [],
              path => undefined, command => <<>>, extra => <<>>, selected => undefined},
        {ok, submit(repos, ["repos"], S)}
    catch _:_ ->
        cleanup(),
        {stop, workbench_unavailable}
    end.

handle_call(show, _, S) -> reveal(), {reply, ok, S};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, wb_window, Event, _, _}, S) when Event =:= hidden; Event =:= destroy ->
    {stop, normal, S};
handle_info({'DOWN', M, process, _, _}, #{monitor := M} = S) ->
    {stop, normal, S};
handle_info({gtkgs, wb_repo, change, _, _}, #{job := idle} = S) ->
    message("Select a saved checkout or choose Trust & open."),
    set(wb_recent, {selected_index, -1}),
    set(wb_forget, {enable, saved(input(wb_repo), S)}),
    {noreply, clear(S#{selected := undefined})};
handle_info({gtkgs, wb_recent, select, _, [I | _]}, #{job := idle, repos := Repos} = S)
        when is_integer(I), I >= 0, I < length(Repos) ->
    #{<<"path">> := Path} = lists:nth(I + 1, Repos),
    set(wb_repo, {text, Path}),
    {noreply, request(status, S#{selected := undefined})};
handle_info({gtkgs, wb_trust, click, _, _}, S) -> {noreply, request(trust, S)};
handle_info({gtkgs, wb_forget, click, _, _}, S) -> {noreply, request(forget, S)};
handle_info({gtkgs, wb_repo, keypress, _, ['Return' | _]}, S) ->
    {noreply, request(status, S)};
handle_info({gtkgs, wb_query, keypress, _, ['Return' | _]}, S) ->
    {noreply, request(find, S)};
handle_info({gtkgs, wb_refresh, click, _, _}, S) -> {noreply, request(status, S)};
handle_info({gtkgs, wb_find, click, _, _}, S) -> {noreply, request(find, S)};
handle_info({gtkgs, wb_new, click, _, _}, S) -> {noreply, request(new, S)};
handle_info({gtkgs, wb_rows, select, _, [I | _]}, #{rows := Rows} = S)
        when is_integer(I), I >= 0, I < length(Rows) ->
    {noreply, select(lists:nth(I + 1, Rows), S)};
handle_info({gtkgs, wb_copy, click, _, _}, #{path := Path} = S) when is_binary(Path) ->
    case gtkgs:config(wb_window, {clipboard_text, Path}) of
        ok -> message("Worktree path copied.");
        _ -> message("Clipboard unavailable.")
    end,
    {noreply, S};
handle_info({gtkgs, wb_copy_extra, click, _, _}, #{extra := Extra} = S) when Extra =/= <<>> ->
    case gtkgs:config(wb_window, {clipboard_text, Extra}) of
        ok -> message("Path copied.");
        _ -> message("Clipboard unavailable.")
    end,
    {noreply, S};
handle_info({gtkgs, wb_copy_command, click, _, _}, #{command := Cmd} = S) when Cmd =/= <<>> ->
    case gtkgs:config(wb_window, {clipboard_text, Cmd}) of
        ok -> message("Command copied. Review before running.");
        _ -> message("Clipboard unavailable.")
    end,
    {noreply, S};
handle_info({work_done, Pid, Result}, #{job := {Pid, Ref, Kind}} = S) ->
    demonitor(Ref, [flush]),
    controls(true),
    set(wb_forget, {enable, saved(input(wb_repo), S)}),
    {noreply, render(Kind, Result, S#{job := idle})};
handle_info({'DOWN', Ref, process, _, _}, #{job := {_, Ref, _}} = S) ->
    controls(true),
    message("Workbench stopped. Refresh before retrying."),
    {noreply, S#{job := idle}};
handle_info(_, S) -> {noreply, S}.

%% A bounded job may finish even if the window closes. Never cancel a
%% worktree transaction because the user closed a window.
terminate(_, _) -> cleanup().

cleanup() ->
    try gtkgs:destroy(wb_window) catch _:_ -> ok end,
    try gtkgs:remove_stylesheet(workbench_style) catch _:_ -> ok end.

reveal() ->
    set(wb_window, {show, true}),
    set(case input(wb_repo) of <<>> -> wb_repo; _ -> wb_query end, {setfocus, true}).

request(_, #{job := Job} = S) when Job =/= idle -> S;
request(Kind, S) ->
    Repo = input(wb_repo),
    Query = string:trim(input(wb_query)),
    Scope = string:trim(input(wb_scope)),
    case {filename:pathtype(Repo), Kind, Query, Scope} of
        {absolute, trust, _, _} -> submit(trust, ["trust", Repo], S);
        {absolute, forget, _, _} -> submit(forget, ["forget", Repo], S);
        {absolute, new, <<>>, _} -> message("Describe the new work first."), S;
        {absolute, new, _, <<>>} -> message("Set the source scope first."), S;
        {absolute, find, <<>>, _} -> request(status, S);
        {absolute, _, <<"-", _/binary>>, _} when Kind =/= status ->
            message("Start the description with a word."), S;
        {absolute, _, _, _} ->
            Args = case Kind of
                status -> ["status"];
                find -> ["find", Query];
                new -> ["new", Query, "--scope", Scope]
            end,
            case saved(Repo, S) of
                true -> submit(Kind, ["--repo", Repo | Args], S);
                false ->
                    message("Inspect this checkout, then choose Trust & open."),
                    clear(S)
            end;
        _ -> message("Enter the absolute path of a trusted Git checkout."), clear(S)
    end.

saved(Path, S) ->
    lists:any(fun(#{<<"path">> := P}) -> P =:= Path end, maps:get(repos, S)).

submit(Kind, Args, S) ->
    controls(false),
    set(wb_forget, {enable, false}),
    message(case Kind of new -> "Creating a worktree…"; _ -> "Loading work…" end),
    Owner = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Owner ! {work_done, self(), run(Args)}
    end),
    (clear(S))#{job := {Pid, Ref, Kind}}.

run(Args) ->
    %% The monitored worker shares the CLI's validation and repository locks.
    %% All requests use explicit paths without changing the desktop VM's cwd.
    case erm_work:request(Args) of
        {ok, Result} -> Result;
        {error, Reason} -> {error, line(Reason)}
    end.

render(_, {error, Text}, S) ->
    set(wb_forget, {enable, saved(input(wb_repo), S)}),
    message(Text), S;
render(Kind, #{<<"repos">> := Repos} = Data, S) ->
    Path = case {Kind, input(wb_repo), Repos} of
        {forget, _, _} -> <<>>;
        {trust, _, _} -> maps:get(<<"trusted">>, Data);
        {repos, <<>>, [#{<<"path">> := First} | _]} -> First;
        {repos, Configured, _} -> Configured
    end,
    set(wb_repo, {text, Path}),
    set(wb_recent, [{items, [repo_label(R) || R <- Repos]},
                    {selected_index, index_of(Path, [P || #{<<"path">> := P} <- Repos], -1)},
                    {show, Repos =/= []}]),
    S1 = S#{repos := Repos, selected := undefined},
    case {Kind, Path, saved(Path, S1)} of
        {forget, _, _} -> message("Forgot checkout. All files and work items are preserved."), S1;
        {_, <<>>, _} -> message("Enter the absolute path of a checkout you trust."), S1;
        {_, _, false} -> message("Inspect this checkout, then choose Trust & open."), S1;
        _ -> request(status, S1)
    end;
render(new, #{<<"title">> := Title, <<"path">> := _} = Item, S) when is_binary(Title) ->
    set(wb_query, {text, <<>>}),
    message("Worktree created. Refresh to show all work."),
    rows([Item], S);
render(Kind, #{<<"items">> := Items} = Data, S) when is_list(Items) ->
    Findings = [line(F) || F <- maps:get(<<"findings">>, Data, []), is_binary(F),
                           not is_inbox_finding(F)],
    Patches = [<<"Patch  ·  "/utf8, (line(N))/binary>> ||
                   #{<<"name">> := N} <- maps:get(<<"inbox">>, Data, []), is_binary(N)],
    Attention = Findings ++ Patches,
    set(wb_ecai, {label, ecai_status(maps:get(<<"ecai">>, Data, #{}))}),
    set(wb_attention, {items, lists:sublist(Attention, 100)}),
    Limit = case length(Items) > 100 orelse length(Attention) > 100 of
        true -> "   ·   First 100 per list";
        false -> ""
    end,
    message([count(Items, "work item", "work items"), "   ·   ",
             count(Findings, "finding", "findings"), "   ·   ",
             count(Patches, "inbox patch", "inbox patches"), Limit]),
    S1 = rows(lists:sublist(Items, 100), S),
    case {Kind, Items} of
        {find, []} -> set(wb_hint, {label, "Try another description or create a worktree for this request."});
        {_, []} -> set(wb_hint, {label, "Describe a task above, check its scope and choose Create worktree."});
        _ -> ok
    end,
    S1;
render(_, _, S) -> message("Unexpected response. Check erm work status."), S.

repo_label(#{<<"available">> := true, <<"path">> := Path}) -> line(Path);
repo_label(#{<<"path">> := Path, <<"reason">> := Why}) ->
    <<(line(Path))/binary, "  ·  "/utf8, (line(Why))/binary>>.

index_of(Key, Keys, Fallback) ->
    case lists:splitwith(fun(X) -> X =/= Key end, Keys) of
        {_, []} -> Fallback;
        {Previous, _} -> length(Previous)
    end.

is_inbox_finding(<<"Unassigned patch ", _/binary>>) -> true;
is_inbox_finding(_) -> false.

count([_], Single, _) -> ["1 ", Single];
count(Items, _, Plural) -> [integer_to_list(length(Items)), " ", Plural].

ecai_status(#{<<"connected">> := true, <<"current">> := true, <<"unavailable">> := [],
              <<"repairs">> := R, <<"integration">> := I, <<"vulnerabilities">> := V}) ->
    unicode:characters_to_binary(io_lib:format(
        "ECAI snapshot   ·   ~B repairs   ·   ~B integration jobs   ·   ~B vulnerability records", [R, I, V]));
ecai_status(#{<<"connected">> := true, <<"current">> := false}) ->
    "ECAI snapshot is stale or belongs to another main commit.";
ecai_status(#{<<"connected">> := true}) -> "Some ECAI queues are unavailable.";
ecai_status(_) -> "ECAI snapshot unavailable. Local work is searchable.".

clear(S) ->
    set(wb_ecai, {label, ""}),
    set(wb_attention, {items, []}),
    rows([], S).

rows(Rows, S) ->
    Labels = [row_label(R) || R <- Rows],
    S1 = S#{rows := Rows},
    case Rows of
        [] ->
            set(wb_rows, [{items, []}, {selected_index, -1}]),
            set(wb_detail, {label, "Select a work item to see its scope and worktree."}),
            set(wb_copy, {enable, false}),
            set(wb_copy_extra, {show, false}),
            set(wb_copy_command, {enable, false}),
            set(wb_hint, {label, "Select a work item for guidance."}),
            set(wb_command, {label, <<>>}),
            S1#{path := undefined, command := <<>>, extra := <<>>};
        [_ | _] ->
            I = index_of(maps:get(selected, S1), [maps:get(<<"id">>, R) || R <- Rows], 0),
            set(wb_rows, [{items, Labels}, {selected_index, I}]),
            select(lists:nth(I + 1, Rows), S1)
    end.

row_label(#{<<"title">> := Title, <<"state">> := State}) when is_binary(Title), is_binary(State) ->
    Label = binary:replace(line(State), <<"_">>, <<" ">>, [global]),
    <<(line(Title))/binary, "  ·  "/utf8, Label/binary>>;
row_label(_) -> <<"Unavailable item">>.

select(#{<<"scope">> := Scope, <<"path">> := Path} = Row, S) when is_binary(Path), is_binary(Scope) ->
    Hint = line(maps:get(<<"hint">>, Row, <<>>)),
    Extra = line(maps:get(<<"detail">>, Row, <<>>)),
    Cmd = maps:get(<<"command">>, Row, <<>>),
    Detail = case Extra =:= <<>> orelse Extra =:= Path of
        true -> Hint;
        false -> <<Hint/binary, "\n", Extra/binary>>
    end,
    set(wb_detail, {label, <<(line(Scope))/binary, "  ·  "/utf8, (line(Path))/binary>>}),
    set(wb_copy, {enable, Path =/= <<>>}),
    ExtraLabel = case filename:extension(Extra) of
        <<".gz">> -> "Copy archive path";
        <<".log">> -> "Copy log path";
        _ -> "Copy location"
    end,
    set(wb_copy_extra, [{label, ExtraLabel}, {show, Extra =/= <<>> andalso Extra =/= Path}]),
    set(wb_hint, {label, Detail}),
    set(wb_command, {label, line(Cmd)}),
    set(wb_copy_command, {enable, Cmd =/= <<>>}),
    S#{path := Path, selected := maps:get(<<"id">>, Row), command := Cmd, extra := Extra};
select(_, S) ->
    set(wb_detail, {label, "No worktree recorded."}),
    set(wb_copy, {enable, false}),
    S#{path := undefined}.

line(B) -> re:replace(B, <<"[\\x00-\\x1f\\x7f]">>, <<" "/utf8>>, [global, {return, binary}]).

controls(On) ->
    [set(N, {enable, On}) || N <- [wb_repo, wb_trust, wb_recent, wb_refresh, wb_query, wb_scope, wb_new, wb_find]].
input(N) -> case gtkgs:read(N, text) of B when is_binary(B) -> B; _ -> <<>> end.
message(T) -> set(wb_note, {label, unicode:characters_to_binary(T)}).
set(N, Options) -> ok = gtkgs:config(N, Options).

build(Repo) ->
    W = widget(window, wb_window, gtkgs:server(), [
        {title, "ERM Workbench"}, {width, 990}, {height, 790}, {min_width, 760}, {min_height, 560},
        {class, "erm_workbench"}, {wm_class, "erm_workbench"}, {wm_instance, "erm_workbench"}]),
    Root = widget(frame, undefined, W, [{orient, vertical}, {margin, 18}, {spacing, 8}, {expand, true}]),
    Header = row(Root),
    label(Header, undefined, "Workbench", "wb_title"),
    label(Header, wb_note, "Loading trusted repositories…", "wb_note"),
    label(Root, undefined, "Trusted repositories", "wb_section"),
    widget(listbox, wb_recent, Root, [{items, []}, {min_height, 68}, {show, false},
                                      {accessible_label, "Trusted repositories"}]),
    RepoRow = row(Root),
    entry(RepoRow, wb_repo, "Absolute path to your trusted repository", [{text, Repo}, {change_events, true}]),
    button(RepoRow, wb_trust, "Trust & open", [{tooltip, "Remember this trusted Git checkout on this computer"}]),
    button(RepoRow, wb_refresh, "Refresh", []),
    button(RepoRow, wb_forget, "Forget", [{enable, false}, {tooltip, "Remove the saved path and preserve all work"}]),
    Search = row(Root),
    entry(Search, wb_query, "Describe your work. Press Enter to find it.", []),
    button(Search, wb_find, "Find", [{class, "wb_primary"}]),
    widget(label, undefined, Search, [{label, "Scope"}]),
    entry(Search, wb_scope, "New work scope", [{text, "apps/erm"}, {hexpand, false}, {width_chars, 12}]),
    button(Search, wb_new, "Create worktree", [{tooltip, "Create a branch and worktree for this description"}]),
    label(Root, undefined, "Work items", "wb_section"),
    widget(listbox, wb_rows, Root, [{items, []}, {expand, true}, {min_height, 120}, {accessible_label, "Work items"}]),
    Details = row(Root),
    label(Details, wb_detail, "Select a work item to see its scope and worktree.", "wb_path"),
    button(Details, wb_copy, "Copy path", [{enable, false}]),
    Next = row(Root),
    label(Next, undefined, "Next step", "wb_section"),
    button(Next, wb_copy_extra, "Copy location", [{show, false}]),
    button(Next, wb_copy_command, "Copy command", [{enable, false}, {class, "wb_primary"},
                                                  {tooltip, "Copy to the clipboard without running"}]),
    label(Root, wb_hint, "Select a work item for guidance.", "wb_note"),
    label(Root, wb_command, "", "wb_path"),
    Footer = row(Root),
    label(Footer, undefined, "Findings and patch inbox", "wb_section"),
    label(Footer, wb_ecai, "", "wb_ecai"),
    widget(listbox, wb_attention, Root, [{items, []}, {expand, true}, {min_height, 80},
                                        {accessible_label, "Findings and patch inbox"}]),
    W.

widget(T, N, P, Options) -> {gtkgs_ref, _, _} = gtkgs:create(T, N, P, Options).
row(P) -> widget(frame, undefined, P, [{orient, horizontal}, {spacing, 8}, {hexpand, true}]).
entry(P, N, Hint, Options) ->
    widget(entry, N, P, [{placeholder, Hint}, {accessible_label, Hint}, {hexpand, true} | Options]).
button(P, N, Label, Options) -> widget(button, N, P, [{label, Label} | Options]).
label(P, N, Label, Class) ->
    widget(label, N, P, [{label, Label}, {class, Class}, {align, start}, {wrap, true},
                         {hexpand, true}, {max_width_chars, 76}]).

css() -> <<".erm_workbench { background: {{bg}}; color: {{text}}; font-family: {{font}}; }"
".erm_workbench label { color: {{text}}; font-size: {{14px}}; }"
".erm_workbench .wb_title { font-size: {{23px}}; font-weight: 700; }"
".erm_workbench .wb_section { color: {{muted}}; font-weight: 600; }"
".erm_workbench .wb_note { color: {{accent_text}}; }"
".erm_workbench .wb_path { font-family: monospace; font-size: {{13px}}; }"
".erm_workbench list { background: {{surface}}; border-radius: 8px; }"
".erm_workbench row { padding: 5px 8px; border-bottom: 1px solid {{border}}; }"
".erm_workbench row:selected { background: {{tint}}; }"
".erm_workbench button, .erm_workbench entry { background: {{button}}; color: {{text}};"
" border: 1px solid {{border}}; padding: 7px 12px; border-radius: 8px; box-shadow: none; }"
".erm_workbench entry { background: {{input}}; caret-color: {{accent_text}}; }"
".erm_workbench entry:focus-within { border-color: {{focus}}; }"
".erm_workbench button:hover { background: {{active}}; }"
".erm_workbench button.wb_primary { background: {{accent}}; border-color: {{accent}}; }"
".erm_workbench button.wb_primary:hover { background: {{accent_hover}}; }"
".erm_workbench .wb_primary label { color: {{on_accent}}; font-weight: 600; }"
".erm_workbench button:disabled { opacity: 0.5; }">>.
