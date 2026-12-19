%% Native Workbench and ChatGPT session handoff. Scans never take the
%% foreground job slot. Approval, integration and deployment remain explicit.
-module(erm_workbench).
-behaviour(gen_server).
-export([show/0, start_link/0, close/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-ifdef(ERM_WORKBENCH_UI_ISOLATED).
-define(SCAN_MS, 250).
-else.
-define(SCAN_MS, erm_work_watch:interval()).
-endif.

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
              watching => true, target => undefined, cursor => #{}, poll => idle,
              pending => false, view => {make_ref(), status},
              path => undefined, command => <<>>, extra => <<>>, prompt => undefined,
              selected => undefined, chats => #{}},
        erlang:send_after(?SCAN_MS, self(), poll_downloads),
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
    {noreply, clear(bind(undefined, S#{selected := undefined}))};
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
handle_info({gtkgs, wb_session, click, _, _}, S) -> {noreply, request(session, S)};
handle_info({gtkgs, wb_codex, click, _, _}, S) -> {noreply, open_codex(S)};
handle_info({gtkgs, wb_watch, click, _, _}, #{watching := On} = S) ->
    set(wb_watch, {label, case On of true -> "Resume updates"; false -> "Pause updates" end}),
    %% Only pause display updates. The next tick
    %% must reconcile an item that completed while the view was paused.
    S1 = S#{watching := not On, pending := true},
    watch_note(S1, <<"Watching downloads">>),
    {noreply, S1};
handle_info(poll_downloads, S) ->
    erlang:send_after(?SCAN_MS, self(), poll_downloads),
    {noreply, poll(S)};
handle_info({poll_done, Pid, Result}, #{poll := {Pid, Ref, Repo, View}} = S) ->
    demonitor(Ref, [flush]),
    {noreply, polled(Repo, View, Result, S#{poll := idle})};
handle_info({'DOWN', Ref, process, _, _}, #{poll := {_, Ref, Repo, _}} = S) ->
    {noreply, polled(Repo, undefined, failed, S#{poll := idle})};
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
handle_info({gtkgs, wb_copy_prompt, click, _, _}, #{prompt := {Token, Base}} = S) ->
    %% Both fields come from the active ledger item, never from a downloaded patch.
    Text = <<"Read REQUEST.md and ERM-WORKITEM.json in the attached snapshot. "
             "Implement the request within the exported scope. Return only the patch "
             "as an attachment named erm-", Token/binary, ".patch. Use a plain Git diff "
             "with these two exact headers once before the first diff --git line.\n\n"
             "X-ERM-Export: ", Token/binary, "\nX-ERM-Base: ", Base/binary, "\n">>,
    case gtkgs:config(wb_window, {clipboard_text, Text}) of
        ok -> message("Prompt copied. Attach the matching archive in ChatGPT.");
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

%% A browser-delivered candidate must never be adopted by a Codex thread.
%% The session backend separately rechecks the ledger on open and send.
codex_item(#{<<"state">> := <<"exported">>, <<"token">> := Token}) -> is_binary(Token);
codex_item(#{<<"state">> := State, <<"token">> := Token, <<"codex_token">> := Token}) ->
    is_binary(Token) andalso lists:member(State, [<<"verification_queued">>, <<"auto_verifying">>,
                                                 <<"review">>, <<"checked">>, <<"verified">>]);
codex_item(_) -> false.

open_codex(#{job := idle, target := Repo, selected := Id, rows := Rows, chats := Chats} = S)
        when is_binary(Repo), is_binary(Id) ->
    Match = [Token || Row = #{<<"id">> := K, <<"token">> := Token} <- Rows,
                      K =:= Id, codex_item(Row)],
    case {input(wb_repo), saved(Repo, S), Match} of
        {Repo, true, [Token]} ->
            Key = {Repo, Id, Token},
            Live = maps:filter(fun(_, P) -> is_process_alive(P) end, Chats),
            case maps:find(Key, Live) of
                {ok, P} -> gen_server:cast(P, show), S#{chats := Live};
                error ->
                    Owner = self(),
                    controls(false),
                    set(wb_forget, {enable, false}),
                    message("Opening ERM Chat…"),
                    {Pid, Ref} = spawn_monitor(fun() ->
                        Result = try erm_chat:open_codex(Repo, Id)
                                 catch _:_ -> {error, chat_unavailable} end,
                        Owner ! {work_done, self(), Result}
                    end),
                    S#{job := {Pid, Ref, {chat, Key}}, chats := Live}
            end;
        _ -> message("Refresh and select a current snapshot."), S
    end;
open_codex(S) -> S.

request(_, #{job := Job} = S) when Job =/= idle -> S;
request(Kind, S) ->
    Repo = input(wb_repo),
    Query = string:trim(input(wb_query)),
    Scope = string:trim(input(wb_scope)),
    case {filename:pathtype(Repo), Kind, Query, Scope} of
        {absolute, trust, _, _} -> submit(trust, ["trust", Repo], bind(undefined, S));
        {absolute, forget, _, _} -> submit(forget, ["forget", Repo], bind(undefined, S));
        {absolute, K, <<>>, _} when K =:= new; K =:= session ->
            message("Describe the new work first."), S;
        {absolute, K, _, <<>>} when K =:= new; K =:= session ->
            message("Set the source scope first."), S;
        {absolute, find, <<>>, _} -> request(status, S);
        {absolute, _, <<"-", _/binary>>, _} when Kind =/= status ->
            message("Start the description with a word."), S;
        {absolute, _, _, _} ->
            Args = case Kind of
                status -> ["status"];
                find -> ["find", Query];
                new -> ["new", Query, "--scope", Scope];
                session -> ["session", Query, "--scope", Scope]
            end,
            case saved(Repo, S) of
                true ->
                    View = case Kind of find -> {find, Query}; _ -> status end,
                    submit(Kind, ["--repo", Repo | Args], (bind(Repo, S))#{view := {make_ref(), View}});
                false ->
                    message("Inspect this checkout, then choose Trust & open."),
                    clear(bind(undefined, S))
            end;
        _ -> message("Enter the absolute path of a trusted Git checkout."), clear(bind(undefined, S))
    end.

saved(Path, S) ->
    lists:any(fun(#{<<"path">> := P}) -> P =:= Path end, maps:get(repos, S)).

%% Only an explicitly opened, saved checkout is a target. A scan cannot
%% redirect a reply based on the selected row, current query or active window.
bind(Repo, #{target := Repo} = S) -> S;
bind(Repo, S) ->
    New = S#{target := Repo, cursor := #{}, pending := false},
    watch_note(New, <<"Watching downloads">>),
    New.

watch_note(S, Text) ->
    Note = case S of
        #{watching := false, poll := idle} -> "Updates paused. Verification continues.";
        #{watching := false} -> "Updates paused. Verification continues.";
        #{target := undefined} -> "Open a trusted checkout to match downloads";
        _ -> erm_work_info:display(line(Text), 160)
    end,
    set(wb_watch_note, {label, Note}).

poll(#{job := idle, poll := idle, target := Repo, cursor := Cursor, watching := true,
       pending := Pending, view := {_, Mode} = View} = S) when is_binary(Repo) ->
    case input(wb_repo) =:= Repo andalso saved(Repo, S) of
        false -> bind(undefined, S);
        true ->
            Owner = self(),
            {Pid, Ref} = spawn_monitor(fun() ->
                process_flag(sensitive, true),
                Result = try
                    {Summary, Next} = erm_work_auto:observe(Repo, Cursor),
                    Refresh = Pending orelse maps:get(<<"changed">>, Summary, false),
                    Reply = case {Refresh, Mode} of
                        {false, _} -> unchanged;
                        {true, {find, Q}} -> run(["--repo", Repo, "find", Q]);
                        {true, status} -> run(["--repo", Repo, "status"])
                    end,
                    {Summary, Next, Reply}
                catch throw:{work_error, Why} -> {error, iolist_to_binary(Why)};
                      _:_ -> failed
                end,
                Owner ! {poll_done, self(), Result}
            end),
            S#{poll := {Pid, Ref, Repo, View}}
    end;
poll(S) -> S.

polled(Repo, _, _, #{target := Other} = S) when Repo =/= Other -> S;
polled(_, _, _, #{watching := false} = S) ->
    watch_note(S, <<>>), S#{pending := true};
polled(_, _, failed, S) ->
    watch_note(S, <<"Updates unavailable. Retrying automatically.">>), S#{pending := true};
polled(_, _, {error, Why}, S) ->
    watch_note(S, Why), S;
polled(Repo, View, {Summary, Next, Reply}, S = #{job := Job, view := Current}) ->
    S1 = S#{cursor := Next},
    watch_note(S1, maps:get(<<"message">>, Summary, <<"Watching downloads">>)),
    case Reply of
        unchanged -> S1;
        _ when Job =/= idle; View =/= Current -> S1#{pending := true};
        {error, Reason} -> watch_note(S1, Reason), S1#{pending := true};
        _ ->
            case input(wb_repo) =:= Repo of
                true ->
                    Kind = case View of {_, {find, _}} -> find; {_, status} -> status end,
                    render(Kind, Reply, S1#{pending := false});
                false -> bind(undefined, S1)
            end
    end.

submit(Kind, Args, S) ->
    controls(false),
    set(wb_forget, {enable, false}),
    message(case Kind of
        new -> "Creating a worktree…";
        session -> "Preparing a ChatGPT snapshot…";
        _ -> "Loading work…"
    end),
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

render({chat, Key}, {ok, Pid}, #{chats := Chats} = S) when is_pid(Pid) ->
    message("Opened in ERM Chat. Review the request before sending."),
    S#{chats := Chats#{Key => Pid}};
render({chat, _}, _, S) ->
    message("Could not open ERM Chat. Check the desktop and GTKGS installation."), S;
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
render(session, #{<<"archive">> := Archive} = Item, S) when is_binary(Archive) ->
    set(wb_query, {text, <<>>}),
    message("Snapshot ready. Open ERM Chat or attach the archive to ChatGPT."),
    rows([Item#{<<"detail">> => Archive}], S);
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
            set(wb_copy_prompt, {show, false}),
            set(wb_codex, {show, false}),
            set(wb_copy_extra, {show, false}),
            set(wb_copy_command, {enable, false}),
            set(wb_hint, {label, "Select a work item for guidance."}),
            set(wb_command, {label, <<>>}),
            S1#{path := undefined, command := <<>>, extra := <<>>, prompt := undefined};
        [_ | _] ->
            I = index_of(maps:get(selected, S1), [maps:get(<<"id">>, R) || R <- Rows], 0),
            set(wb_rows, [{items, Labels}, {selected_index, I}]),
            select(lists:nth(I + 1, Rows), S1)
    end.

row_label(#{<<"title">> := T, <<"state">> := <<"verification_queued">>}) ->
    <<(line(T))/binary, "  ·  Queued for verification"/utf8>>;
row_label(#{<<"title">> := T, <<"state">> := <<"auto_verifying">>}) ->
    <<(line(T))/binary, "  ·  Verifying"/utf8>>;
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
    Prompt = prompt_identity(Row, filename:extension(Extra)),
    set(wb_copy_prompt, {show, Prompt =/= undefined}),
    set(wb_codex, {show, codex_item(Row)}),
    set(wb_hint, {label, Detail}),
    set(wb_command, {label, line(Cmd)}),
    set(wb_copy_command, {enable, Cmd =/= <<>>}),
    S#{path := Path, selected := maps:get(<<"id">>, Row), command := Cmd, extra := Extra,
       prompt := Prompt};
select(_, S) ->
    set(wb_detail, {label, "No worktree recorded."}),
    set(wb_copy, {enable, false}),
    set(wb_copy_prompt, {show, false}),
    set(wb_codex, {show, false}),
    S#{path := undefined, prompt := undefined}.

prompt_identity(#{<<"state">> := <<"exported">>, <<"token">> := Token, <<"base">> := Base},
                <<".gz">>) when is_binary(Token), is_binary(Base) ->
    case re:run(Token, <<"^[0-9a-f]{32}\\z">>, [{capture,none}]) =:= match andalso
         re:run(Base, <<"^[0-9a-f]{40}(?:[0-9a-f]{24})?\\z">>, [{capture,none}]) =:= match of
        true -> {Token, Base};
        false -> undefined
    end;
prompt_identity(_, _) -> undefined.

line(B) when is_binary(B) ->
    re:replace(B, <<"[\\x00-\\x1f\\x7f]">>, <<" "/utf8>>, [global, {return, binary}]);
line(_) -> <<>>.

controls(On) ->
    [set(N, {enable, On}) || N <- [wb_repo, wb_trust, wb_recent, wb_refresh, wb_query,
                                  wb_scope, wb_new, wb_session, wb_find, wb_codex]].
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
    button(Search, wb_find, "Find", []),
    widget(label, undefined, Search, [{label, "Scope"}]),
    entry(Search, wb_scope, "New work scope", [{text, "apps/erm"}, {hexpand, false}, {width_chars, 12}]),
    Actions = row(Root),
    button(Actions, wb_session, "New ChatGPT session", [{class, "wb_primary"},
        {tooltip, "Prepare a private snapshot for Codex or ChatGPT. No files are sent."}]),
    button(Actions, wb_new, "Create worktree", [{tooltip, "Create a local branch and worktree"}]),
    label(Actions, wb_watch_note, "Open a trusted checkout to match downloads", "wb_note"),
    button(Actions, wb_watch, "Pause updates", [
        {tooltip, "Pause new scans in this window. A running check can finish."}]),
    label(Root, undefined, "Work items", "wb_section"),
    widget(listbox, wb_rows, Root, [{items, []}, {expand, true}, {min_height, 120}, {accessible_label, "Work items"}]),
    Details = row(Root),
    label(Details, wb_detail, "Select a work item to see its scope and worktree.", "wb_path"),
    button(Details, wb_codex, "Open in ERM Chat", [{show, false}, {class, "wb_primary"},
        {tooltip, "View the Codex thread for this work item. Sending a request is a separate action."}]),
    button(Details, wb_copy_prompt, "Copy ChatGPT prompt", [{show, false},
        {tooltip, "Copy instructions that identify this snapshot and its expected reply"}]),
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
