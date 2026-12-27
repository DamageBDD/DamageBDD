%% Native Workbench and ChatGPT session handoff. Scans never take the
%% foreground job slot. Approval, integration and deployment remain explicit.
-module(erm_workbench).
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([show/0, start_link/0, close/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

%% Logical pixels at normal text scale. A dead band avoids chatter at the split.
-define(SPLIT_WIDTH, 1360).
-define(STACK_WIDTH, 1300).
-define(LAYOUT_MS, 250).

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
        ok = gtkgs:set_themed_stylesheet(workbench_style, [css(), erm_work_visual:css()]),
        Repo = os:getenv("ERM_WORK_REPO", ""),
        W = build(Repo),
        Choice = erm_codex_models:default(),
        show_selection(Choice),
        LayoutRef = erlang:start_timer(0, self(), measure_layout),
        Initial = #{window => W, monitor => Monitor, job => idle, cancel => undefined, rows => [], repos => [],
              layout => vertical, layout_ref => LayoutRef, layout_scale => layout_scale(),
              cards => #{}, clicks => #{}, selection => Choice,
              watching => true, target => undefined, cursor => #{}, poll => idle,
              pending => false, view => {make_ref(), status},
              merge_progress => none, deferred_view => none,
              release_status => undefined,
              path => undefined, command => <<>>, extra => <<>>, prompt => undefined,
              selected => undefined, item => undefined, reviewed => undefined,
              previewed => undefined, conflict => none,
              confirm => none, viewer => none, chats => #{}, pool_display => undefined, pool_mode => <<"fail_fast">>, pool_strategy => <<"candidate_first">>},
        S = erm_work_visual:open(erm_work_feedback_ui:init(Initial)),
        reveal(),
        erlang:send_after(?SCAN_MS, self(), poll_downloads),
        {ok, submit(repos, ["repos"], S)}
    catch _:_ ->
        cleanup(),
        {stop, workbench_unavailable}
    end.

handle_call(show, _, S) -> reveal(), {reply, ok, S#{layout_scale => layout_scale()}};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.
handle_cast(_, S) -> {noreply, S}.

%% GTK4 exposes the allocation through reads even without configure events.
handle_info({timeout, Ref, measure_layout}, #{layout_ref := Ref} = S) ->
    Layout = adapt_layout(gtkgs:read(wb_window, allocated_width), S),
    Next = adapt_setup(Layout),
    {noreply, Next#{layout_ref := erlang:start_timer(?LAYOUT_MS, self(), measure_layout)}};
handle_info({gtkgs, wb_window, configure, _, [Width, _]}, S) ->
    {noreply, adapt_layout(Width, S)};
%% A queued click must never approve the next file or a reopened prompt.
handle_info({gtkgs, wb_keep_main_file, click, Stamp, _},
            #{job := idle, confirm := none, conflict := #{keep_stamp := Stamp}} = S)
        when is_reference(Stamp) ->
    {noreply, ask_keep_main(S)};
handle_info({gtkgs, wb_keep_main_file, click, _, _}, S) -> {noreply, S};
handle_info({gtkgs, Name, click, Data, _}, #{confirm := {keep_main_file, _} = Prompt} = S)
        when Name =:= wb_confirm; Name =:= wb_cancel ->
    case Data =:= Prompt andalso maps:get(job,S) =:= idle of
        false -> {noreply, S};
        true ->
            set(wb_confirm, {data, undefined}),
            set(wb_cancel, {data, undefined}),
            Ready = buttons(S#{confirm := none}),
            case Name of
                wb_cancel -> {noreply, conflict_page(Ready)};
                wb_confirm -> {noreply, approve_keep_main(Ready)}
            end
    end;
handle_info({gtkgs, _, click, {keep_main_file, _}, _}, S) -> {noreply, S};
handle_info({gtkgs, wb_window, Event, _, _}, S) when Event =:= hidden; Event =:= destroy ->
    {stop, normal, S};
%% Support has a separate GTK owner and never takes the foreground job slot.
%% Keep it reachable while a conflict, confirmation or verification is open.
handle_info({gtkgs, wb_support, click, _, _}, S) ->
    {noreply, open_support(S)};
handle_info({'DOWN', M, process, _, Result}, #{support := {opening, M}} = S) ->
    case Result of
        {support_started, Pid} when is_pid(Pid) ->
            Mon = monitor(process, Pid),
            {noreply, support_tick(S#{support := {Pid, Mon}})};
        _ ->
            message("Could not open ECAI support. Check the chat settings and GTK installation."),
            {noreply, maps:remove(support, S)}
    end;
handle_info({'DOWN', M, process, Pid, _}, #{support := {Pid, M}} = S) ->
    {noreply, maps:without([support, support_context], S)};
handle_info({support_tick, Mon}, #{support := {_, Mon}} = S) ->
    {noreply, support_tick(S)};
handle_info({'DOWN', M, process, _, _}, #{monitor := M} = S) ->
    {stop, normal, S};
%% The cancel button is outside both the scrolling workflow and card views.
handle_info({gtkgs, Name, click, Stamp, _}, S)
  when Name =:= wb_feedback_cancel; Name =:= wb_feedback_toggle ->
    {noreply, erm_work_feedback_ui:click(Name,Stamp,S)};
handle_info({feedback_tick, Ref}, S) ->
    {noreply, erm_work_feedback_ui:tick(Ref,S)};
handle_info({'DOWN', M, process, _, Reason}, #{feedback_jobs := Jobs} = S) when is_map_key(M,Jobs) ->
    {noreply, erm_work_feedback_ui:done(M,Reason,S)};
%% Prompt intake is independent of the foreground job and current workflow view.
handle_info({gtkgs, wb_pilot_toggle, click, _, _}, S) ->
    {noreply, pilot_toggle(S)};
handle_info({gtkgs, wb_pilot_queue, click, Stamp, _},
            #{pilot_stamp := Stamp, pilot_open := true} = S) when is_reference(Stamp) ->
    {noreply, pilot_submit(S)};
handle_info({gtkgs, wb_pilot_reload, click, _, _}, #{pilot_open := true} = S) ->
    {noreply, pilot_read(S)};
handle_info({gtkgs, Name, click, _, _}, S) when Name =:= wb_pilot_queue; Name =:= wb_pilot_reload ->
    {noreply, S};
handle_info({timeout, Ref, pilot_tick}, #{pilot_timer := Ref, pilot_open := true}=S) ->
    Next = S#{pilot_timer := erlang:start_timer(15000,self(),pilot_tick)},
    case maps:get(watching,S) andalso not maps:is_key(pilot_job,S) of
        true -> {noreply, pilot_read(tick,Next)};
        false -> {noreply, Next}
    end;
handle_info({'DOWN', Ref, process, _, Result}, #{pilot_job := {Ref, Kind}} = S) ->
    {noreply, pilot_done(Kind, Result, maps:remove(pilot_job,S))};
%% The same controls serve item actions, releases, scope and editor approvals.
%% Check the exact prompt instance before routing to either dispatcher.
handle_info({gtkgs, Name, click, Stamp, _}, S) when Name =:= wb_confirm; Name =:= wb_cancel ->
    case S of
        #{job := idle, confirm := Q, confirmation_stamp := Stamp, conflict := C} when Q =/= none ->
            case is_map(C) of
                true -> {noreply, conflict_click(Name, S)};
                false -> dispatch(Name, S)
            end;
        _ -> {noreply, S}
    end;
handle_info({gtkgs, wb_abort, click, Ref, _}, #{job := {_, Ref, _}} = S) ->
    dispatch(wb_abort, S);
handle_info({gtkgs, wb_abort, click, _, _}, S) ->
    {noreply, S};
%% Wait for the newly visible editor to be laid out. Never scroll a later
%% selection or a draft the user has already started to edit.
handle_info({reveal_chunk,Stamp},#{conflict := #{draft_stamp := Stamp, mode := edit,
            chunk := Pos,drafts := D}=C}=S) ->
    Bytes = maps:get(maps:get(<<"path">>,current_file(C)),D),
    Rows = maps:get(rows,review(C)),
    case Pos =< length(Rows) andalso gtkgs:read(wb_resolution,text) =:= Bytes of
        true -> scroll_to_marker(Bytes,maps:get(start,lists:nth(Pos,Rows)));
        false -> ok
    end,
    {noreply,S};
%% A queued second click belongs to the old draft, even if the same button
%% is still visible after moving to the next unresolved block.
handle_info({gtkgs, Name, click, Stamp, _}, #{conflict := C, job := idle} = S)
        when is_map(C) ->
    Valid = not lists:member(Name,draft_controls()) orelse
        (is_reference(Stamp) andalso maps:get(draft_stamp,C,undefined) =:= Stamp),
    case Valid of
        true -> {noreply, conflict_click(Name, S)};
        false -> {noreply, S}
    end;
handle_info({gtkgs, Name, _, _, _}, #{conflict := C} = S) when is_map(C), Name =/= wb_abort ->
    {noreply, S};
handle_info({gtkgs, wb_merge_ready, click, _, _}, S) ->
    dispatch(wb_merge_ready,S);
handle_info({gtkgs, wb_workflow, click, _, _}, #{workflow := _} = S) ->
    {noreply, erm_work_visual:close(S)};
handle_info({gtkgs, wb_workflow, click, _, _}, #{job := idle, confirm := none, conflict := none} = S) ->
    {noreply, erm_work_visual:open(S)};
handle_info({gtkgs, Name, click, _, _}, #{job := idle, confirm := none, selection := Choice} = S)
        when Name =:= wb_provider; Name =:= wb_model ->
    Field = case Name of wb_provider -> provider; wb_model -> model end,
    Next = erm_codex_models:next(Field, Choice),
    show_selection(Next),
    {noreply, S#{selection := Next}};
handle_info({gtkgs, _, _, _, _} = Event, #{workflow := _} = S) ->
    workflow_event(Event, S);
handle_info({work_visual, _, _} = Event, #{workflow := _} = S) ->
    workflow_event(Event, S);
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
handle_info({gtkgs, wb_repo, keypress, _, ['Return' | _]}, S) ->
    dispatch(wb_refresh, S);
handle_info({gtkgs, wb_log_query, keypress, _, ['Return' | _]}, #{log_text := _} = S) ->
    {noreply, find_log(S)};
handle_info({gtkgs, wb_query, keypress, _, ['Return' | _]}, S) ->
    dispatch(wb_find, S);
%% During a merge only the read-only Details action may browse other cards.
%% Never retarget the running worker, or accept a click from a destroyed card.
handle_info({gtkgs, Ref, click, {work_item, Id, Name}, _},
            #{job := Job, confirm := none, cards := Cards, merge_progress := Merge} = S)
        when Job =:= idle; Name =:= wb_select, is_map(Merge) ->
    case maps:find(Id, Cards) of
        {ok, #{Name := Ref, item := Item}} when Name =:= wb_select; Id =:= map_get(selected, S) ->
            dispatch({Name, Item}, S);
        _ -> {noreply, S}
    end;
handle_info({gtkgs, _, click, {work_item, _, _}, _}, S) -> {noreply, S};
handle_info({gtkgs, Name, click, _, _}, S) when is_atom(Name) ->
    dispatch(Name, S);
handle_info(poll_downloads, S) ->
    erlang:send_after(?SCAN_MS, self(), poll_downloads),
    {noreply, poll(update_merge_progress(S))};
handle_info({poll_done, Pid, Result}, #{poll := {Pid, Ref, Repo, View}} = S) ->
    demonitor(Ref, [flush]),
    {noreply, polled(Repo, View, Result, S#{poll := idle})};
handle_info({'DOWN', Ref, process, Pid, _}, #{poll := {Pid, Ref, Repo, _}} = S) ->
    {noreply, polled(Repo, undefined, failed, S#{poll := idle})};
handle_info({work_progress, Pid, {merge, Phase, Commit}},
            #{job := {Pid, _, {action, _, Action}}, merge_progress := Merge} = S)
        when is_map(Merge), (Action =:= <<"merge">> orelse Action =:= merge_ready) ->
    M1 = Merge#{phase := Phase, commit := Commit},
    set(wb_abort, {enable, not maps:get(stopping, M1) andalso
                          Phase =/= applying andalso Phase =/= refreshing}),
    {noreply, update_merge_progress(S#{merge_progress := M1})};
handle_info({work_done, Pid, Result}, #{job := {Pid, Ref, Kind}} = S) ->
    demonitor(Ref, [flush]),
    {noreply, deferred_view(render(Kind, Result, finish_job(S)))};
handle_info({'DOWN', Ref, process, Pid, _}, #{job := {Pid, Ref, _}, conflict := C} = S) when is_map(C) ->
    message("Verification stopped unexpectedly. Review the work item before retrying. Drafts are still open."),
    {noreply, finish_job(S#{pending := true})};
handle_info({'DOWN', Ref, process, Pid, _}, #{job := {Pid, Ref, _}} = S) ->
    S1 = finish_job(S),
    message("Operation stopped unexpectedly. Outcome unknown; refresh before retrying."),
    {noreply, deferred_view(clear(S1#{pending := true}))};
handle_info(_, S) -> {noreply, S}.

workflow_event(Event, S) ->
    case erm_work_visual:event(Event, S) of
        {dispatch, Name, Item, Next} -> dispatch({Name, Item}, Next);
        Next -> {noreply, Next}
    end.

%% Accept the first click immediately. Keep independent deadlines across
%% redraws, including jobs that finish before the second click arrives.
dispatch(Button, #{clicks := Clicks} = S) ->
    Now = erlang:monotonic_time(millisecond),
    Key = click_key(Button, S),
    case maps:get(Key, Clicks, Now) > Now of
        true -> {noreply, S};
        false ->
            Active = maps:filter(fun(_, Until) -> Until > Now end, Clicks),
            click(Button, S#{clicks := Active#{Key => Now + 350}})
    end.

click_key({Name, Item}, _) -> {Name, review_key(Item)};
click_key(Name, #{confirmation_stamp := Stamp}) when Name =:= wb_confirm; Name =:= wb_cancel ->
    {Name, Stamp};
click_key(wb_watch, _) -> wb_watch;
click_key(wb_close_view, #{viewer := {Title, _, _}}) -> {wb_close_view, Title};
click_key(wb_abort, #{job := Job}) -> {wb_abort, Job};
click_key(Name, _) when Name =:= wb_new; Name =:= wb_session; Name =:= wb_find ->
    {Name, input(wb_repo), input(wb_query), input(wb_scope)};
click_key(Name, _) when Name =:= wb_refresh; Name =:= wb_trust; Name =:= wb_forget ->
    {Name, input(wb_repo)};
click_key(Name, #{target := Repo, selected := Id}) -> {Name, Repo, Id}.

click(wb_toggle_setup, S) ->
    Visible = not maps:get(setup_visible, S, true),
    {noreply, setup_visible(Visible, S#{setup_mode => manual})};
click(wb_trust, S) -> {noreply, request(trust, S)};
click(wb_forget, S) -> {noreply, request(forget, S)};
click(wb_refresh, S) -> {noreply, request(status, S)};
click(wb_find, S) -> {noreply, request(find, S)};
click(wb_new, S) -> {noreply, request(new, S)};
click(wb_session, S) -> {noreply, request(session, S)};
click(wb_watch, #{watching := On} = S) ->
    set(wb_watch, {label, case On of true -> "Resume updates"; false -> "Pause updates" end}),
    %% Only pause display updates. The next tick
    %% must reconcile an item that completed while the view was paused.
    S1 = erm_work_feedback_ui:reset(S#{watching := not On, pending := true}),
    watch_note(S1, <<"Watching downloads">>),
    {noreply, S1};
click(wb_copy, #{path := Path} = S) when is_binary(Path) ->
    case gtkgs:config(wb_window, {clipboard_text, Path}) of
        ok -> message("Worktree path copied.");
        _ -> message("Clipboard unavailable.")
    end,
    {noreply, S};
click(wb_copy_extra, #{extra := Extra} = S) when Extra =/= <<>> ->
    case gtkgs:config(wb_window, {clipboard_text, Extra}) of
        ok -> message("Path copied.");
        _ -> message("Clipboard unavailable.")
    end,
    {noreply, S};
click(wb_copy_prompt, #{prompt := {Token, Base}} = S) ->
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
click(wb_copy_command, #{command := Cmd} = S) when Cmd =/= <<>> ->
    case gtkgs:config(wb_window, {clipboard_text, Cmd}) of
        ok -> message("Command copied. Review before running.");
        _ -> message("Clipboard unavailable.")
    end,
    {noreply, S};
click(wb_close_view, S) -> {noreply, close_view(S)};
click(wb_previous, S) -> {noreply, page(-1, S)};
click(wb_next, S) -> {noreply, page(1, S)};
click(wb_log_top, #{log_text := _, viewer := {_, Pages, _}} = S) ->
    {noreply, display_page(1, {element(1, Pages), 0, 0}, S)};
click(wb_log_bottom, #{log_text := _, viewer := {_, Pages, _}} = S) ->
    Last = tuple_size(Pages),
    End = char_count(element(Last, Pages)),
    {noreply, display_page(Last, {element(Last, Pages), End, End}, S)};
click(wb_log_find, #{log_text := _} = S) ->
    {noreply, find_log(S)};
click(wb_abort, #{job := {_,_,_}, cancel := Flag} = S) ->
    case maps:get(merge_progress, S) of
        #{phase := Phase} when Phase =:= applying; Phase =:= refreshing -> {noreply, S};
        #{stopping := true} -> {noreply, S};
        Merge when is_map(Merge) ->
            atomics:put(Flag, 1, 1),
            set(wb_abort, {enable, false}),
            {noreply, update_merge_progress(S#{merge_progress := Merge#{stopping := true}})};
        none ->
            atomics:put(Flag, 1, 1),
            set(wb_abort, {enable, false}),
            message("Stopping at the next safe point. Completed steps will be kept…"),
            {noreply, S}
    end;
click(wb_cancel, #{job := idle, confirm := {merge_ready,_,_}, clicks := Clicks} = S) ->
    message("Batch cancelled. Every approval stays queued."),
    {noreply,buttons(S#{confirm := none,clicks := maps:remove(click_key(wb_merge_ready,S),Clicks)})};
click(wb_cancel, #{job := idle, confirm := {Action, Item}, clicks := Clicks} = S) ->
    {Name, _, _, _} = lists:keyfind(Action, 2, actions()),
    {noreply, buttons(S#{confirm := none, clicks := maps:remove(click_key({Name, Item}, S), Clicks)})};
click(wb_cancel, #{job := idle} = S) ->
    {noreply, buttons(S#{confirm := none})};
click(wb_merge_ready, #{job := idle, confirm := none, conflict := none, target := Repo} = S)
        when is_binary(Repo) ->
    case input(wb_repo) =:= Repo andalso saved(Repo,S) of
        true -> {noreply,perform(batch_plan,Repo,fun() -> erm_work:batch_plan(Repo) end,S)};
        false -> {noreply,S}
    end;
click(wb_confirm, #{job := idle, confirm := {merge_ready,Repo,Pin},target := Repo} = S) ->
    Ready = buttons(S#{confirm := none}),
    case input(wb_repo) =:= Repo andalso saved(Repo,S) of
        true -> {noreply,perform(merge_ready,Repo,fun() -> erm_work:merge_ready(Repo,Pin) end,Ready)};
        false -> message("Checkout changed. Review a new batch."), {noreply,Ready}
    end;
click(wb_release, #{job := idle, confirm := none} = S) ->
    {noreply, confirm_release(S)};
click(wb_confirm,
            #{job := idle, confirm := {release,Repo,Head}} = S) ->
    {noreply, start_release(Repo,Head,S)};
click(wb_confirm,
            #{job := idle, confirm := {scope,Item,Scope}, item := Item,
              selected := Id, target := Repo} = S) ->
    Ready = buttons(S#{confirm := none}),
    case input(wb_repo) =:= Repo andalso saved(Repo,S) andalso
         maps:get(<<"id">>,Item) =:= Id andalso maps:get(<<"repository">>,Item) =:= Repo andalso
         string:trim(input(wb_scope)) =:= Scope andalso allowed(<<"scope">>,S) of
        true -> {noreply,perform(<<"scope">>,Repo,
                         fun() -> erm_work:perform_scope(Repo,Item,Scope) end,Ready)};
        false ->
            message("Selection or scope changed. Review the scope and confirm again."),
            {noreply,Ready}
    end;
click(wb_confirm, #{job := idle, confirm := {Action, Item}, item := Item} = S) ->
    {noreply, action(Action, true, S)};
click(wb_pool_mode, #{job := idle, confirm := none, pool_display := Display} = S)
        when Display =/= undefined ->
    Mode=case maps:get(pool_mode,S) of <<"fail_fast">> -> <<"collect_all">>; _ -> <<"fail_fast">> end,
    set(wb_pool_mode,{label,mode_label(Mode)}),
    {noreply,S#{pool_mode:=Mode}};
click(wb_pool_strategy, #{job := idle, confirm := none, pool_display := Display} = S)
        when Display =/= undefined ->
    Strategy=case maps:get(pool_strategy,S) of <<"candidate_first">> -> <<"merge_first">>; _ -> <<"candidate_first">> end,
    set(wb_pool_strategy,{label,strategy_label(Strategy)}),
    {noreply,S#{pool_strategy:=Strategy}};
click(wb_pool_apply, #{job := idle, confirm := none} = S) ->
    {noreply, configure_pool(S)};
click(wb_start_worker, #{job := idle, confirm := none} = S) ->
    {noreply, worker(worker, "start", S)};
click(wb_retry_eligible, #{job := idle, confirm := none} = S) ->
    {noreply, retry_eligible(S)};
click(wb_stop_worker, #{job := idle, confirm := none} = S) ->
    {noreply, worker(stop_worker, "stop", S)};
click({wb_select, Item}, S) ->
    Next = select(Item, S),
    case maps:get(layout, Next) of
        vertical -> set(wb_browser, {scroll_end, true});
        horizontal -> ok
    end,
    {noreply, Next};
click({wb_codex, Item}, S) -> {noreply, open_codex(select(Item, S))};
click({Name, Item}, S) ->
    case lists:keyfind(Name, 1, actions()) of
        {_, Action, _, _} ->
            case allowed(Action, S#{item := Item}) of
                true ->
                    Next = case lists:member(Action,[<<"review">>,<<"history">>,<<"log">>,<<"preview">>]) of
                        true -> S;
                        false -> erm_work_feedback_ui:manual(Item,S)
                    end,
                    {noreply, action(Action, false, select(Item, Next))};
                false -> {noreply, S}
            end;
        false -> {noreply, S}
    end;
click(_, S) -> {noreply, S}.

%% A bounded job may finish even if the window closes. Never cancel a
%% worktree transaction because the user closed a window.
terminate(_, _) -> cleanup().

cleanup() ->
    try gtkgs:destroy(wb_window) catch _:_ -> ok end,
    try gtkgs:remove_stylesheet(workbench_style) catch _:_ -> ok end.

reveal() ->
    set(wb_window, {show, true}),
    Focus = case gtkgs:read(wb_flow_host,show) of
        true -> wb_flow_search;
        _ -> setup_focus()
    end,
    set(Focus,{setfocus, true}).

setup_focus() ->
    case gtkgs:read(wb_controls, show) of
        false -> wb_toggle_setup;
        _ -> case input(wb_repo) of <<>> -> wb_repo; _ -> wb_query end
    end.

%% Downloaded work needs a confirmed handoff and a fresh session token.
%% The session backend separately rechecks the ledger on open and send.
codex_item(#{<<"state">> := <<"exported">>, <<"token">> := Token}) -> is_binary(Token);
codex_item(#{<<"state">> := State, <<"token">> := Token, <<"codex_token">> := Token}) ->
    is_binary(Token) andalso lists:member(State, [<<"verification_queued">>, <<"auto_verifying">>,
                                                 <<"review">>, <<"checked">>, <<"verified">>]);
codex_item(_) -> false.

open_codex(#{job := idle, target := Repo, selected := Id,
             item := #{<<"id">> := Id, <<"merge_status">> := <<"unmerged">>} = Item} = S)
        when is_binary(Repo), is_binary(Id) ->
    case input(wb_repo) =:= Repo andalso saved(Repo, S) andalso codex_item(Item) of
        true -> open_chat(Repo, Item, none, S);
        false -> message("Refresh and select a current snapshot."), S
    end;
open_codex(S) -> S.

open_chat(Repo, #{<<"id">> := Id, <<"token">> := Token} = Item, Draft, #{chats := Chats} = S) ->
    Key = {Repo, Id, Token},
    Live = maps:filter(fun(_, P) -> is_process_alive(P) end, Chats),
    Choice = maps:get(selection, S),
    message("Opening ERM Chat…"),
    spawn_job({chat, Key}, fun(Stopped) ->
        Open = case maps:find(Key, Live) of
            {ok, P} -> gen_server:cast(P, show), {ok, P};
            error -> try erm_chat:open_codex(Repo, Id, Choice) catch _:_ -> {error, chat_unavailable} end
        end,
        case Open of
            {ok, Pid} when is_binary(Draft) ->
                case erm_chat_codex:draft(Pid, Item, Draft, Stopped) of
                    ok -> {draft, Pid};
                    {error, Why} -> {draft_error, Pid, Why}
                end;
            _ -> Open
        end
    end, S#{chats := Live}).

%% A refresh/find requires the repository lock. Defer it instead of waiting
%% on that lock (or blanking the existing list) during combined-commit checks.
request(Kind, #{merge_progress := Merge, target := Repo} = S)
        when is_map(Merge), (Kind =:= status orelse Kind =:= find) ->
    Query = string:trim(input(wb_query)),
    View = case {Kind, Query} of
        {find, <<>>} -> status;
        {find, _} -> {find, Query};
        _ -> status
    end,
    message(case View of
        {find, _} -> "Search queued. Current items remain available while merge checks run.";
        status -> "Refresh queued. Current items remain available while merge checks run."
    end),
    S#{deferred_view := {Repo, View}};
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
    New = (erm_work_feedback_ui:reset(S))#{target := Repo, cursor := #{}, pending := false, pool_display := undefined, pool_mode := <<"fail_fast">>, pool_strategy := <<"candidate_first">>,
             release_status := undefined},
    set(wb_merge_ready, {enable,false}),
    set(wb_release, {enable,false}),
    set(wb_release_status, {label,"Refresh a trusted checkout to view release status."}),
    set(wb_pool_strategy,[{label,strategy_label(<<"candidate_first">>)},{enable,false}]),
    set(wb_pool_mode,[{label,mode_label(<<"fail_fast">>)},{enable,false}]),
    set(wb_pool_apply,{enable,false}),
    set(wb_start_worker, {show, false}),
    set(wb_stop_worker, {show, false}),
    set(wb_pool, {show, is_binary(Repo)}),
    set(wb_pool_note, {label, "Loading verifier settings…"}),
    watch_note(New, <<"Watching downloads">>),
    pilot_bind(Repo, S, New).

watch_note(S, Text) ->
    Note = case S of
        #{watching := false} -> "Updates paused. Refresh to check progress.";
        #{target := undefined} -> "Open a trusted checkout to match downloads";
        _ -> erm_work_info:display(line(Text), 160)
    end,
    set(wb_watch_note, {label, Note}).

poll(S) -> poll_ready(erm_work_feedback_ui:advance(S)).

poll_ready(#{conflict := C} = S) when is_map(C) -> S;
poll_ready(#{job := idle, poll := idle, target := Repo, cursor := Cursor, watching := true,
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
poll_ready(S) -> S.

polled(_, _, _, #{conflict := C} = S) when is_map(C) -> S#{pending := true};
polled(Repo, _, _, #{target := Other} = S) when Repo =/= Other -> S;
polled(_, _, _, #{watching := false} = S) ->
    watch_note(S, <<>>), S#{pending := true};
polled(_, _, failed, S) ->
    watch_note(S, <<"Updates unavailable. Retrying automatically.">>), S#{pending := true};
polled(_, _, {error, Why}, S) ->
    watch_note(S, Why), S;
polled(Repo, View, {Summary, Next, Reply}, S = #{job := Job, view := Current}) ->
    S0 = S#{cursor := Next},
    S1 = case Job =:= idle andalso View =:= Current of
        true -> pool_view(maps:get(<<"pool">>,Summary,#{}),S0); false -> S0 end,
    case Job =:= idle andalso View =:= Current of
        true -> worker_buttons(maps:get(<<"worker">>, Summary, undefined));
        false -> ok
    end,
    watch_note(S1, maps:get(<<"message">>, Summary, <<"Watching downloads">>)),
    Refreshed = case Reply of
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
    end,
    erm_work_feedback_ui:observe(maps:get(feedback,Summary,[]),Refreshed).

submit(Kind, Args, S) ->
    message(case Kind of
        new -> "Creating a worktree…";
        session -> "Preparing a ChatGPT snapshot…";
        _ -> "Loading work…"
    end),
    spawn_job(Kind, fun() -> submit_request(Kind,Args) end, clear(S)).

%% Keep a request key on disk before the first write. A failed/aborted
%% click (including a window or VM crash) reuses the same key when the
%% same draft is submitted. A confirmed success consumes only that draft.
submit_request(Kind,Args=["--repo",Repo,_,Query,"--scope",Scope])
  when Kind=:=session; Kind=:=new ->
    try
        Home=erm_work_worker:home(Repo),
        Digest=erm_work_flow:request_digest(atom_to_binary(Kind),Query,Scope,null),
        Path=filename:join(Home,<<"ui-request-",Digest/binary>>),
        Key=erm_work_os:lock(<<Path/binary,".lock">>,fun()->draft_key(Path) end),
        case run(Args++["--request-id",Key]) of
            #{<<"request_id">>:=Key}=Item -> {draft_result,Path,Key,Item};
            Other -> Other
        end
    catch throw:{work_error,Why} -> {error,line(Why)} end;
submit_request(_,Args) -> run(Args).

draft_key(Path) ->
    Uid=erm_work_os:uid(),
    case file:read_link_info(Path) of
        {error,enoent} ->
            Key=erm_work_os:key(),
            ok=erm_work_os:atomic_write(Path,Key), Key;
        {ok,#file_info{type=regular,mode=M,uid=Uid,links=1,size=32}} when M band 8#077=:=0 ->
            {ok,Key}=file:read_file(Path),
            erm_work_os:require(re:run(Key,<<"^[a-f0-9]{32}$">>,[{capture,none}])=:=match,
                                "Invalid pending Workbench request key"), Key;
        _ -> erm_work_os:require(false,"Unsafe pending Workbench request key")
    end.

ack_draft(Path,Key) ->
    %% If acknowledgement fails, keep the key. Replaying it is safe.
    try erm_work_os:lock(<<Path/binary,".lock">>,fun()->
        case file:read_file(Path) of {ok,Key}->file:delete(Path); _->ok end
    end) catch _:_ -> ok end.


spawn_job(Kind, Fun, S) ->
    controls(false),
    set(wb_provider, {enable, false}),
    set(wb_model, {enable, false}),
    set(wb_forget, {enable, false}),
    Owner = self(),
    Flag = atomics:new(1, []),
    Stopped = fun() -> atomics:get(Flag, 1) =:= 1 end,
    S1 = case Kind of
        {action,Repo,merge_ready} ->
            set(wb_abort,{label,"Stop batch"}),
            set(wb_merge_progress,{show,true}),
            update_merge_progress(S#{merge_progress := #{repo=>Repo,id=>batch,title=><<"Merge ready">>,
                started=>erlang:monotonic_time(second),phase=>waiting,commit=>undefined,
                stopping=>false,last_text=>undefined}});
        {action, Repo, <<"merge">>} ->
            #{<<"id">> := Id, <<"title">> := Title} = maps:get(item, S),
            %% Leave navigation and drafting available. The writer lock is
            %% deliberately retained, so same-repository mutations remain
            %% disabled and refreshes are deferred.
            [set(N, {enable, true}) || N <- [wb_rows, wb_query, wb_scope, wb_refresh, wb_find]],
            set(wb_abort, {label, "Cancel merge checks"}),
            set(wb_merge_progress, {show, true}),
            merge_cards(Id, false, maps:get(cards, S)),
            update_merge_progress(S#{merge_progress := #{repo => Repo, id => Id, title => Title,
                started => erlang:monotonic_time(second), phase => waiting, commit => undefined,
                stopping => false, last_text => undefined}});
        _ ->
            set(wb_abort, {label, "Abort operation"}), S
    end,
    {Pid, Ref} = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Notify = fun(Phase) -> Owner ! {work_progress, self(), Phase} end,
        Result = try erm_work_os:with_progress(Notify, fun() ->
            erm_work_os:with_cancel(Stopped, fun() ->
                erm_work_os:checkpoint(),
                case is_function(Fun, 1) of true -> Fun(Stopped); false -> Fun() end
            end)
        end) catch
            throw:{work_cancelled, Why} -> {aborted, Why}
        end,
        Owner ! {work_done, self(), Result}
    end),
    set(wb_abort, [{data, Ref}, {show, true}, {enable, true}]),
    S1#{job := {Pid, Ref, Kind}, cancel := Flag}.

%% No filesystem, Git, verifier or lock calls in this heartbeat. Phase
%% notifications are accepted only from the monitored job, and elapsed time
%% updates even when automatic download updates are paused.
update_merge_progress(#{merge_progress := none} = S) -> S;
update_merge_progress(#{merge_progress := M} = S) ->
    #{title := Title, started := Started, phase := Phase, commit := Commit,
      stopping := Stopping, last_text := Last} = M,
    Elapsed = max(0, erlang:monotonic_time(second) - Started),
    Label = case {Phase, Stopping} of
        {applying, _} -> "Publishing tested commit (cannot cancel)";
        {refreshing, _} -> "Refreshing merge result";
        {_, true} -> "Cancelling at a safe point";
        {waiting, _} -> "Waiting for repository/verifier locks";
        {preparing, _} -> "Preparing combined commit";
        {testing, _} -> "Running EUnit on combined commit";
        {rechecking, _} -> "Rechecking branch and main"
    end,
    Sha = case Commit of C when is_binary(C) -> [" · ", short(C)]; _ -> [] end,
    Text = unicode:characters_to_binary([line(Title), " · ", Label, Sha, " · ",
                                         integer_to_list(Elapsed), "s"]),
    case Text =:= Last of
        true -> S;
        false ->
            set(wb_merge_progress, [{label, Text}, {tooltip, Text}]),
            S#{merge_progress := M#{last_text := Text}}
    end.

merge_cards(Id, Enabled, Cards) ->
    maps:foreach(fun(Key, #{title := Title, item := Item} = Card) ->
        case Key =:= Id of
            true ->
                Row = case Enabled of
                    true -> Item;
                    false -> Item#{<<"status_label">> => <<"Merge in progress">>}
                end,
                set(Title, {label, row_label(Row)});
            false -> ok
        end,
        maps:foreach(fun(_, Ref) -> set(Ref, {enable, Enabled}) end,
                     maps:without([title, item, root, actions, wb_select], Card))
    end, Cards).

finish_job(S) ->
    case maps:get(merge_progress, S) of
        #{id := batch} -> ok;
        #{id := Id} -> merge_cards(Id, true, maps:get(cards, S));
        none -> ok
    end,
    set(wb_abort, [{show, false}, {label, "Abort operation"}]),
    set(wb_merge_progress, {show, false}),
    controls(true),
    show_selection(maps:get(selection, S)),
    set(wb_forget, {enable, saved(input(wb_repo), S)}),
    buttons(S#{job := idle, cancel := undefined, merge_progress := none}).

%% Reconcile the original operation first, then honor the most recent explicit
%% read request. A cancellation may itself start a refresh worker; wait for it.
deferred_view(#{job := idle, target := Repo, deferred_view := {Repo, View}} = S)
        when is_binary(Repo) ->
    {Kind, Args} = case View of
        {find, Q} -> {find, ["find", Q]};
        status -> {status, ["status"]}
    end,
    submit(Kind, ["--repo", Repo | Args], S#{deferred_view := none, view := {make_ref(), View}});
deferred_view(#{job := idle} = S) -> S#{deferred_view := none};
deferred_view(S) -> S.

%% Static widget names and verbs keep patch text, prompts and copied
%% commands out of the dispatcher. Never reuse a button for a different verb.
actions() -> [
    {wb_scope_expand, <<"scope">>, "Expand scope", "Enter comma-separated application scopes above, then confirm"},
    {wb_export, <<"export">>, "Create snapshot", "Export this worktree for ERM Chat or ChatGPT"},
    {wb_prepare, <<"prepare">>, "Prepare patch", "Build a candidate without touching your checkout"},
    {wb_review, <<"review">>, "Review diff", "Read the exact candidate changes against their base"},
    {wb_preview, <<"preview">>, "Merged preview", "Inspect the worker's combined changes against current main"},
    {wb_conflicts, <<"conflicts">>, "Review saved resolution", "Reopen a previously saved manual resolution for this item"},
    {wb_discard_resolution, <<"discard_resolution">>, "Discard resolution", "Clear this approval and verification while keeping the candidate and chat"},
    {wb_chat_history, <<"chat_history">>, "Codex history", "Read saved messages locally without starting a turn"},
    {wb_log, <<"log">>, "View log", "Read the latest verification log locally"},
    {wb_report, <<"report">>, "Report to Codex", "Open an editable failure report. Review it before sending"},
    {wb_abort_checks, <<"abort">>, "Abort checks", "Stop only this verification attempt and keep the candidate for review"},
    {wb_verify, <<"verify">>, "Verify EUnit", "Run offline EUnit for this work item's application"},
    {wb_retry, <<"retry">>, "Retry checks", "Queue automatic verification, including a preview if main moved"},
    {wb_repair, <<"repair">>, "Repair", "Keep the request and create a fresh snapshot from the work item's base"},
    {wb_accept, <<"accept">>, "Accept", "Advance only the managed work branch to the verified commit"},
    {wb_queue, <<"queue">>, "Queue for merge", "Mark this item ready for a separate manual merge"},
    {wb_merge, <<"merge">>, "Merge into main", "Confirm and test the affected application on the combined commit; full regression is Release"},
    {wb_followup, <<"followup">>, "Follow-up", "Replace a conflicting item with a fresh snapshot from main"},
    {wb_recover, <<"recover">>, "Recover", "Reconcile the ledger and Git after an interruption"},
    {wb_learned, <<"learned">>, "Check learning", "Record a matching complete ECAI cycle, if available"},
    {wb_history, <<"history">>, "History", "View the local ledger for this item"}
].

%% Reject obsolete actions at dispatch as well as in the backend allow-list.
%% In particular, a failed reconciliation has no verifier report to send.
available(Action, Item) ->
    lists:member(Action, maps:get(<<"actions">>, Item, [])) andalso
        case Action of
            <<"conflicts">> -> saved_manual(Item);
            A when A =:= <<"report">>; A =:= <<"verify">>; A =:= <<"retry">>; A =:= <<"repair">> ->
                not erm_work_recheck:blocked(Item);
            _ -> true
        end.

saved_manual(#{<<"resolution">> := #{<<"plan">> := Plan, <<"commit">> := Commit} = R})
        when is_binary(Plan), is_binary(Commit) ->
    maps:get(<<"automatic">>, R, false) =:= false;
saved_manual(_) -> false.

reopen_saved(Plan, S) ->
    %% A confirmed discard can leave the shared GTK panel disabled.
    %% Reset controls and navigate only the files needing a decision.
    #{conflict := #{drafts := Manual} = C} = Next = buttons(open_conflicts(Plan, close_view(S))),
    case maps:get(<<"automatic">>, Plan, #{}) of
        Ready when map_size(Ready) > 0 ->
            message("Clean files are included in the preview. Review only the remaining decisions."),
            Next#{conflict := C#{drafts := maps:merge(Ready, Manual)}};
        _ -> Next
    end.

allowed(_, #{item := undefined}) -> false;
allowed(Action, #{item := Item, reviewed := Reviewed, previewed := Previewed}) ->
    available(Action, Item) andalso
        case {Action, maps:get(<<"resolution">>, Item, null)} of
            {A, #{<<"automatic">> := true}} when A =:= <<"accept">>; A =:= <<"merge">> ->
                verified_automatic(Item);
            {A, R} when is_map(R), (A =:= <<"accept">> orelse A =:= <<"merge">>) ->
                Reviewed =:= review_key(Item) andalso Previewed =:= Reviewed;
            {<<"accept">>, _} -> Reviewed =:= review_key(Item);
            _ -> true
        end.

%% Reading diffs is optional only for a passing automatic preview of these
%% exact inputs. The backend revalidates the receipt under the repository lock.
verified_automatic(#{<<"profile">> := <<"eunit">>, <<"main_head">> := Main,
                     <<"preview_main">> := Main, <<"candidate">> := Candidate,
                     <<"preview">> := Commit, <<"auto_error">> := null,
                     <<"resolution">> := #{<<"automatic">> := true, <<"verified">> := true,
                                           <<"main">> := Main, <<"candidate">> := Candidate,
                                           <<"commit">> := Commit}}) ->
    is_binary(Main) andalso is_binary(Candidate) andalso is_binary(Commit);
verified_automatic(_) -> false.

review_key(Item) ->
    maps:with([<<"repository">>, <<"id">>, <<"base">>, <<"scope">>, <<"token">>, <<"candidate">>,
               <<"patch">>, <<"codex_token">>, <<"main_head">>, <<"preview">>, <<"preview_main">>,
               <<"resolution">>], Item).

buttons(#{conflict := C, confirm := Question} = S) when is_map(C) ->
    set(wb_merge_ready, {enable, false}),
    set(wb_workflow, {enable, false}),
    set(wb_conflict_panel, {enable, Question =:= none}),
    confirmation_bar(Question =/= none),
    S;
buttons(#{confirm := Confirmation} = S) ->
    Normal = Confirmation =:= none,
    set(wb_workflow, {enable, Normal andalso maps:get(job,S) =:= idle}),
    Writable = Normal andalso maps:get(merge_progress, S) =:= none,
    set(wb_merge_ready, {enable, Writable andalso maps:get(job,S) =:= idle andalso is_binary(maps:get(target,S))}),
    set(wb_retry_eligible, {enable, Writable andalso is_binary(maps:get(target,S))}),
    set(wb_release, {enable, Writable andalso release_ready(S)}),
    set(wb_start_worker, {enable, Writable}),
    set(wb_stop_worker, {enable, Writable}),
    Ready = Writable andalso maps:get(pool_display,S,undefined) =/= undefined,
    set(wb_pool_apply, {enable, Ready}),
    set(wb_pool_mode, {enable, Ready}),
    set(wb_pool_strategy, {enable, Ready}),
    set(wb_rows, {enable, Normal}),
    set(wb_action_host, {enable, Writable}),
    Cards = maps:get(cards, S),
    Previous = maps:get(highlighted, S, undefined),
    Current = maps:get(selected, S),
    case Previous =/= Current andalso maps:is_key(Previous, Cards) of
        true -> highlight(maps:get(Previous, Cards), false, S);
        false -> ok
    end,
    case maps:find(Current, Cards) of
        {ok, Card} -> highlight(Card, true, S);
        error -> ok
    end,
    confirmation_bar(not Normal),
    S#{highlighted => Current}.

highlight(#{root := Root, actions := Actions, wb_select := Select, item := Item} = Card, Current, S) ->
    set(Root, {classes, case Current of true -> "wb_card wb_current"; false -> "wb_card" end}),
    set(Actions, {show, Current}),
    set(Select, {label, case Current of true -> "✓ Selected"; false -> "Details" end}),
    case maps:find(wb_accept, Card) of
        {ok, Accept} -> set(Accept, {show, Current andalso allowed(<<"accept">>, S)});
        error -> ok
    end,
    case maps:find(wb_merge, Card) of
        {ok, Merge} when is_map(map_get(<<"resolution">>, Item)) ->
            set(Merge, {show, Current andalso allowed(<<"merge">>, S)});
        _ -> ok
    end.

ask_confirmation(Question, S) ->
    Stamp = make_ref(),
    case Question of {merge_ready,_,_} -> ok; _ -> set(wb_question,{tooltip,""}) end,
    set(wb_confirm, {data, Stamp}),
    set(wb_cancel, {data, Stamp}),
    buttons(S#{confirm := Question, confirmation_stamp => Stamp}).

confirmation_bar(Visible) ->
    [set(Name, {show, Visible}) || Name <- [wb_question, wb_confirm, wb_cancel, wb_confirmation]].

%% Repository-level release is deliberately independent of the selected work
%% item: even a checkout with no work items can release its current main.
release_ready(#{job := idle,target := Repo,release_status := #{<<"main">> := Head}} = S)
        when is_binary(Repo), is_binary(Head) ->
    input(wb_repo) =:= Repo andalso saved(Repo,S);
release_ready(_) -> false.

confirm_release(S=#{target := Repo,release_status := #{<<"main">> := Head}}) ->
    case release_ready(S) of
        true ->
            Minutes = integer_to_binary(erm_work_verify:release_wall_ms() div 60000),
            set(wb_question, {label, iolist_to_binary(["Run clean full regression on main ",short(Head),
                "? ",Minutes," min build limit. Local tag on success. No push or deployment."])}),
            set(wb_confirm, {label,"Confirm release"}),
            ask_confirmation({release,Repo,Head}, S);
        false -> S
    end;
confirm_release(S) -> S.

start_release(Repo,Head,S=#{target := Repo,release_status := #{<<"main">> := Head}}) ->
    case release_ready(S) of
        true ->
            set(wb_release_status, {label,iolist_to_binary(["Main ",short(Head)," - running full regression"])}),
            perform(<<"release">>, Repo, fun() ->
                erm_work:request(["--repo",Repo,"release",Head]) end, buttons(S#{confirm := none}));
        false -> buttons(S#{confirm := none})
    end;
start_release(_,_,S) -> buttons(S#{confirm := none}).

release_status(Data,S) ->
    case maps:get(<<"release">>,Data,undefined) of
        #{<<"main">>:=Head,<<"result">>:=Result}=Receipt ->
            Status = case Result of
                <<"released">> ->
                    case maps:get(<<"last_attempt_result">>,Receipt,null) of
                        <<"failed">> -> "verified tag exists; latest regression failed";
                        <<"cancelled">> -> "verified tag exists; latest regression cancelled";
                        _ -> "verified release"
                    end;
                <<"unreleased">> -> "not released";
                <<"failed">> -> "regression failed";
                <<"cancelled">> -> "release cancelled";
                <<"running_or_interrupted">> -> "regression running or interrupted";
                <<"tag_pending">> -> "regression passed; tag missing";
                <<"tag_missing">> -> "verified tag missing";
                _ -> "tag has no matching release receipt"
            end,
            Text = iolist_to_binary(["Main ",short(Head)," - ",Status]),
            Tip = iolist_to_binary([Text,"\n",maps:get(<<"tag">>,Receipt,<<>>),"\n",
                                    maps:get(<<"log">>,Receipt,<<>>)]),
            set(wb_release_status,[{label,Text},{tooltip,Tip}]),
            S#{release_status := Receipt};
        _ -> S#{release_status := undefined}
    end.

action(<<"scope">>,false,#{item:=Item,target:=Repo}=S) when is_map(Item),is_binary(Repo) ->
    case input(wb_repo) =:= Repo andalso saved(Repo,S) andalso allowed(<<"scope">>,S) of
        false -> S;
        true ->
            Scope = string:trim(input(wb_scope)),
            set(wb_question,{label,iolist_to_binary(["Expand ",maps:get(<<"scope">>,Item)," to ",Scope,
                "? Close Codex chat first. Existing chat history and candidate are kept; verification resets."])}),
            set(wb_confirm,{label,"Confirm scope"}),
            ask_confirmation({scope,Item,Scope}, S)
    end;
action(Action, Confirmed, #{target := Repo, item := #{<<"repository">> := Repo, <<"id">> := Id} = Item,
                            selected := Id} = S) when is_binary(Repo) ->
    case input(wb_repo) =:= Repo andalso saved(Repo, S) andalso allowed(Action, S) of
        false -> buttons(S#{confirm := none});
        true ->
            case {Confirmed, confirmation(Action, Item)} of
                {false, {Label, Question}} ->
                    Title = line(maps:get(<<"title">>, Item, <<>>)),
                    Prompt = case Action of
                        <<"merge">> -> Question;
                        _ -> [Title, "  ·  ", Question]
                    end,
                    set(wb_question, {label, unicode:characters_to_binary(Prompt)}),
                    set(wb_confirm, {label, Label}),
                    ask_confirmation({Action, Item}, S);
                _ ->
                    Fun = fun() -> erm_work:perform(Repo, Action, Item) end,
                    perform(Action, Repo, Fun, buttons(S#{confirm := none}))
            end
    end;
action(_, _, S) -> S.

confirmation(<<"merge">>, #{<<"title">> := Title, <<"candidate">> := Candidate, <<"main_head">> := Main}) ->
    {"Confirm merge", ["Merge “", line(Title), "” (",short(Candidate),") into local main at ",short(Main),
                       "? ERM will run affected-app EUnit. Full regression is deferred to Release. Nothing will be pushed."]};
confirmation(<<"discard_resolution">>, _) ->
    {"Discard resolution", "Clear the approved resolution and verification? The original candidate and Codex history stay intact."};
confirmation(<<"report">>, #{<<"state">> := <<"queued">>}) ->
    {"Start follow-up", "Supersede the queue entry and open its candidate in a new Codex chat? The accepted branch stays intact."};
confirmation(<<"report">>, Item) ->
    case codex_item(Item) of
        true -> none;
        false -> {"Start Codex chat", "Open this patch in a new Codex chat? Browser history stays in the browser. "
                                      "Only patches for the new snapshot will be accepted. Review the report before sending."}
    end;
confirmation(<<"repair">>, Item) ->
    Hint = case {lists:member(<<"report">>, maps:get(<<"actions">>, Item, [])), codex_item(Item)} of
        {true, true} -> " To revise this patch in the same chat, cancel and choose Report to Codex.";
        {true, false} -> " To open this patch in a new chat, cancel and choose Report to Codex.";
        {false, true} -> " To keep working on this patch, cancel and choose Resume Codex chat.";
        _ -> ""
    end,
    {"Create fresh snapshot", ["Use the same request and base in a fresh snapshot? "
                               "The previous patch and chat stay separate. New patches must target the new snapshot.", Hint]};
confirmation(<<"export">>, #{<<"state">> := <<"exported">>}) ->
    {"Replace snapshot", "Recreate the missing snapshot? Only patches for the new snapshot will be accepted."};
confirmation(<<"followup">>, _) ->
    {"Create follow-up", "Supersede this item and start a replacement from current main? The old branch stays intact."};
confirmation(_, _) -> none.

short(Sha) -> binary:part(Sha, 0, min(12, byte_size(Sha))).

pool_view(#{<<"max_workers">>:=W,<<"schedulers">>:=C}=P,S) ->
    Mode=maps:get(<<"verification_mode">>,P,<<"fail_fast">>),
    Strategy=maps:get(<<"verification_strategy">>,P,<<"candidate_first">>),
    Timeout=maps:get(<<"lock_timeout_ms">>,P,30000),
    Pair={W,C,Mode,Strategy,Timeout},
    {Selected,SelectedStrategy}=case maps:get(pool_display,S,undefined) of
        Pair -> {maps:get(pool_mode,S),maps:get(pool_strategy,S)};
        _ -> set(wb_pool_workers,{text,integer_to_binary(W)}),
             set(wb_pool_schedulers,{text,integer_to_binary(C)}),
             set(wb_pool_timeout,{text,integer_to_binary(Timeout)}),
             set(wb_pool_mode,{label,mode_label(Mode)}),
             set(wb_pool_strategy,{label,strategy_label(Strategy)}), {Mode,Strategy}
    end,
    Resource=maps:get(<<"resources">>,P,#{}),
    Mem=maps:get(<<"available_bytes">>,Resource,null),
    Temp=maps:get(<<"temperature_c">>,Resource,null),
    MemText=case Mem of M when is_integer(M)->io_lib:format("~.1f GiB available",[M/(1 bsl 30)]); _->"RAM unknown" end,
    TempText=case Temp of T when is_number(T)->io_lib:format("~.1f°C",[float(T)]); _->"CPU temperature unknown" end,
    Note=io_lib:format("~B/~B active · ~B schedulers · ~ts · ~ts · ~ts",
        [maps:get(<<"active">>,P,0),W,maps:get(<<"allocated_schedulers">>,P,0),
         MemText,TempText,maps:get(<<"admission">>,P,<<"inactive">>)]),
    set(wb_pool_note,{label,unicode:characters_to_binary(Note)}),
    buttons(S#{pool_display:=Pair,pool_mode:=Selected,pool_strategy:=SelectedStrategy});
pool_view(_,S) -> S.

mode_label(<<"fail_fast">>) -> <<"Fail fast">>;
mode_label(<<"collect_all">>) -> <<"Collect all failures">>.

strategy_label(<<"candidate_first">>) -> <<"Candidate first">>;
strategy_label(<<"merge_first">>) -> <<"Merge first">>.

configure_pool(#{target:=Repo,pool_display:=Display}=S) when is_binary(Repo), Display =/= undefined ->
    case input(wb_repo)=:=Repo andalso saved(Repo,S) of
        true ->
            W=input(wb_pool_workers), C=input(wb_pool_schedulers), Mode=maps:get(pool_mode,S),
            Strategy=maps:get(pool_strategy,S), Timeout=input(wb_pool_timeout),
            perform(pool,Repo,fun() ->
                erm_work:request(["--repo",Repo,"worker","pool","--workers",W,"--schedulers",C,"--mode",Mode,"--strategy",Strategy,"--lock-timeout-ms",Timeout])
            end,S);
        false -> S
    end;
configure_pool(S) -> S.

worker_buttons(State) ->
    set(wb_start_worker, {show, State =:= <<"stopped">>}),
    set(wb_stop_worker, {show, State =:= <<"running">>}).

worker(Action, Command, #{target := Repo} = S) when is_binary(Repo) ->
    case input(wb_repo) =:= Repo andalso saved(Repo, S) of
        true -> perform(Action, Repo, fun() -> erm_work:request(["--repo",Repo,"worker",Command]) end, S);
        false -> S
    end;
worker(_, _, S) -> S.

retry_eligible(#{target := Repo} = S) when is_binary(Repo) ->
    case input(wb_repo) =:= Repo andalso saved(Repo,S) of
        true -> perform(retry_eligible,Repo,fun() ->
            erm_work:request(["--repo",Repo,"retry-eligible"]) end,S);
        false -> S
    end;
retry_eligible(S) -> S.

perform(Action, Repo, Fun, #{view := {_, Mode}} = S) ->
    message(case Action of
        <<"verify">> -> "Running EUnit using the configured verification strategy…";
        <<"conflicts">> -> "Checking the saved resolution against the selected main and candidate…";
        <<"resolution">> -> "Verifying the reviewed merge with EUnit…";
        <<"chat_history">> -> "Reading the local Codex history…";
        <<"merge">> -> "Merge running in background. Browse items or draft your next request.";
        <<"release">> -> "Running clean full regression on pinned main in the background…";
        <<"report">> -> "Preparing an editable report from the local log…";
        <<"abort">> -> "Stopping this verification attempt…";
        batch_plan -> "Checking all queued approvals in this checkout…";
        merge_ready -> "Testing each approved change against current main. Completed merges are kept.";
        retry_eligible -> "Checking stale candidates against updated main…";
        worker -> "Starting the verification worker…";
        stop_worker -> "Stopping new intake and verification…";
        _ -> "Loading work…"
    end),
    %% A poll sent before this click cannot overwrite the result. Refresh the
    %% original search, even while paused and even after a failed transaction.
    spawn_job({action, Repo, Action}, fun() ->
        case Fun() of
            {ok, #{<<"items">> := _,<<"pin">> := _} = Plan} when Action =:= batch_plan ->
                erm_work_os:checkpoint(), {batch_plan,Plan};
            {ok, #{<<"conflicts">> := _} = Plan} ->
                erm_work_os:checkpoint(), {conflicts, Plan};
            {ok, #{<<"report_text">> := Text, <<"item">> := Bound}} ->
                erm_work_os:checkpoint(), {report, Bound, Text};
            {ok, R} when is_map_key(<<"diff">>,R); is_map_key(<<"events">>,R);
                         is_map_key(<<"log_text">>,R); is_map_key(<<"chat_history">>,R) ->
                erm_work_os:checkpoint(), {view, R};
            Result ->
                Args = case {Action, Result, Mode} of
                    {<<"followup">>, {ok, _}, _} -> ["status"];
                    {_, _, {find, Q}} -> ["find", Q];
                    _ -> ["status"]
                end,
                %% A late abort may stop the refresh after the write has
                %% already committed. Never describe that write as aborted.
                case Action of
                    A when A =:= <<"merge">>; A =:= merge_ready ->
                        erm_work_os:progress({merge, refreshing, undefined});
                    _ -> ok
                end,
                try {refresh, Result, run(["--repo", Repo | Args])}
                catch throw:{work_cancelled,_} -> {refresh_stopped,Result} end
        end
    end, S#{view := {make_ref(), Mode}}).

run(Args) ->
    %% The monitored worker shares the CLI's validation and repository locks.
    %% All requests use explicit paths without changing the desktop VM's cwd.
    case erm_work:request(Args) of
        {ok, Result} -> Result;
        {error, Reason} -> {error, line(Reason)}
    end.

render(Kind,{draft_result,Path,Key,Item},S) ->
    Result=render(Kind,Item,S),
    ack_draft(Path,Key),
    Result;
render({action, _, <<"resolution">>}, {aborted, _}, S) ->
    message("Verification stopped. Drafts kept. Close the editor to refresh the item."),
    S#{pending := true};
render(cancelled, {aborted, _}, S) ->
    message("Refresh aborted. Refresh again to check the latest state."), clear(S#{pending := true});
render(Kind, {aborted, _}, S) when Kind =:= status; Kind =:= find; Kind =:= repos ->
    message("Loading stopped. Refresh to load the latest work."), S;
render({action, _, worker}, {aborted, _}, S) ->
    message("Stopped waiting for the worker. If already enabled, use Stop worker to disable it."),
    set(wb_stop_worker, {show, true}), S#{pending := true};
render(_, {aborted, _}, #{target := Repo, view := {_, Mode}} = S) when is_binary(Repo) ->
    message("Operation aborted. Checking the latest state…"),
    Args = case Mode of {find,Q} -> ["find",Q]; _ -> ["status"] end,
    spawn_job(cancelled, fun() -> run(["--repo",Repo|Args]) end,
              close_view(S#{view := {make_ref(),Mode}, confirm := none}));
render(_, {aborted, _}, S) ->
    message("Operation aborted. Completed steps were kept."), S;
render(cancelled, #{<<"items">> := _} = Data, S) ->
    Updated = render(status, Data, S),
    message("Operation aborted. Completed steps were kept."), Updated;
render({action, Repo, Action}, Reply, #{target := Repo} = S) ->
    case input(wb_repo) =:= Repo of
        true -> action_result(Action, Reply, S);
        false -> clear(bind(undefined, S))
    end;
render({chat, Key}, {draft, Pid}, #{chats := Chats} = S) ->
    message("Report ready in ERM Chat. Check for private data before choosing Send report to Codex."),
    S#{chats := Chats#{Key => Pid}};
render({chat, Key}, {draft_error, Pid, Why}, #{chats := Chats} = S) ->
    message(Why), S#{chats := Chats#{Key => Pid}};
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
render(session, #{<<"id">> := _} = Item, S) ->
    set(wb_query,{text,<<>>}),
    message("Existing session resumed. Continue from its recorded state."),
    rows([Item],S);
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
    WithLearning = S#{ecai => maps:get(<<"ecai">>, Data, #{})},
    S1 = rows(lists:sublist(Items, 100), release_status(Data,WithLearning)),
    case {Kind, Items} of
        {find, []} -> set(wb_hint, {label, "Try another description or create a worktree for this request."});
        {_, []} -> set(wb_hint, {label, "Describe a task, check its scope and choose New ChatGPT session to start."});
        _ -> ok
    end,
    S1;
render(_, _, S) -> message("Unexpected response. Check erm work status."), S.

%% The plan intentionally covers the whole checkout, including work outside
%% the visible filter. The backend revalidates the approvals on confirmation.
action_result(batch_plan,{batch_plan,#{<<"items">>:=[],<<"blocked">>:=Blocked,<<"skipped">>:=Held}},S) ->
    message(io_lib:format("No queued approvals ready. ~B merge blocked, ~B queued on hold. Check worker status or History.",
                          [length(Blocked),length(Held)])), S;
action_result(batch_plan,{batch_plan,#{<<"items">>:=Items,<<"pin">>:=Pin,<<"main">>:=Head,
                                      <<"blocked">>:=Blocked}},
              #{target:=Repo,confirm:=none,conflict:=none}=S) ->
    Names = [[short(Id),"  ",line(T),"  ",short(C)] ||
             #{<<"id">>:=Id,<<"title">>:=T,<<"candidate">>:=C} <- Items],
    Details = unicode:characters_to_binary([Repo,"\n",lists:join("\n",Names)]),
    Prompt = unicode:characters_to_binary(["Merge ",integer_to_binary(length(Items)),
        " queued approvals across all filters into main ",short(Head),
        "? Each runs EUnit. Earlier merges stay if stopped. Hover for the list."]),
    set(wb_question,[{label,Prompt},{tooltip,Details}]),
    set(wb_confirm,{label,"Merge ready"}),
    message(io_lib:format("~B ready. ~B merge blocked. Review the batch before confirming.",
                          [length(Items),length(Blocked)])),
    ask_confirmation({merge_ready,Repo,Pin},S);
action_result(<<"conflicts">>, {conflicts, #{<<"conflicts">> := [_|_]} = Plan},
              #{item := Item, conflict := none} = S) ->
    case available(<<"conflicts">>, Item) of
        true -> reopen_saved(Plan, S);
        false -> S
    end;
action_result(<<"conflicts">>, {conflicts, _}, S) ->
    message("The saved resolution is no longer available. Refresh the work item."), S;
action_result(<<"resolution">>, {refresh, {error, Why}, Data}, S) ->
    message(Why),
    retain_conflicts(Data, S);
action_result(<<"resolution">>, {refresh_stopped, {error, Why}}, S) ->
    message(Why), S#{pending := true};
action_result(<<"resolution">>, Reply, S) ->
    action_result(verified_resolution, Reply, close_conflicts(S));
action_result(merge_ready,{refresh_stopped,{ok,Batch}},S) ->
    message([batch_message(Batch)," Refresh to see current work."]), S#{pending := true};
action_result(Action, {refresh_stopped, Result}, S) ->
    Outcome = case Result of {ok,_} -> success(Action); {error,Why} -> Why end,
    message([Outcome," Refresh stopped. Refresh again to see the current state."]),
    clear(S#{pending := true});
action_result(<<"report">>, {report, #{<<"id">> := Id, <<"repository">> := Repo} = Item, Text},
              #{rows := Rows, selected := Previous} = S) ->
    Updated = [case maps:get(<<"id">>, R) of Previous -> Item; _ -> R end || R <- Rows],
    S1 = rows(Updated, S#{selected := Id, pending := true}),
    open_chat(Repo, Item, Text, S1);
action_result(Action, {view, #{<<"diff">> := Diff, <<"review_commit">> := Commit}}, S) ->
    case Action of
        <<"review">> ->
            Title = <<"Candidate ", (short(Commit))/binary>>,
            Item = maps:get(item, S),
            true = Commit =:= maps:get(<<"candidate">>, Item),
            show_view(Title, erm_work_patch_view:number(Diff), buttons(S#{reviewed := review_key(Item)}));
        <<"preview">> ->
            Item = maps:get(item, S),
            true = Commit =:= maps:get(<<"preview">>, Item),
            show_view(<<"Merged preview ", (short(Commit))/binary>>, erm_work_patch_view:number(Diff),
                      buttons(S#{previewed := review_key(Item)}))
    end;
action_result(<<"chat_history">>, {view, #{<<"chat_history">> := Text}}, S) ->
    show_view(<<"Codex history (local, read only)">>, Text, S);
action_result(_, {view, #{<<"log_text">> := Text}}, S) ->
    show_view(<<"Verification log">>, erm_work_info:clean_log(Text), true, S);
action_result(_, {view, #{<<"events">> := Events}}, S) ->
    Lines = [[integer_to_binary(N), "  ", A, "\n", D, "\n\n"] ||
              #{<<"seq">> := N, <<"action">> := A, <<"detail">> := D} <- lists:reverse(Events)],
    show_view(<<"History · newest first"/utf8>>, iolist_to_binary(Lines), S);
action_result(_, {refresh, Result, {error, Reason}}, S) ->
    message([case Result of {error, Why} -> [Why, " "]; _ -> "" end, "Refresh failed. ", Reason]),
    clear(S#{pending := true});
action_result(Action, {refresh, Result, Data}, S) ->
    S1 = case {Action, Result} of
        {<<"followup">>, {ok, #{<<"id">> := Id}}} -> S#{selected := Id, view := {make_ref(), status}};
        {worker, {ok, _}} -> worker_buttons(<<"running">>), S;
        {stop_worker, {ok, _}} -> worker_buttons(<<"stopped">>), S;
        {pool, {ok, Settings}} -> pool_view(Settings,S);
        _ -> S
    end,
    Kind = case maps:get(view, S1) of {_, status} -> status; _ -> find end,
    Updated = render(Kind, Data, close_view(S1)),
    case Result of
        {error, Why} -> message(Why);
        {ok, #{<<"requeued">>:=Ids,<<"skipped">>:=Skipped}} when Action =:= retry_eligible ->
            message([io_lib:format("Requeued ~B stale candidate(s); ~B blocked.",[length(Ids),length(Skipped)]),
                case Skipped of [#{<<"reason">>:=Reason}|_] -> [" First blocker: ",Reason]; [] -> "" end]);
        {ok,Batch} when Action =:= merge_ready -> message(batch_message(Batch));
        {ok, _} -> message(success(Action))
    end,
    Updated.

batch_message(#{<<"merged">>:=Done,<<"skipped">>:=Skipped,<<"status">>:=Status}) ->
    [io_lib:format("Batch ~s. ~B merged, ~B skipped.",[Status,length(Done),length(Skipped)]),
     case Skipped of
         [#{<<"id">>:=Id,<<"reason">>:=Why}|_] -> [" ",short(Id)," ",Why];
         [] -> ""
     end].

success(verified_resolution) -> "Saved manual resolution passed EUnit. Open Review diff and Merged preview before advancing the item.";
success(<<"discard_resolution">>) -> "Resolution discarded. Candidate and chat preserved.";
success(<<"scope">>) -> "Scope expanded. Reopen Codex chat to resume the same history; verify again before accepting.";
success(<<"abort">>) -> "Verification aborted. The candidate is available for review or retry.";
success(<<"accept">>) -> "Accepted on the work branch. Queue for merge when ready.";
success(<<"queue">>) -> "Queued. Check the target and confirm the merge separately.";
success(<<"merge">>) -> "Merged into local main. Full regression pending Release. Nothing was pushed.";
success(<<"release">>) -> "Full regression passed. Local verified release tag and receipt recorded.";
success(<<"verify">>) -> "EUnit passed. Check the selected item for the next step.";
success(<<"retry">>) -> "Verification requested. Check the worker status for progress.";
success(<<"prepare">>) -> "Candidate prepared. Review the diff and run EUnit.";
success(<<"repair">>) -> "Repair snapshot ready. Before sending, add any error details or earlier decisions the new chat needs.";
success(<<"recover">>) -> "Recovery finished. Check the selected item.";
success(<<"learned">>) -> "Recorded the matching ECAI learning cycle.";
success(pool) -> "Verifier pool settings saved. Running jobs keep their allocation and verification mode.";
success(worker) -> "Verification worker running.";
success(stop_worker) -> "New checks paused for this repository. Use Abort checks to stop an active verification.";
success(_) -> "Snapshot ready. Open ERM Chat or attach the archive to ChatGPT.".

%% Drafts exist only in this sensitive process and the two visible editors.
%% No branch, candidate or chat is changed while working through the files.
open_conflicts(#{<<"conflicts">> := []}, S) ->
    message("No manual conflicts found. Run normal verification."),
    S;
open_conflicts(#{<<"pin">> := Pin, <<"conflicts">> := [_|_] = Files}, #{item := Item} = S) ->
    Drafts = maps:from_list([{P, T} || #{<<"path">> := P, <<"proposed">> := T} <- Files]),
    C = #{pin => Pin, files => list_to_tuple(Files), index => 1, source => <<"main">>,
          drafts => Drafts, done => #{}, reviews => #{}, mode => summary, chunk => 1, undo => none},
    set(wb_browser, {show,false}),
    set(wb_conflict_item, {label, unicode:characters_to_binary([
        line(maps:get(<<"title">>,Item)), "    ·    main ", short(maps:get(<<"main_head">>,Item)),
        "    ·    candidate ", short(maps:get(<<"candidate">>,Item))])}),
    message("Review the summary. Auto-resolve only changes the draft. Verify when every file is reviewed."),
    %% A confirmed discard hides a disabled panel. Restore its controls
    %% from the new review state before showing the same GTK widgets.
    Next = buttons(conflict_page(S#{conflict := C, confirm := none})),
    set(wb_conflict_panel, {show,true}),
    Next.

close_conflicts(S) ->
    set(wb_conflict_panel, {show,false}),
    set(wb_resolution, {text,<<>>}),
    set(wb_conflict_source, {text,<<>>}),
    clear_diff(wb_numbered_diff),
    set(wb_review_note,{text,<<>>}),
    [set(K,{label,<<>>}) || K <- [wb_review_result,wb_held_note,wb_selected_brief,
                                   wb_brief_a,wb_brief_b,wb_brief_c,wb_decisions]],
    [set(K,{label,<<>>}) || K <- [wb_change_summary,wb_chunk_info,wb_chunk_choices]],
    set(wb_browser, {show,true}),
    buttons(S#{conflict := none, confirm := none, pending := true}).

%% A failed EUnit attempt can update the ledger timestamp. Only allow the
%% same item and the same pair of commits to reuse this editor. The backend
%% checks the plan and chat pins again before making any verification write.
retain_conflicts(#{<<"items">> := Rows}, #{item := Old, selected := Id, conflict := #{drafts := Drafts}} = S) ->
    Keys = [<<"repository">>, <<"id">>, <<"token">>, <<"codex_token">>, <<"scope">>,
            <<"base">>, <<"main_head">>, <<"candidate">>, <<"patch">>],
    Hash = erm_work_os:digest(term_to_binary(Drafts,[deterministic])),
    case [R || R = #{<<"id">> := I, <<"resolution">> := #{<<"verified">> := false, <<"edits">> := H}} <- Rows,
               I =:= Id, H =:= Hash,
               maps:with(Keys, R) =:= maps:with(Keys, Old)] of
        [Fresh] -> S#{item := Fresh, pending := true};
        _ -> S#{pending := true}
    end;
retain_conflicts(_, S) -> S#{pending := true}.

conflict_click(wb_cancel, S) -> buttons(S#{confirm := none});
conflict_click(wb_confirm, #{confirm := close_editor} = S) -> leave_editor(S);
conflict_click(wb_confirm, #{confirm := resolution} = S) ->
    read_conflict(wb_conflict_verify, S);
conflict_click(_, #{confirm := Q} = S) when Q =/= none -> S;
conflict_click(wb_conflict_discard, #{conflict := #{files := Files, drafts := D} = C} = S) ->
    Drafts = D#{maps:get(<<"path">>,current_file(C)) := gtkgs:read(wb_resolution,text)},
    HasNotes = gtkgs:read(wb_review_note,text) =/= <<>> orelse
        lists:any(fun erm_work_chunk_review:dirty/1,maps:values(maps:get(reviews,C))),
    case not HasNotes andalso lists:all(fun(#{<<"path">> := P, <<"proposed">> := T}) -> maps:get(P, Drafts) =:= T end,
                   tuple_to_list(Files)) of
        true -> leave_editor(S);
        false ->
            set(wb_question, {label,"Close editor? Unsaved edits, flags and local notes will be lost. The candidate and saved resolutions stay intact."}),
            set(wb_confirm, {label,"Close editor"}),
            ask_confirmation(close_editor, S)
    end;
conflict_click(_, #{conflict := #{read_error := true}} = S) -> S;
%% The only legal result for a deletion is the pinned main blob. Hidden
%% editor, chunk and generic review actions cannot approve or replace it.
conflict_click(Name, #{conflict := #{files := Files, index := I, done := Done}} = S)
        when map_get(<<"kind">>,element(I,Files)) =:= <<"modify_delete">> ->
    case Name of
        wb_show_diff -> keep_main_diff(S);
        wb_conflict_base -> conflict_source(<<"base">>, S);
        wb_conflict_main -> conflict_source(<<"main">>, S);
        N when N =:= wb_conflict_previous; N =:= wb_conflict_next; N =:= wb_next_open ->
            read_conflict(Name,S);
        wb_conflict_verify when map_size(Done) =:= tuple_size(Files) ->
            read_conflict(Name,S);
        _ -> S
    end;
conflict_click(wb_conflict_base, S) -> conflict_source(<<"base">>, S);
conflict_click(wb_conflict_main, S) -> conflict_source(<<"main">>, S);
conflict_click(wb_conflict_candidate, S) -> conflict_source(<<"candidate">>, S);
conflict_click(Name, S) -> read_conflict(Name, S).

leave_editor(#{view := {_, Mode}} = S) ->
    Kind = case Mode of {find,_} -> find; status -> status end,
    request(Kind, close_conflicts(S)).

read_conflict(Name, S) ->
    %% Read exactly what is on screen. An unsuccessful GTK read must not
    %% become an empty file, and leading spaces and final LF are significant.
    case gtkgs:read(wb_resolution, text) of
        Bytes when is_binary(Bytes) ->
            try conflict_edit(Name, Bytes, save_note(S))
            catch throw:{work_error, Why} -> message(Why), buttons(S#{confirm := none}) end;
        _ -> message("Could not read the editor. No edits were submitted."), S
    end.

current_file(#{files := Files, index := I}) -> element(I, Files).

draft_controls() ->
    [wb_auto_chunk,wb_auto_file,wb_keep_main,wb_use_candidate,wb_undo,wb_conflict_mark,
     wb_approve_next,wb_flag_review,wb_unflag,wb_next_flag,wb_ack_note,wb_chunk_prev,
     wb_chunk_next,wb_jump_a,wb_jump_b,wb_jump_c,wb_group_prev,wb_group_next,
     wb_conflict_previous,wb_conflict_next,
     wb_show_diff,wb_edit_resolution,wb_diff_scope,wb_suggestion,wb_next_open,wb_conflict_verify].

review(#{reviews := Reviews,index := I}) -> maps:get(I,Reviews).

put_review(R,#{reviews := Reviews,index := I}=C) -> C#{reviews := Reviews#{I => R}}.

save_note(#{conflict := #{mode := edit}}=S) -> S;
save_note(#{conflict := #{chunk := Pos}=C}=S) ->
    case review(C) of
        #{rows := []} -> S;
        R ->
            Updated = erm_work_chunk_review:remember(R,Pos,gtkgs:read(wb_review_note,text)),
            S#{conflict := put_review(Updated,C)}
    end.

visit_file(At,#{index := I,chunk := Pos}=C,S) ->
    Positions = maps:get(positions,C,#{}),
    conflict_page(S#{conflict := C#{index := At, chunk := maps:get(At,Positions,1),
        positions => Positions#{I => Pos}, mode := summary, undo := none}}).

next_open(#{files := Files,index := I,done := Done}) ->
    case [K || K <- lists:seq(I+1,tuple_size(Files)) ++ lists:seq(1,I-1),
               not is_map_key(map_get(<<"path">>,element(K,Files)),Done)] of
        [] -> none;
        [K|_] -> K
    end.

visit_chunk(Pos,#{mode := Mode}=C,S) ->
    View = case Mode of summary -> summary; _ -> diff end,
    conflict_progress(S#{conflict := C#{chunk := Pos,mode := View}}).

conflict_edit(wb_conflict_find, Bytes, #{conflict := #{mode := edit}} = S) ->
    find_marker(Bytes), S;
conflict_edit(Name, Bytes, #{conflict := #{index := I, files := Files, drafts := D, done := Done,
                                          mode := Mode, chunk := Chunk} = C} = S) ->
    Path = maps:get(<<"path">>, current_file(C)),
    Same = Bytes =:= maps:get(Path,D),
    erm_work_os:require(Same orelse (Mode =:= edit andalso not maps:is_key(Path,Done)),
                        "Draft changed unexpectedly. Reopen the conflict review."),
    Drafts = D#{Path := Bytes},
    Updated = case Same of
        true -> C;
        false ->
            Fresh = erm_work_chunk_review:edited(current_file(C),Bytes,review(C)),
            put_review(Fresh,C#{drafts := Drafts,undo := none,chunk := 1})
    end,
    Editable = not maps:is_key(Path,Done),
    R = #{rows := Open,holds := Holds} = review(Updated),
    Count = length(Open),
    case Name of
        wb_conflict_previous when I > 1 ->
            visit_file(I-1,Updated,S);
        wb_conflict_next when I < tuple_size(Files) ->
            visit_file(I+1,Updated,S);
        wb_next_open ->
            case next_open(Updated) of none -> S; At -> visit_file(At,Updated,S) end;
        wb_show_diff ->
            Mode1 = case Mode of summary -> diff; edit -> diff; _ -> summary end,
            conflict_progress(S#{conflict := Updated#{mode := Mode1}});
        wb_diff_scope when Mode =:= diff; Mode =:= file_diff; Mode =:= suggestion ->
            Mode1 = case Mode of file_diff -> diff; _ -> file_diff end,
            conflict_progress(S#{conflict := Updated#{mode := Mode1}});
        wb_suggestion when Mode =:= diff; Mode =:= suggestion ->
            Mode1 = case Mode of diff -> suggestion; _ -> diff end,
            conflict_progress(S#{conflict := Updated#{mode := Mode1}});
        wb_edit_resolution ->
            Mode1 = case Mode of edit -> summary; _ -> edit end,
            View = conflict_progress(S#{conflict := Updated#{mode := Mode1}}),
            case {Mode1,Count} of
                {edit,N} when N > 0 ->
                    Stamp = maps:get(draft_stamp,maps:get(conflict,View)),
                    erlang:send_after(90,self(),{reveal_chunk,Stamp});
                _ -> ok
            end,
            View;
        wb_group_next when Mode =:= summary, Count > 3 ->
            visit_chunk(min(Count,((Chunk-1) div 3)*3+4),C,S);
        wb_group_prev when Mode =:= summary, Chunk > 3 ->
            visit_chunk(((Chunk-1) div 3)*3-2,C,S);
        wb_chunk_prev when Mode =/= edit, Chunk > 1 -> visit_chunk(Chunk-1,C,S);
        wb_chunk_next when Mode =/= edit, Count > 1 -> visit_chunk(Chunk rem Count+1,C,S);
        wb_next_flag when Mode =/= edit -> visit_chunk(erm_work_chunk_review:next_flag(R,Chunk),C,S);
        Key when Mode =/= edit, is_map_key(Key,map_get(jumps,C)) ->
            visit_chunk(maps:get(Key,maps:get(jumps,C)),C,S);
        wb_flag_review when Editable, Mode =/= edit, Count > 0 ->
            Flagged = erm_work_chunk_review:flag(R,Chunk,Path),
            message("Local review complete. This chunk is on hold until you approve it or clear the flag."),
            conflict_progress(S#{conflict := put_review(Flagged,C)});
        wb_unflag when Editable, Mode =/= edit ->
            conflict_progress(S#{conflict := put_review(erm_work_chunk_review:clear(R,Chunk),C)});
        wb_ack_note when Editable, Mode =/= edit, Holds =/= [] ->
            conflict_progress(S#{conflict := put_review(erm_work_chunk_review:acknowledge(R),C)});
        wb_approve_next when Editable, Mode =/= edit, Count > 0 ->
            case maps:get(auto,lists:nth(Chunk,Open)) of
                none -> visit_chunk(Chunk,C#{mode := diff},S);
                _ -> resolve_draft(approve,Bytes,S)
            end;
        wb_auto_chunk when Editable, Mode =/= edit -> resolve_draft(chunk, Bytes, S);
        wb_auto_file when Editable, Mode =/= edit -> resolve_draft(file, Bytes, S);
        wb_keep_main when Editable, Mode =:= diff, map_get(can_choose,C) -> resolve_draft(main, Bytes, S);
        wb_use_candidate when Editable, Mode =:= diff, map_get(can_choose,C) -> resolve_draft(candidate, Bytes, S);
        wb_undo when Editable, Mode =/= edit ->
            case maps:get(undo,C) of
                none -> S;
                {Old,Pos,Prev} ->
                    message("Restored the previous draft and its review notes."),
                    Restored = erm_work_chunk_review:restore(Prev,R),
                    update_draft(Old, put_review(Restored,C#{undo := none, chunk := Pos}), S)
            end;
        wb_conflict_mark when Holds =/= [] ->
            message("Check the notes from the earlier draft before marking this file reviewed."),
            conflict_progress(S#{conflict := Updated#{mode := summary}});
        wb_conflict_mark ->
            Marked = case maps:is_key(Path,Done) of
                true -> maps:remove(Path,Done);
                false ->
                    erm_work_os:require(erm_work_chunk_review:pending(R) =:= 0,
                        "Review flagged chunks before marking the file reviewed."),
                    erm_work_git:check_resolution(Bytes),
                    Done#{Path => true}
            end,
            message(case {maps:is_key(Path,Marked),map_size(Marked) =:= tuple_size(Files)} of
                {false,_} -> "Edit the resolution, then mark this file reviewed again.";
                {true,false} -> "File reviewed. Use Previous file or Next file to check the remaining drafts.";
                {true,true} -> "All files reviewed. Choose Verify resolution to run EUnit on the combined result."
            end),
            Reviewed = conflict_progress(S#{conflict := Updated#{done := Marked,mode := summary}}),
            %% Another file required a text decision after a confirmed keep.
            %% Only now can the user verify the entire combined result.
            case map_size(Marked) =:= tuple_size(Files) andalso
                 lists:any(fun is_modify_delete/1,tuple_to_list(Files)) of
                true -> confirm_resolution(Reviewed);
                false -> Reviewed
            end;
        wb_conflict_verify when map_size(Done) =:= tuple_size(Files) ->
            confirm_resolution(S#{conflict := Updated});
        wb_conflict_verify ->
            message("Review every file before verification."),
            conflict_progress(buttons(S#{conflict := Updated, confirm := none}));
        _ -> S
    end.

resolve_draft(Choice, Bytes, #{conflict := #{chunk := Pos} = C} = S) ->
    R = review(C),
    case erm_work_chunk_review:apply_choice(current_file(C),Bytes,Choice,Pos,R) of
        unchanged -> message("No eligible suggestion here. Check the diff or edit the resolution."), S;
        {New,N,Next,R1} ->
            Verb = case Choice of file -> "Staged "; chunk -> "Staged "; _ -> "Approved " end,
            message([Verb,integer_to_binary(N),case N of 1 -> " chunk"; _ -> " chunks" end,
                     " in this draft. Check the result or undo the change."]),
            Mode = case maps:get(mode,C) of suggestion -> diff; M -> M end,
            update_draft(New, put_review(R1,C#{undo := {Bytes,Pos,R}, chunk := Next, mode := Mode}), S)
    end.

update_draft(Text, #{drafts := D} = C, S) ->
    Path = maps:get(<<"path">>, current_file(C)),
    Next = S#{conflict := C#{drafts := D#{Path := Text}}},
    conflict_progress(load_conflict_text(wb_resolution,Text,Next)).

confirm_resolution(#{confirm := none, item := Item, conflict := #{files := Files}} = S) ->
    set(wb_question, {label, unicode:characters_to_binary([
        "Verify ", count(tuple_to_list(Files), "reviewed file", "reviewed files"),
        " against main ", short(maps:get(<<"main_head">>,Item)),
        " with EUnit? The candidate and Codex history will stay intact."])}),
    set(wb_confirm, {label, "Verify resolution"}),
    ask_confirmation(resolution, S);
confirm_resolution(#{confirm := resolution, item := Item, target := Repo, selected := Id,
                     conflict := #{pin := Pin, drafts := Edits}} = S) ->
    Ready = buttons(S#{confirm := none}),
    case input(wb_repo) =:= Repo andalso saved(Repo,S) andalso
         maps:get(<<"id">>,Item) =:= Id andalso maps:get(<<"repository">>,Item) =:= Repo andalso
         allowed(<<"conflicts">>,S) of
        false -> message("Work item changed. Close the editor and refresh before verifying."), Ready;
        true ->
            set(wb_conflict_panel, {enable,false}),
            perform(<<"resolution">>, Repo,
                    fun() -> erm_work:resolve_conflicts(Repo,Item,Pin,Edits) end, Ready)
    end.

conflict_page(#{conflict := #{index := I, files := Files, drafts := Drafts, source := Source} = C} = S) ->
    #{<<"path">> := Path, <<"reason">> := Reason, <<"mode">> := Mode} = current_file(C),
    set(wb_conflict_previous, {enable, I > 1}),
    set(wb_conflict_next, {enable, I < tuple_size(Files)}),
    set(wb_conflict_reason, [{label,conflict_reason(Reason)},{tooltip,line(Reason)}]),
    Text = maps:get(Path, Drafts),
    R = case maps:find(I,maps:get(reviews,C)) of
        {ok,Known} -> Known;
        error -> erm_work_chunk_review:open(current_file(C),Text)
    end,
    S0 = load_conflict_text(wb_resolution, Text, S#{conflict := put_review(R,C)}),
    set(wb_review_scroll,{scroll_y,0}),
    set(wb_conflict_right, {scroll_y,0}),
    S1 = conflict_progress(conflict_source(Source, S0)),
    set(wb_conflict_path, {label, iolist_to_binary([integer_to_binary(I), "/",
        integer_to_binary(tuple_size(Files)), "    ", line(Path), "    ", Mode])}),
    keep_main_controls(S1).

is_modify_delete(File) -> maps:get(<<"kind">>, File, none) =:= <<"modify_delete">>.

keep_main_controls(#{conflict := C} = S) ->
    File = current_file(C),
    Keep = is_modify_delete(File),
    Readable = not maps:get(read_error,C,false),
    Stamp = make_ref(),
    set(wb_keep_main_file,[{show,Keep},{enable,Keep andalso Readable},{data,Stamp}]),
    set(wb_conflict_mark,[{show,not Keep},{enable,not Keep andalso Readable}]),
    [set(K,{show,not Keep}) || K <- [wb_edit_resolution,wb_conflict_candidate,wb_conflict_find]],
    case Keep andalso Readable of
        false -> S#{conflict := maps:without([keep_stamp,keep_diff],C)};
        true ->
            #{<<"path">> := Path, <<"reason">> := Reason} = File,
            Approved = maps:is_key(Path,maps:get(done,C)),
            set(wb_conflict_reason,{label,Reason}),
            set(wb_keep_main_file,{label,case Approved of
                true -> "Undo keep main";
                false -> "Keep main file"
            end}),
            set(wb_resolution,{editable,false}),
            set(wb_undo,{show,false}),
            set(wb_conflict_state,{label,"Main file (read only)"}),
            set(wb_change_title,{label,"Keep main file and preserve remaining changes"}),
            set(wb_change_summary,{label,
                "Keep the contents and permissions from main. Only this deletion is skipped in the merged preview."}),
            set(wb_chunk_info,{label,case Approved of
                true -> "Keeping main in this draft. Review any other conflicts before verification.";
                false -> "Show diff to inspect what changed on main. Confirming the last file starts EUnit."
            end}),
            S#{conflict := C#{keep_stamp => Stamp,keep_diff => false}}
    end.

%% The candidate has no file here. Compare base to main, alongside the
%% complete read-only result. Never turn display text into resolution bytes.
keep_main_diff(#{conflict := #{keep_diff := true} = C} = S) ->
    set(wb_conflict_panes,{show,false}),
    set(wb_summary_panel,{show,true}),
    set(wb_show_diff,{label,"Show diff"}),
    S#{conflict := maps:remove(keep_diff,C)};
keep_main_diff(#{conflict := C} = S) ->
    #{<<"base">> := Base, <<"main">> := Main} = current_file(C),
    {_,Diff} = erm_work_line_diff:preview(Base,Main),
    Next = load_conflict_text(wb_conflict_source,Diff,S#{conflict := C#{keep_diff => true}}),
    set(wb_conflict_ref,{label,"Base to main (numbered changes)"}),
    set(wb_conflict_left,{scroll_y,0}),
    set(wb_show_diff,{label,"Hide diff"}),
    set(wb_summary_panel,{show,false}),
    set(wb_conflict_panes,{show,true}),
    Next.

ask_keep_main(#{conflict := #{read_error := true}} = S) -> S;
ask_keep_main(#{item := Item, conflict := #{done := Done,files := Files} = C} = S) ->
    #{<<"path">> := Path} = current_file(C),
    case maps:is_key(Path,Done) of
        true -> conflict_page(S#{conflict := C#{done := maps:remove(Path,Done)}});
        false ->
            {Label,Next} = case map_size(Done)+1 =:= tuple_size(Files) of
                true -> {"Keep and verify","Run scoped EUnit on the combined preview now?"};
                false -> {"Keep and continue","Continue to the next unresolved file before running EUnit?"}
            end,
            Prompt = {keep_main_file,make_ref()},
            set(wb_question,{label,unicode:characters_to_binary([
                "Keep ",line(Path)," from main ",short(maps:get(<<"main_head">>,Item)),
                " and skip its deletion in ",short(maps:get(<<"candidate">>,Item)),
                "? All other changes and Codex history stay intact. ",Next])}),
            set(wb_confirm,[{label,Label},{data,Prompt}]),
            set(wb_cancel,{data,Prompt}),
            buttons(S#{confirm := Prompt})
    end.

approve_keep_main(#{conflict := #{done := Done,files := Files,drafts := Drafts} = C} = S) ->
    #{<<"path">> := Path,<<"main">> := Main} = current_file(C),
    case maps:get(Path,Drafts) =:= Main andalso gtkgs:read(wb_resolution,text) =:= Main
            andalso not maps:get(read_error,C,false) of
        false ->
            message("Could not confirm the exact main file. Reopen conflict review."), S;
        true ->
            Marked = Done#{Path => true},
            Updated = C#{done := Marked},
            case [J || J <- lists:seq(1,tuple_size(Files)),
                       not is_map_key(map_get(<<"path">>,element(J,Files)),Marked)] of
                [] ->
                    %% Use the normal pinned resolution transaction and its
                    %% scoped verifier, including cancellation and retry.
                    case conflict_page(S#{conflict := Updated}) of
                        #{conflict := #{read_error := true}} = Failed -> Failed;
                        Ready -> confirm_resolution(Ready#{confirm := resolution})
                    end;
                [Next|_] ->
                    message("Keeping main in the draft. Review the remaining conflicts before verification."),
                    conflict_page(S#{conflict := Updated#{index := Next,chunk := 1,mode := summary,undo := none}})
            end
    end.

%% A transport error or a changed encoding must never be approved as an edit.
load_conflict_text(Widget, Text, #{conflict := C} = S) ->
    case gtkgs:config(Widget, {text,Text}) =:= ok andalso gtkgs:read(Widget,text) =:= Text of
        true -> S;
        false ->
            message("Could not display the exact file contents. Close this editor and reopen the review."),
            set(wb_conflict_mark,{enable,false}),
            set(wb_conflict_verify,{enable,false}),
            S#{conflict := C#{read_error => true}}
    end.

conflict_source(Key, #{item := Item, conflict := C} = S) ->
    Commit = case Key of <<"main">> -> <<"main_head">>; _ -> Key end,
    Next = load_conflict_text(wb_conflict_source, maps:get(Key,current_file(C)), S#{conflict := C#{source := Key}}),
    set(wb_conflict_left, {scroll_y,0}),
    set(wb_conflict_ref, {label, iolist_to_binary([Key, "  ", short(maps:get(Commit,Item)), "  (read only)"])}),
    Next.

conflict_reason(Why) ->
    case binary:match(Why,<<"attribute_context_changed">>) of
        nomatch -> "Main and the candidate both changed this file. Hover for the original diagnostic.";
        _ -> "Erlang declarations changed. Check that the combined file keeps the required declarations."
    end.

conflict_progress(#{conflict := #{read_error := true}} = S) ->
    set(wb_conflict_panes,{show,false}),
    set(wb_summary_panel,{show,false}),
    set(wb_diff_panel,{show,false}),
    set(wb_resolution,{editable,false}), S;
conflict_progress(#{conflict := #{done := Done, files := Files, mode := Mode} = C} = S) ->
    Locked = maps:is_key(maps:get(<<"path">>,current_file(C)),Done),
    set(wb_conflict_progress, {label,iolist_to_binary([integer_to_binary(map_size(Done)), " of ",
        integer_to_binary(tuple_size(Files)), " reviewed"])}),
    set(wb_conflict_mark, [{enable,true},{label,case Locked of true -> "Edit again"; false -> "Mark reviewed" end}]),
    set(wb_conflict_state, {label,case Locked of true -> "Reviewed"; false -> "Editable draft" end}),
    set(wb_conflict_verify, {enable,map_size(Done) =:= tuple_size(Files)}),
    set(wb_resolution, {editable,Mode =:= edit andalso not Locked}),
    set(wb_conflict_panes,{show,Mode =:= edit}),
    set(wb_summary_panel,{show,Mode =/= edit}),
    Comparing = Mode =:= diff orelse Mode =:= file_diff orelse Mode =:= suggestion,
    set(wb_next_open,{enable,next_open(C) =/= none}),
    set(wb_show_diff,{label,case Comparing of true -> "Hide diff"; false -> "Show diff" end}),
    set(wb_edit_resolution,{label,case Mode of
        edit -> "Back to summary";
        _ when Locked -> "View source";
        _ -> "Edit resolution"
    end}),
    set(wb_diff_panel,{show,Comparing}),
    set(wb_undo,[{show,Mode =/= edit},{enable,not Locked andalso maps:get(undo,C) =/= none}]),
    Stamp = make_ref(),
    [set(N, {data, Stamp}) || N <- draft_controls()],
    Updated = S#{conflict := C#{draft_stamp => Stamp, can_choose => false}},
    case Mode of
        edit -> Updated;
        _ -> conflict_summary(Updated,Locked)
    end.

%% Summary and numbered comparison are separate from the editable bytes.
%% Recompute from the exact draft whenever the user leaves the editor.
conflict_summary(#{conflict := #{drafts := Drafts, mode := Mode, chunk := Pos} = C} = S,Locked) ->
    #{<<"path">> := Path, <<"base">> := Base, <<"main">> := Main,
      <<"candidate">> := Candidate} = File = current_file(C),
    Text = maps:get(Path,Drafts),
    #{rows := Chunks,manual := Manual,decisions := Decisions,holds := Holds} = R = review(C),
    {Title,Description} = case {Manual,Chunks} of
        {false,[]} -> {"What changes on main", erm_work_change_summary:describe(Path,Main,Text)};
        _ -> {"Candidate changes since the base",erm_work_change_summary:describe(Path,Base,Candidate)}
    end,
    set(wb_change_title,{label,Title}),
    set(wb_change_summary,{label,Description}),
    set(wb_overview,{show,Mode =:= summary}),
    set(wb_selected_brief,{show,Mode =/= summary}),
    N = length(Chunks),
    Index = max(1,min(Pos,N)),
    set(wb_group_pager,{show,N > 3}),
    set(wb_group_prev,{enable,Index > 3}),
    set(wb_group_next,{enable,((Index-1) div 3+1)*3 < N}),
    Selected = case Chunks of [] -> none; _ -> lists:nth(Index,Chunks) end,
    CanChoose = comparison(Mode,Selected,File,Text) andalso not Locked,
    Flags = length([ok || #{flag := F} <- Chunks, F =/= none]),
    Ready = length([ok || #{auto := A,flag := none} <- Chunks, A =/= none]),
    Auto = length([ok || {_,K} <- Decisions,K =:= file orelse K =:= chunk]),
    set(wb_decisions,{label,unicode:characters_to_binary(io_lib:format(
        "~B approved   ·   ~B staged   ·   ~B open   ·   ~B flagged",
        [length(Decisions)-Auto,Auto,N,Flags]))}),
    held_notice(Holds),
    set(wb_chunk_nav,{show,N > 0}),
    set(wb_chunk_prev,{enable,Index > 1}),
    set(wb_chunk_next,[{enable,N > 1},{label,case Index =:= N andalso N > 1 of
        true -> "Back to first"; false -> "Skip to next" end}]),
    set(wb_next_flag,{enable,Flags > 0 andalso erm_work_chunk_review:next_flag(R,Index) =/= Index}),
    set(wb_keep_main,[{show,CanChoose},{enable,CanChoose}]),
    set(wb_use_candidate,[{show,CanChoose},{enable,CanChoose}]),
    set(wb_chunk_choices,{show,N > 0}),
    set(wb_auto_file,{enable,not Locked andalso Ready > 0}),
    Jumps = overview(Mode,Path,Chunks,Index),
    case Selected of
        none ->
            set(wb_review_note,{text,<<>>}),
            set(wb_auto_chunk,{enable,false}),
            set(wb_approve_next,{enable,false}),
            set(wb_chunk_info,{label,case {Manual,Locked,Text} of
                {true,_,_} -> "Check the markers in the editor to finish this draft.";
                {_,true,_} -> "Reviewed. Choose Edit again to unlock the draft.";
                {_,_,<<>>} -> "Empty draft. Open the editor to supply a resolution.";
                _ -> "No unresolved chunks. Check the summary or diff, then mark this file reviewed."
            end});
        #{id := Id,flag := Flag,auto := Suggestion,start := Start,note := Note} ->
            Line = newlines(binary:part(Text,0,Start))+1,
            set(wb_chunk_info,{label,unicode:characters_to_binary(io_lib:format(
                "Chunk ~B of ~B   ·   #~B   ·   Draft line ~B   ·   ~B ready to auto-resolve",
                [Index,N,Id,Line,Ready]))}),
            set(wb_selected_brief,{label,erm_work_chunk_brief:describe(Path,Selected)}),
            set(wb_review_note,{text,Note}),
            set(wb_unflag,{show,Flag =/= none}),
            set(wb_flag_review,{label,case Flag of none -> "Flag for review"; _ -> "Review again" end}),
            Advice = case Flag of
                none -> <<"Notes stay in this editor. Flag for review runs local checks and holds this chunk.">>;
                _ -> <<"Flagged  ·  Local review  ·  "/utf8,
                       (erm_work_chunk_brief:references(Selected))/binary,Flag/binary>>
            end,
            set(wb_review_result,{label,Advice}),
            Safe = Suggestion =/= none,
            set(wb_auto_chunk,{enable,not Locked andalso Safe andalso Flag =:= none}),
            set(wb_approve_next,[{enable,not Locked},{show,Safe orelse Mode =/= diff},
                {label,case Safe of true -> "Approve & next"; false -> "Review choices" end}]),
            set(wb_chunk_choices,{label,case {Safe,Mode,CanChoose,Ready} of
                {false,summary,_,0} -> "No safe automatic edits. Review both sides or combine them in the editor.";
                {_,diff,false,_} -> "Open the editor to check the full source before choosing a side.";
                {_,suggestion,_,_} -> "Proposed combination. Approve to apply it to the draft.";
                {true,_,_,_} -> chunk_reason(Suggestion);
                _ -> chunk_reason(none)
            end})
    end,
    S#{conflict := C#{chunk := Index, can_choose := CanChoose, jumps => Jumps}}.

held_notice([]) ->
    set(wb_note_hold,{show,false}), set(wb_held_note,{label,<<>>});
held_notice([#{id := Id,note := T,flag := Flag}|_]=Holds) ->
    Advice = case Flag of none -> <<>>; _ -> Flag end,
    set(wb_held_note,{label,unicode:characters_to_binary([
        "Earlier draft #",integer_to_binary(Id),"  ·  ",integer_to_binary(length(Holds)),
        " to check after manual edits. ",T," ",Advice])}),
    set(wb_note_hold,{show,true}).

jump_rows() ->
    [{wb_row_a,wb_jump_a,wb_brief_a},{wb_row_b,wb_jump_b,wb_brief_b},
     {wb_row_c,wb_jump_c,wb_brief_c}].

%% Render one small page, even for a draft with hundreds of chunks.
overview(summary,Path,Chunks,Index) ->
    First = ((Index-1) div 3)*3+1,
    lists:foldl(fun
        ({K,{Row,Button,Brief}},Acc) when K =< length(Chunks) ->
            #{id := Id,flag := Flag,auto := Auto} = Block = lists:nth(K,Chunks),
            State = case {Flag,Auto} of
                {F,_} when F =/= none -> "Flagged";
                {_,none} -> "Choose";
                _ -> "Ready"
            end,
            Title = unicode:characters_to_binary([case K =:= Index of true -> "▶ "; false -> "" end,
                                                  "#",integer_to_binary(Id),"  ",State]),
            set(Button,[{label,Title},{enable,K =/= Index}]),
            set(Brief,{label,erm_work_chunk_brief:describe(Path,Block)}),
            set(Row,{show,true}),
            Acc#{Button => K};
        ({_,{Row,_,_}},Acc) -> set(Row,{show,false}), Acc
    end,#{},lists:zip(lists:seq(First,First+2),jump_rows()));
overview(_,_,_,_) -> #{}.

%% A partial, whole-file or suggestion preview never enables one-sided edits.
comparison(summary,_,_,_) ->
    clear_diff(wb_numbered_diff), false;
comparison(Mode,Selected,#{<<"main">> := Main, <<"candidate">> := Candidate},Text) ->
    {Title,Status,Diff,Focused} = case {Mode,Selected} of
        {diff,#{main := Left,candidate := Right}} ->
            {Origin,Quality,Preview} = erm_work_line_diff:chunk_preview(Main,Candidate,Left,Right),
            Caption = case Origin of file -> "File lines"; chunk -> "Chunk lines" end,
            {"Main → candidate   ·   " ++ Caption,Quality,Preview,true};
        {suggestion,#{main := Left,auto := {_,Proposed}}} ->
            {Quality,Preview} = erm_work_line_diff:preview(Left,Proposed),
            {"Main → suggestion   ·   Chunk lines",Quality,Preview,false};
        _ ->
            {Quality,Preview} = erm_work_line_diff:preview(Main,Text),
            {"Main → draft   ·   File lines",Quality,Preview,false}
    end,
    HasSuggestion = case Selected of #{auto := {_,_}} -> true; _ -> false end,
    set(wb_suggestion,[{show,HasSuggestion andalso Mode =/= file_diff},
        {label,case Mode of suggestion -> "Compare sides"; _ -> "See suggestion" end}]),
    set(wb_diff_scope,[{show,Selected =/= none},
        {label,case Mode of file_diff -> "Selected chunk"; _ -> "Whole file" end}]),
    set(wb_diff_title,{label,Title}),
    Displayed = display_diff(wb_numbered_diff,Diff),
    case Displayed of
        true -> ok;
        false -> set(wb_numbered_diff,{label,"Could not display this diff. Open the editor to compare."})
    end,
    set(wb_diff_scroll,{scroll_y,0}),
    Focused andalso Displayed andalso Status =:= complete.

%% The transport receives literal text alongside escaped markup. Read the
%% resulting label back before trusting a comparison on any renderer.
display_diff(Name,Text) ->
    Painted = case erm_work_diff_color:markup(Text) of
        plain -> false;
        Markup -> gtkgs:config(Name,[{label,Text},{markup,Markup}]) =:= ok andalso
                  gtkgs:read(Name,text) =:= Text
    end,
    Painted orelse (gtkgs:config(Name,{label,Text}) =:= ok andalso gtkgs:read(Name,text) =:= Text).

clear_diff(Name) -> set(Name,[{label,<<>>},{markup,<<>>}]).

chunk_reason(none) -> "Both versions need a decision. Show the diff to choose a side for this chunk, or combine them in the editor.";
chunk_reason({clicks,_}) -> "Move the new button handlers into click/2 with their existing guards and actions.";
chunk_reason({panel_clicks,_}) -> "Keep both sets of panel actions in click/2. Check their order and the fallback.";
chunk_reason({fields,_}) -> "Both versions reset different fields. Keep both resets and the original values for the other fields.";
chunk_reason({lines,_}) -> "The edits affect separate lines. Both changes can be kept.";
chunk_reason({exports,_}) -> "Both sides add exports. Keep the original list and add each new entry once.";
chunk_reason({same,_}) -> "Both sides made the same change. Keep one copy.";
chunk_reason({main,_}) -> "Only main changed this chunk. Keep the main version.";
chunk_reason({candidate,_}) -> "Only the candidate changed this chunk. Keep the candidate version.".

find_marker(Text) ->
    case erm_work_git:first_marker(Text) of
        nomatch -> message("No conflict markers found. Check the result before marking it reviewed.");
        {match,[{N,_}]} ->
            Line = scroll_to_marker(Text,N),
            message(["First remaining marker on line ",integer_to_binary(Line+1),"."])
    end.

scroll_to_marker(Text,N) ->
    Line = newlines(binary:part(Text,0,N)),
    case {gtkgs:read(wb_conflict_right,scroll_max), gtkgs:read(wb_conflict_right,viewport_height)} of
        {Max,H} when is_number(Max), is_number(H) ->
            Y = Line * (Max+H) / (newlines(Text)+1) - H/4,
            set(wb_conflict_right,{scroll_y,max(0,Y)});
        _ -> ok
    end,
    Line.

%% Bound temporary match lists even for a newline-heavy source file.
newlines(<<Chunk:16384/binary, Rest/binary>>) -> newlines(Rest) + length(binary:matches(Chunk,<<"\n">>));
newlines(Rest) -> length(binary:matches(Rest,<<"\n">>)).

%% Only the visible page is sent to GTK. Keep newlines and tabs and retain
%% every page. Only numbered patch views get escaped Pango attributes.
show_view(Title, Data, S) ->
    show_view(Title, Data, false, S).

show_view(Title, Data, IsLog, S) ->
    Utf8 = case unicode:characters_to_binary(Data) of
        Bytes when is_binary(Bytes) -> Bytes;
        _ -> <<"[Non-UTF-8 bytes shown as Latin-1]\n", (unicode:characters_to_binary(Data, latin1))/binary>>
    end,
    Text = re:replace(Utf8, <<"[\\x00-\\x08\\x0b-\\x1f\\x7f]">>, <<"?">>, [global, {return, binary}]),
    Pages = list_to_tuple(pages(Text)),
    set(wb_attention, {show, false}),
    set(wb_footer, {show, false}),
    set(wb_view_bar, {show, true}),
    set(wb_viewer, {show, true}),
    message(Title),
    set(wb_log_bar, {show, IsLog}),
    set(wb_log_query, {text, <<>>}),
    S1 = case IsLog of
        true -> S#{log_text => Text};
        false -> maps:remove(log_text, S)
    end,
    page(0, S1#{viewer := {Title, Pages, 1}}).

pages(Text) when byte_size(Text) =< 131072 -> [Text];
pages(Text) ->
    <<Chunk:131072/binary, _/binary>> = Text,
    Len = case unicode:characters_to_binary(Chunk) of
        {incomplete, Good, _} -> byte_size(Good);
        _ -> byte_size(Chunk)
    end,
    <<Page:Len/binary, Rest/binary>> = Text,
    [Page | pages(Rest)].

page(Delta, #{viewer := {_, Pages, Index}} = S) ->
    display_page(min(tuple_size(Pages), max(1, Index + Delta)), top, S);
page(_, S) -> S.

display_page(I, Range, #{viewer := {Title, Pages, _}} = S) ->
    Count = tuple_size(Pages),
    set(wb_view_title, {label, <<Title/binary, "    ", (integer_to_binary(I))/binary,
                                "/", (integer_to_binary(Count))/binary>>}),
    set(wb_previous, [{show, Count > 1}, {enable, I > 1}]),
    set(wb_next, [{show, Count > 1}, {enable, I < Count}]),
    set(wb_log_result, {label, <<>>}),
    Page = element(I,Pages),
    Color = case Title of
        <<"Candidate ",_/binary>> -> display_diff(wb_patch_color,Page);
        <<"Merged preview ",_/binary>> -> display_diff(wb_patch_color,Page);
        _ -> clear_diff(wb_patch_color), false
    end,
    set(wb_diff,{show,not Color}),
    set(wb_patch_color,{show,Color}),
    case Range of
        top ->
            set(wb_diff,{text,Page}),
            set(wb_viewer, {scroll_y, 0});
        {Visible, Start, End} ->
            set(wb_diff, [{text, Visible}, {reveal_start, Start}, {reveal_end, End}])
    end,
    maps:remove(log_match, S#{viewer := {Title, Pages, I}}).

find_log(#{log_text := Text, viewer := {_, Pages, _}} = S) ->
    Query = input(wb_log_query),
    From = case maps:get(log_match, S, none) of
        {Query, Next} -> Next;
        _ -> 0
    end,
    case Query of
        <<>> ->
            set(wb_log_result, {label, "Enter text"}),
            set(wb_log_query, {setfocus, true}),
            maps:remove(log_match, S);
        _ ->
            Match = case binary:match(Text, Query, [{scope, {From, byte_size(Text) - From}}]) of
                nomatch when From > 0 -> binary:match(Text, Query);
                Result -> Result
            end,
            case Match of
                nomatch ->
                    set(wb_log_result, {label, "No match"}),
                    maps:remove(log_match, S);
                {Pos, Len} ->
                    {I, Offset} = log_page(Pages, 1, Pos),
                    Page = element(I, Pages),
                    %% Include the rest of a match split by the page boundary.
                    Size = max(byte_size(Page), Offset + Len),
                    Visible = binary:part(Text, Pos - Offset, Size),
                    Start = char_count(binary:part(Page, 0, Offset)),
                    S1 = display_page(I, {Visible, Start, Start + char_count(Query)}, S),
                    set(wb_log_result, {label, case Pos < From of true -> "Wrapped"; false -> "Found" end}),
                    S1#{log_match => {Query, Pos + Len}}
            end
    end.

log_page(Pages, I, Pos) ->
    Size = byte_size(element(I, Pages)),
    case Pos < Size of
        true -> {I, Pos};
        false -> log_page(Pages, I + 1, Pos - Size)
    end.

%% GtkTextIter offsets count Unicode code points, not UTF-8 bytes.
char_count(Text) -> length(unicode:characters_to_list(Text)).

close_view(#{viewer := none} = S) -> S;
close_view(S) ->
    set(wb_log_bar, {show, false}),
    set(wb_log_query, {text, <<>>}),
    set(wb_diff, {text, <<>>}),
    clear_diff(wb_patch_color),
    set(wb_viewer, {show, false}),
    set(wb_view_bar, {show, false}),
    set(wb_attention, {show, true}),
    set(wb_footer, {show, true}),
    maps:without([log_text, log_match], S#{viewer := none}).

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

open_support(#{support := {opening, _}} = S) -> S;
open_support(#{support := {Pid, _}} = S) ->
    case is_process_alive(Pid) of
        true -> Pid ! {support_focus, self()}, support_update(S);
        false -> open_support(maps:without([support, support_context], S))
    end;
open_support(S) ->
    Owner = self(),
    {_, Mon} = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Result = try erm_chat:open_support(Owner) of
            {ok, Pid} -> {support_started, Pid};
            _ -> unavailable
        catch _:_ -> unavailable end,
        exit(Result)
    end),
    S#{support => {opening, Mon}}.

%% Reuse the already validated Workbench observation. Do no disk or network
%% work here. Only a changed, allow-listed view crosses into the chat window.
support_tick(#{support := {_, Mon}} = S) ->
    erlang:send_after(1000, self(), {support_tick, Mon}),
    support_update(S).

support_update(#{support := {Pid, _}} = S) ->
    Context = erm_work_support:context(S),
    case maps:get(support_context, S, undefined) of
        Context -> S;
        _ ->
            Pid ! {support_context, self(), Context},
            S#{support_context => Context}
    end.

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
    rows([], maps:remove(ecai, S)).

rows(Rows, S) ->
    S1 = render_cards(Rows, S),
    case Rows of
        [] ->
            set(wb_item_title, [{label, "Work item details"}, {tooltip, ""}]),
            set(wb_detail, {label, "Select a work item to see its scope and worktree."}),
            set(wb_copy, {enable, false}),
            set(wb_copy_prompt, {show, false}),
            set(wb_copy_extra, {show, false}),
            set(wb_copy_command, {enable, false}),
            set(wb_status, {label, "Next step"}),
            set(wb_hint, {label, "Select a work item for guidance."}),
            set(wb_command, {label, <<>>}),
            buttons(close_view(S1#{path := undefined, command := <<>>, extra := <<>>, prompt := undefined,
                                   selected := undefined, item := undefined, reviewed := undefined,
                                   previewed := undefined, confirm := none}));
        [_ | _] ->
            I = index_of(maps:get(selected, S1), [maps:get(<<"id">>, R) || R <- Rows], 0),
            select(lists:nth(I + 1, Rows), S1)
    end.

render_cards(Rows, #{rows := Rows} = S) -> S;
render_cards(Rows, #{cards := Old} = S) ->
    maps:foreach(fun(_, #{root := Root, actions := Actions}) ->
        ok = gtkgs:destroy(Actions),
        ok = gtkgs:destroy(Root)
    end, Old),
    Cards = maps:from_list([{maps:get(<<"id">>, Item), card(Item)} || Item <- Rows]),
    S#{rows := Rows, cards := Cards}.

card(#{<<"id">> := Id} = Item) ->
    Root = widget(frame, undefined, wb_rows, [{orient, vertical}, {spacing, 4},
                                              {hexpand, true}, {class, "wb_card"}]),
    Header = row(Root),
    Title = label(Header, undefined, row_label(Item), "wb_row_title"),
    Select = item_button(Header, Id, wb_select, "Details", "Show actions, guidance and paths"),
    set(Select, {accessible_label, <<"Details for ", (row_label(Item))/binary>>}),
    Verbs = maps:get(<<"actions">>, Item, []),
    Steps = [{Name, Text, Tip} || {Name, Verb, Text, Tip} <- actions(), lists:member(Verb, Verbs)],
    Buttons = case codex_item(Item) andalso maps:get(<<"merge_status">>, Item, unknown) =:= <<"unmerged">> of
        true ->
            Chat = case maps:get(<<"state">>, Item) of
                <<"exported">> -> "Open in ERM Chat";
                _ -> "Resume Codex chat"
            end,
            [{wb_codex, Chat, "Open this thread without sending a request"} | Steps];
        false -> Steps
    end,
    %% Leave the queue stationary on selection. Each group keeps the item's
    %% original refs so a queued event cannot target a different worktree.
    Group = widget(frame, undefined, wb_action_host,
                   [{orient, vertical}, {hexpand, true}, {show, false}]),
    item_buttons(Group, Id, Buttons, #{root => Root, actions => Group, item => Item,
                                       title => Title, wb_select => Select}).

item_buttons(_, _, [], Card) -> Card;
item_buttons(Root, Id, Buttons, Card) ->
    %% Use balanced rows when the inspector is wide enough. GTK wraps
    %% sooner when a translated label or a larger font needs more room.
    Columns = case length(Buttons) of
        N when N > 6, N =< 12 -> (N + 1) div 2;
        _ -> 6
    end,
    Line = widget(flow, undefined, Root, [{spacing, 4}, {min_children, 1},
                                          {max_children, Columns}, {hexpand, true}]),
    lists:foldl(fun({Name, Text, Tip}, Acc) ->
        Ref = item_button(Line, Id, Name, Text, Tip),
        %% A resolved merge is also gated on reviewing the exact preview.
        case Name =:= wb_merge andalso is_map(maps:get(<<"resolution">>, maps:get(item, Acc), null)) of
            true -> set(Ref, {show, false});
            false -> ok
        end,
        Acc#{Name => Ref}
    end, Card, Buttons).

item_button(Parent, Id, Name, Text, Tip) ->
    Style = case Name of
        wb_select -> [{min_width, 82}];
        wb_codex -> [{class, "wb_primary"}];
        _ -> primary(Name)
    end,
    button(Parent, undefined, item_icon(Name) ++ Text,
           [{data, {work_item, Id, Name}}, {tooltip, Tip},
            {accessible_label, Text}, {show, Name =/= wb_accept} | Style]).

%% Keep decorative symbols out of the action registry and accessible names.
item_icon(wb_export) -> "↑  ";
item_icon(wb_prepare) -> "↓  ";
item_icon(wb_review) -> "±  ";
item_icon(wb_preview) -> "⊕  ";
item_icon(wb_log) -> "≡  ";
item_icon(wb_report) -> "✎  ";
item_icon(wb_abort_checks) -> "■  ";
item_icon(wb_verify) -> "▶  ";
item_icon(wb_retry) -> "↻  ";
item_icon(wb_repair) -> "⚒  ";
item_icon(wb_accept) -> "✓  ";
item_icon(wb_queue) -> "＋  ";
item_icon(wb_merge) -> "↳  ";
item_icon(wb_followup) -> "→  ";
item_icon(wb_recover) -> "↺  ";
item_icon(wb_learned) -> "✓  ";
item_icon(wb_history) -> "◷  ";
item_icon(_) -> "".

status_icon(<<"Merged", _/binary>>) -> <<"✓"/utf8>>;
status_icon(<<"EUnit passed">>) -> <<"✓"/utf8>>;
status_icon(<<"Accepted on work branch">>) -> <<"✓"/utf8>>;
status_icon(<<"Awaiting patch">>) -> <<"◷"/utf8>>;
status_icon(<<"Checkout needs attention">>) -> <<"⚠"/utf8>>;
status_icon(<<"Patch needs repair">>) -> <<"⚠"/utf8>>;
status_icon(<<"Snapshot missing">>) -> <<"⚠"/utf8>>;
status_icon(<<"Verification failed", _/binary>>) -> <<"⚠"/utf8>>;
status_icon(<<"Merge blocked", _/binary>>) -> <<"⚠"/utf8>>;
status_icon(<<"Merge verification failed", _/binary>>) -> <<"⚠"/utf8>>;
status_icon(<<"Recovery", _/binary>>) -> <<"⚠"/utf8>>;
status_icon(<<"Verification aborted", _/binary>>) -> <<"■"/utf8>>;
status_icon(<<"Verifying", _/binary>>) -> <<"◷"/utf8>>;
status_icon(<<"Queued", _/binary>>) -> <<"◷"/utf8>>;
status_icon(<<"Merge in progress">>) -> <<"◷"/utf8>>;
status_icon(_) -> <<"◆"/utf8>>.

row_label(#{<<"title">> := T, <<"status_label">> := Status}) ->
    <<(status_icon(Status))/binary, "  ", (line(T))/binary, "  ·  "/utf8, (line(Status))/binary>>;
row_label(#{<<"title">> := Title, <<"state">> := State}) when is_binary(Title), is_binary(State) ->
    Label = binary:replace(line(State), <<"_">>, <<" ">>, [global]),
    row_label(#{<<"title">> => Title, <<"status_label">> => Label});
row_label(_) -> <<"Unavailable item">>.

select(#{<<"scope">> := Scope, <<"path">> := Path} = Row, S) when is_binary(Path), is_binary(Scope) ->
    S1 = case maps:get(item, S) of
        Row -> S;
        Old when is_map(Old), is_map(map_get(<<"resolution">>, Row)) ->
            %% Keep both reviews across accept and queue only for this exact preview.
            Closed = close_view(S#{confirm := none}),
            case review_key(Old) =:= review_key(Row) of
                true -> Closed;
                false -> Closed#{reviewed := undefined, previewed := undefined}
            end;
        _ -> close_view(S#{confirm := none, reviewed := undefined, previewed := undefined})
    end,
    Hint = line(maps:get(<<"hint">>, Row, <<>>)),
    Extra = line(maps:get(<<"detail">>, Row, <<>>)),
    Cmd = maps:get(<<"command">>, Row, <<>>),
    Detail = case Extra =:= <<>> orelse Extra =:= Path of
        true -> Hint;
        false -> <<Hint/binary, "\n", Extra/binary>>
    end,
    Status = maps:get(<<"status_label">>, Row, maps:get(<<"state">>, Row)),
    Title = line(maps:get(<<"title">>, Row, <<"Work item details">>)),
    set(wb_item_title, [{label, string:slice(Title, 0, 140)}, {tooltip, Title}]),
    set(wb_status, [{label, <<"Next step  ·  "/utf8, (line(Status))/binary>>}, {tooltip, Hint}]),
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
    set(wb_hint, [{label, string:slice(Detail, 0, 420)}, {tooltip, Detail}]),
    set(wb_command, {label, line(Cmd)}),
    set(wb_copy_command, {enable, Cmd =/= <<>>}),
    buttons(S1#{path := Path, selected := maps:get(<<"id">>, Row), command := Cmd, extra := Extra,
                item := Row, prompt := Prompt});
select(_, S) ->
    set(wb_item_title, [{label, "Unavailable item"}, {tooltip, ""}]),
    set(wb_detail, {label, "No worktree recorded."}),
    set(wb_copy, {enable, false}),
    set(wb_copy_prompt, {show, false}),
    set(wb_copy_extra, {show, false}),
    set(wb_copy_command, {enable, false}),
    set(wb_command, {label, <<>>}),
    set(wb_status, {label, "Unavailable item"}),
    set(wb_hint, {label, "No guidance available."}),
    buttons(close_view(S#{path := undefined, prompt := undefined, command := <<>>, extra := <<>>,
                          selected := undefined, reviewed := undefined, previewed := undefined,
                          item := undefined, confirm := none})).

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
    set(wb_workflow, {enable, On}),
    [set(N, {enable, On}) || N <- [wb_repo, wb_trust, wb_recent, wb_refresh, wb_query, wb_rows, wb_action_host,
                                  wb_scope, wb_new, wb_session, wb_find, wb_start_worker, wb_stop_worker, wb_retry_eligible, wb_merge_ready, wb_release,
                                  wb_pool_apply, wb_pool_workers, wb_pool_schedulers, wb_pool_mode, wb_pool_strategy, wb_pool_timeout,
                                  wb_confirm, wb_cancel]].
input(N) -> case gtkgs:read(N, text) of B when is_binary(B) -> B; _ -> <<>> end.
message(T) ->
    Text = line(unicode:characters_to_binary(T)),
    set(wb_note, [{label, string:slice(Text, 0, 220)}, {tooltip, Text}]).
set(N, Options) -> ok = gtkgs:config(N, Options).

%% Reorient the two pairs in place. Only the lower pair takes spare height.
%% GTK reports logical pixels. Cache ERM's additional font scale on open.
layout_scale() -> max(100, maps:get(scale, erm_theme:settings())).

adapt_layout(W, #{layout := Current, layout_scale := Scale} = S) when is_integer(W), W > 1 ->
    if
        Current =:= vertical, W * 100 >= ?SPLIT_WIDTH * Scale -> orient_pairs(horizontal, S);
        Current =:= horizontal, W * 100 =< ?STACK_WIDTH * Scale -> orient_pairs(vertical, S);
        true -> S
    end;
adapt_layout(_, S) -> S.

%% Free the viewport for work on a small screen once a checkout has rows.
%% Keep setup available for onboarding, and respect an explicit choice.
adapt_setup(#{setup_mode := manual} = S) -> S;
adapt_setup(#{target := undefined} = S) -> setup_visible(true, S);
adapt_setup(#{rows := []} = S) -> setup_visible(true, S);
adapt_setup(#{layout := vertical} = S) -> setup_visible(false, S);
adapt_setup(#{layout_scale := Scale} = S) ->
    case gtkgs:read(wb_window, allocated_height) of
        H when is_integer(H), H > 1, H * 100 < 850 * Scale -> setup_visible(false, S);
        H when is_integer(H), H * 100 >= 900 * Scale -> setup_visible(true, S);
        _ -> S
    end.

setup_visible(Show, S) ->
    case maps:get(setup_visible, S, true) of
        Show -> S;
        _ ->
            set(wb_controls, {show, Show}),
            Label = case Show of true -> "Hide setup"; false -> "Show setup" end,
            set(wb_toggle_setup, {label, Label}),
            set(wb_browser, {scroll_y, 0}),
            S#{setup_visible => Show}
    end.

orient_pairs(Direction, S) ->
    Gap = case Direction of horizontal -> 20; vertical -> 8 end,
    Options = [{orient, Direction}, {homogeneous, Direction =:= horizontal}, {spacing, Gap}],
    set(wb_controls, Options),
    set(wb_workspace, Options),
    S#{layout := Direction}.

pair(Parent, Name, First, Second, Grow) ->
    Pair = widget(frame, Name, Parent, [{orient, vertical}, {homogeneous, false}, {show, true},
                                       {spacing, 8}, {hexpand, true}, {vexpand, Grow}]),
    Options = [{orient, vertical}, {spacing, 6}, {hexpand, true}, {vexpand, Grow}],
    {widget(frame, First, Pair, Options), widget(frame, Second, Pair, Options)}.

flow(Parent) ->
    widget(flow, undefined, Parent, [{spacing, 4}, {min_children, 1},
                                     {max_children, 6}, {hexpand, true}]).

build(Repo) ->
    W = widget(window, wb_window, gtkgs:server(), [
        {title, "ECAI Workbench"}, {width, 1160}, {height, 840}, {min_width, 760}, {min_height, 560},
        {class, "erm_workbench"}, {wm_class, "erm_workbench"}, {wm_instance, "erm_workbench"}]),
    Body = widget(frame, undefined, W, [{orient, vertical}, {margin, 14}, {spacing, 6}, {expand, true}]),
    Header = row(Body),
    pilot_controls(Body),
    widget(label, undefined, Header, [{label, "Workbench"}, {class, "wb_title"}]),
    button(Header, wb_support, "ECAI support", [
        {tooltip, "Get help with Workbench, verification and ECAI learning"}]),
    label(Header, wb_note, "Loading trusted repositories…", "wb_note"),
    erm_work_feedback_ui:build(Header, Body),
    button(Header, wb_workflow, "Workflow", [{tooltip, "Switch between cards and the workflow overview"}]),
    Defaults = row(Body),
    label(Defaults, undefined, "New Codex chats", "wb_note"),
    button(Defaults, wb_provider, "", [{tooltip, "Cycle configured Codex providers for new chats"}]),
    button(Defaults, wb_model, "", [{tooltip, "Cycle models for new chats. Saved threads keep their settings"}]),
    widget(frame, wb_flow_host, Body, [{orient, vertical}, {expand, true}, {show, false}]),
    %% Give cancellation and progress their own row; a long title/status
    %% cannot push the cancel button outside the workbench viewport.
    Operation = row(Body),
    button(Operation, wb_merge_ready, "Merge ready", [{enable,false},
        {tooltip,"Review all approved queued items in this checkout, including hidden results. Confirm once to test and merge."}]),
    button(Operation, wb_abort, "Abort operation", [{show, false},
        {tooltip, "Stop the current operation at a safe point. Completed Git changes are kept."}]),
    widget(label, wb_merge_progress, Operation, [{label, ""}, {class, "wb_note"},
        {show, false}, {wrap, true}, {hexpand, true}, {max_width_chars, 112}]),
    Browser = widget(scrolled, wb_browser, Body, [{orient, vertical}, {spacing, 10},
        {expand, true}, {show, true}, {hscroll, automatic}, {vscroll, automatic}]),
    {Repository, Services} = pair(Browser, wb_controls, wb_checkout, wb_automation, false),
    {Queue, Inspector} = pair(Browser, wb_workspace, wb_queue_pane, wb_inspector, true),
    checkout_controls(Repository, Repo),
    worker_controls(Services),
    work_queue(Queue),
    item_details(Inspector),
    conflict_panel(Body),
    Confirmation = widget(frame, wb_confirmation, Body, [{class,"wb_confirmation"},{orient, horizontal}, {spacing, 8}, {show, false}]),
    label(Confirmation, wb_question, "", "wb_note"),
    button(Confirmation, wb_cancel, "Cancel", [{show, false}]),
    button(Confirmation, wb_confirm, "Confirm merge", [{show, false}, {class, "wb_primary"}]),
    W.

%% This editor stays usable during foreground checks. It never changes
%% the work item selection, the review, the checkout or the active operation.
pilot_controls(Body) ->
    Bar = row(Body),
    button(Bar, wb_pilot_toggle, "Prompt queue", [{enable,false},
        {tooltip,"Stage work in observer mode. Enabled automation can send new prompts to Codex."}]),
    label(Bar, wb_pilot_summary, "Open a trusted checkout to queue prompts.", "wb_note"),
    Panel = widget(frame, wb_pilot_panel, Body, [{orient,horizontal},{spacing,12},
        {homogeneous,true},{hexpand,true},{show,false},{class,"wb_group"}]),
    Draft = widget(frame, undefined, Panel, [{orient,vertical},{spacing,4},{hexpand,true}]),
    Top = row(Draft),
    entry(Top, wb_pilot_scope, "Application scope", [{text,"apps/erm"},{width_chars,12}]),
    button(Top, wb_pilot_queue, "Queue prompt", [{class,"wb_primary"},{enable,false},
        {tooltip,"Save to the persistent queue using this checkout’s current automation policy."}]),
    Box = widget(scrolled, undefined, Draft, [{min_height,80},{hexpand,true},{vscroll,automatic}]),
    widget(editor, wb_pilot_prompt, Box, [{expand,true},{editable,true},{wrap,true},
        {accessible_label,"New prompt for this checkout"}]),
    Plan = widget(frame, undefined, Panel, [{orient,vertical},{spacing,4},{hexpand,true}]),
    Head = row(Plan),
    label(Head, wb_pilot_note, "Queued work", "wb_section"),
    button(Head, wb_pilot_reload, "Refresh plan", [{tooltip,"Inspect proposed actions without running them"}]),
    List = widget(scrolled, undefined, Plan, [{min_height,80},{hexpand,true},{vscroll,automatic}]),
    widget(editor, wb_pilot_plan, List, [{expand,true},{editable,false},{wrap,true},
        {accessible_label,"Prompt queue and proposed actions"}]).

%% A draft and its submission token belong to a single checkout. An old
%% worker may finish saving there, but cannot clear a newer editor.
pilot_bind(Repo, #{target := Old}=S, New) ->
    Drafts = maps:get(pilot_drafts,S,#{}),
    All = case is_binary(Old) of
        true -> Drafts#{Old => {input(wb_pilot_prompt),input(wb_pilot_scope)}};
        false -> Drafts
    end,
    {Text,Scope} = maps:get(Repo,All,{<<>>,<<"apps/erm">>}),
    set(wb_pilot_prompt,{text,Text}),
    set(wb_pilot_scope,{text,Scope}),
    set(wb_pilot_plan,{text,<<>>}),
    set(wb_pilot_note,{label,"Queued work"}),
    set(wb_pilot_panel,{show,false}),
    set(wb_pilot_toggle,[{enable,is_binary(Repo)},{label,"Prompt queue"}]),
    set(wb_pilot_summary,{label,case is_binary(Repo) of
        false -> "Open a trusted checkout to queue prompts.";
        true -> "View saved prompts and the current automation policy."
    end}),
    maps:without([pilot_stamp,pilot_job,pilot_mode,pilot_summary,pilot_timer],
                 New#{pilot_open => false,pilot_drafts => maps:remove(Repo,All)}).

pilot_toggle(#{pilot_open := true}=S) ->
    set(wb_pilot_panel,{show,false}),
    set(wb_pilot_toggle,{label,"Prompt queue"}),
    maps:remove(pilot_timer,S#{pilot_open := false});
pilot_toggle(#{target := Repo}=S) when is_binary(Repo) ->
    set(wb_pilot_panel,{show,true}),
    set(wb_pilot_toggle,{label,"Hide prompts"}),
    set(wb_pilot_prompt,{setfocus,true}),
    pilot_read(S#{pilot_open => true,pilot_timer => erlang:start_timer(15000,self(),pilot_tick)});
pilot_toggle(S) -> S.

pilot_read(#{pilot_job := _}=S) -> S;
pilot_read(S) -> pilot_read(read,S).
pilot_read(Kind,#{target := Repo}=S) ->
    pilot_task(Kind,fun() -> pilot_plan(erm_work_pilot:status(Repo)) end,S).

pilot_submit(#{target := Repo,pilot_mode := Mode}=S) ->
    Text = input(wb_pilot_prompt),
    Scope = string:trim(input(wb_pilot_scope)),
    case {input(wb_repo) =:= Repo andalso saved(Repo,S), string:trim(Text), Scope} of
        {false,_,_} -> set(wb_pilot_note,{label,"Open this checkout again."}), S;
        {_,<<>>,_} -> set(wb_pilot_note,{label,"Describe the work first."}), S;
        {_,_,<<>>} -> set(wb_pilot_note,{label,"Set an application scope."}), S;
        _ ->
            set(wb_pilot_note,{label,"Saving prompt…"}),
            pilot_task({save,Text,Scope},fun() ->
                erm_work_pilot:enqueue(Repo,Text,Scope,erm_work_os:key(),Mode)
            end,S)
    end.

pilot_task(Kind,Fun,S) ->
    %% A background status read must never swallow a submission. A save can
    %% supersede the read and its completion will perform the next refresh.
    Active = case Kind of
        tick -> S;
        _ ->
            set(wb_pilot_queue,{enable,false}),
            set(wb_pilot_reload,{enable,false}),
            maps:remove(pilot_stamp,S)
    end,
    {_,Ref} = spawn_monitor(fun() ->
        process_flag(sensitive,true),
        Result = try {pilot_result,Fun()}
                 catch throw:{work_error,Why} -> {pilot_error,erm_work_info:display(Why,160)};
                       _:_ -> pilot_error
                 end,
        exit(Result)
    end),
    Active#{pilot_job => {Ref,Kind}}.

pilot_done({save,Text,Scope},{pilot_result,#{<<"id">> := Id}},S) ->
    case {input(wb_pilot_prompt),string:trim(input(wb_pilot_scope))} of
        {Text,Scope} -> set(wb_pilot_prompt,{text,<<>>});
        _ -> ok
    end,
    set(wb_pilot_note,[{label,<<"Saved  ",(string:slice(Id,0,10))/binary>>},{tooltip,Id}]),
    pilot_read(S);
pilot_done(tick,{pilot_result,Known},#{pilot_summary := Known,pilot_stamp := _}=S) -> S;
pilot_done(Kind,{pilot_result,{Mode,Summary,Plan}=View},S) when Kind =:= read; Kind =:= tick ->
    set(wb_pilot_summary,{label,Summary}),
    set(wb_pilot_plan,{text,Plan}),
    set(wb_pilot_reload,{enable,true}),
    %% Refreshing unrelated jobs must not invalidate a queued click.
    Stamp = case S of
        #{pilot_mode := Mode,pilot_stamp := Current} -> Current;
        _ -> make_ref()
    end,
    set(wb_pilot_queue,[{enable,true},{data,Stamp}]),
    S#{pilot_stamp => Stamp,pilot_mode => Mode,pilot_summary => View};
pilot_done(Kind,Error,S) ->
    Reason = case Error of
        {pilot_error,Why} -> Why;
        _ -> <<"Check the queue before retrying.">>
    end,
    set(wb_pilot_note,[{label,string:slice(Reason,0,66)},{tooltip,Reason}]),
    set(wb_pilot_reload,{enable,true}),
    case Kind of
        {save,_,_} -> pilot_read(S);
        _ ->
            set(wb_pilot_queue,{enable,false}),
            set(wb_pilot_summary,{label,"Queue unavailable. Refresh the plan."}),
            maps:remove(pilot_stamp,S)
    end.

pilot_plan(#{<<"mode">> := Mode,<<"jobs">> := Jobs}) ->
    {Held,Other} = lists:partition(fun(J) -> maps:get(<<"action">>,J) =:= <<"hold">> end,Jobs),
    Count = integer_to_binary(length(Jobs)),
    Holds = integer_to_binary(length(Held)),
    Hint = case Mode of
        <<"observer">> -> "Stage only. No automatic actions.";
        <<"assisted">> -> "Create local sessions only.";
        <<"automatic">> -> "Codex may run. Review before merging.";
        <<"autonomous">> -> "Codex and eligible local merges enabled."
    end,
    Summary = unicode:characters_to_binary([Mode,"    ·    ",Count," saved    ·    ",Holds,
                                            " need attention    ·    ",Hint]),
    Plan = case Jobs of
        [] -> <<"No saved prompts.">>;
        _ -> unicode:characters_to_binary(lists:join("\n\n",[pilot_row(J) || J <- Held ++ Other]))
    end,
    {Mode,Summary,Plan}.

pilot_row(#{<<"id">> := Id,<<"title">> := Title,<<"scope">> := Scope,<<"action">> := Action}=Job) ->
    Item = case maps:get(<<"item">>,Job,null) of
        null -> [];
        I -> ["    ·    item ",string:slice(I,0,10)]
    end,
    Why = case maps:get(<<"reason">>,Job,<<>>) of
        <<>> -> [];
        Reason -> ["\n",erm_work_info:display(Reason,300)]
    end,
    [Action,"    ·    ",Scope,"    ·    ",string:slice(Id,0,10),Item,"\n",
     erm_work_info:display(Title,140),Why].

show_selection(Choice) ->
    {Provider, Model} = erm_codex_models:labels(Choice),
    {Providers, Models} = erm_codex_models:choices(Choice),
    set(wb_provider, [{label, Provider}, {enable, length(Providers) > 1}]),
    set(wb_model, [{label, Model}, {enable, length(Models) > 1}]).

checkout_controls(Repository, Repo) ->
    label(Repository, undefined, "Trusted repositories", "wb_section"),
    widget(listbox, wb_recent, Repository, [{items, []}, {min_height, 68}, {show, false},
                                      {accessible_label, "Trusted repositories"}]),
    RepoRow = row(Repository),
    entry(RepoRow, wb_repo, "Absolute path to your trusted repository", [{text, Repo}, {change_events, true}]),
    button(RepoRow, wb_trust, "Trust & open", [{tooltip, "Remember this trusted Git checkout on this computer"}]),
    button(RepoRow, wb_refresh, "↻ Refresh", []),
    button(RepoRow, wb_forget, "Forget", [{enable, false}, {tooltip, "Remove the saved path and preserve all work"}]),
    Search = row(Repository),
    entry(Search, wb_query, "Describe your work. Press Enter to find it.", []),
    button(Search, wb_find, "⌕ Find", []),
    widget(label, undefined, Search, [{label, "Scope"}]),
    entry(Search, wb_scope, "Application scope (comma-separated)", [{text, "apps/erm"}, {hexpand, false}, {width_chars, 12}]),
    Actions = row(Repository),
    button(Actions, wb_session, "New ChatGPT session", [{class, "wb_primary"},
        {tooltip, "Prepare a private snapshot for Codex or ChatGPT. No files are sent."}]),
    button(Actions, wb_new, "Create worktree", [{tooltip, "Create a local branch and worktree"}]),
    label(Repository, wb_watch_note, "Open a trusted checkout to match downloads", "wb_note").

worker_controls(Services) ->
    label(Services, undefined, "Worker and verification", "wb_section"),
    Workers = row(Services),
    button(Workers, wb_start_worker, "Start worker", [{show, false},
        {tooltip, "Enable automatic intake and verification for this repository on the ERM node"}]),
    button(Workers, wb_stop_worker, "Stop worker", [{show, false},
        {tooltip, "Disable automatic intake for this repository until restarted. Use Abort checks to stop the active job."}]),
    button(Workers, wb_retry_eligible, "Retry eligible", [{enable,false},
        {tooltip,"Queue stale unaccepted candidates against current main without rewriting branches"}]),
    button(Workers, wb_watch, "Pause updates", [
        {tooltip, "Pause new scans in this window. A running check can finish."}]),
    ReleaseRow = row(Services),
    label(ReleaseRow, wb_release_status, "Refresh a trusted checkout to view release status.", "wb_note"),
    button(ReleaseRow, wb_release, "Release", [{class,"wb_primary"},{enable,false},
        {tooltip,"Run clean full umbrella regression; create a local verified tag and receipt only"}]),
    PoolBox = widget(frame, wb_pool, Services, [{class,"wb_group"},{orient, vertical},{spacing, 4},{show, false}]),
    PoolFields = flow(PoolBox),
    Pool = row(PoolFields),
    widget(label, undefined, Pool, [{label, "Verifiers"}]),
    entry(Pool, wb_pool_workers, "Maximum concurrent verifiers (1–16)",
          [{text,"1"},{hexpand,false},{width_chars,4}]),
    Schedulers = row(PoolFields),
    widget(label, undefined, Schedulers, [{label, "Schedulers/job"}]),
    entry(Schedulers, wb_pool_schedulers, "BEAM schedulers per job (1–32)",
          [{text,"4"},{hexpand,false},{width_chars,4}]),
    Timeout = row(PoolFields),
    widget(label, undefined, Timeout, [{label, "Ledger wait (ms)"}]),
    entry(Timeout, wb_pool_timeout, "Maximum wait for ledger lock (100–300000 ms)",
          [{text,"30000"},{hexpand,false},{width_chars,7}]),
    Policies = flow(PoolBox),
    Policy = row(Policies),
    widget(label, undefined, Policy, [{label, "Failure handling"}]),
    button(Policy, wb_pool_mode, "Fail fast", [{enable,false},{tooltip,
        "Click to switch between Fail fast and Collect all failures; then Apply. Applies to new verification attempts."}]),
    Order = row(Policies),
    widget(label, undefined, Order, [{label, "Verification order"}]),
    button(Order, wb_pool_strategy, "Candidate first", [{enable,false},{tooltip,
        "Merge first checks the reconciled preview directly if main advanced; candidate first checks the original first. Apply saves the selection."}]),
    button(Policies, wb_pool_apply, "Apply", [{enable,false},{tooltip,"Persist verifier settings for this trusted repository; no restart required"}]),
    label(PoolBox, wb_pool_note, "Loading verifier settings…", "wb_note").

work_queue(Root) ->
    Heading = row(Root),
    label(Heading, undefined, "Work items", "wb_item_title"),
    button(Heading, wb_toggle_setup, "Hide setup", [{tooltip, "Toggle repository and worker controls"}]),
    List = widget(scrolled, wb_list, Root, [{expand, true}, {min_height, 180},
                                            {hscroll, automatic}, {vscroll, automatic}]),
    widget(frame, wb_rows, List, [{orient, vertical}, {spacing, 4}, {hexpand, true}]).

item_details(Root) ->
    label(Root, wb_item_title, "Work item details", "wb_item_title"),
    widget(frame, wb_action_host, Root, [{orient, vertical}, {hexpand, true}]),
    Details = row(Root),
    label(Details, wb_detail, "Select a work item to see its scope and worktree.", "wb_path"),
    button(Details, wb_copy_prompt, "Copy ChatGPT prompt", [{show, false},
        {tooltip, "Copy instructions that identify this snapshot and its expected reply"}]),
    button(Details, wb_copy, "Copy path", [{enable, false}]),
    Next = row(Root),
    label(Next, wb_status, "Next step", "wb_section"),
    button(Next, wb_copy_extra, "Copy location", [{show, false}]),
    button(Next, wb_copy_command, "Copy command", [{enable, false},
                                                  {tooltip, "Copy to the clipboard without running"}]),
    label(Root, wb_hint, "Select a work item for guidance.", "wb_note"),
    label(Root, wb_command, "", "wb_path"),
    View = widget(frame, wb_view_bar, Root, [{orient, horizontal}, {spacing, 8}, {show, false}]),
    label(View, wb_view_title, "", "wb_section"),
    button(View, wb_previous, "Previous", []),
    button(View, wb_next, "Next", []),
    button(View, wb_close_view, "Close", []),
    LogBar = widget(frame, wb_log_bar, Root, [{orient, horizontal}, {spacing, 8}, {show, false}]),
    button(LogBar, wb_log_top, "Top", []),
    button(LogBar, wb_log_bottom, "Bottom", []),
    entry(LogBar, wb_log_query, "Find in log (case-sensitive)", []),
    button(LogBar, wb_log_find, "Find next", []),
    label(LogBar, wb_log_result, "", "wb_section"),
    Viewer = widget(scrolled, wb_viewer, Root, [{expand, true}, {show, false}, {min_height, 140},
                                                {hscroll, automatic}, {vscroll, automatic}]),
    Content = widget(frame,undefined,Viewer,[{orient,vertical},{expand,true}]),
    diff_label(Content,wb_patch_color,"Numbered changes in the candidate or merged preview"),
    widget(editor, wb_diff, Content, [{expand, true}, {editable, false}, {wrap, false}, {class, "wb_diff"},
                                      {accessible_label, "Work item diff, log or history"}]),
    Footer = widget(frame, wb_footer, Root, [{orient, horizontal}, {spacing, 8}, {hexpand, true}]),
    label(Footer, undefined, "Findings and patch inbox", "wb_section"),
    label(Footer, wb_ecai, "", "wb_ecai"),
    widget(listbox, wb_attention, Root, [{items, []}, {expand, true}, {min_height, 80},
                                        {accessible_label, "Findings and patch inbox"}]).

conflict_panel(Parent) ->
    Panel = widget(frame, wb_conflict_panel, Parent, [{orient, vertical}, {spacing, 8},
                                                      {expand, true}, {show, false}]),
    Banner = group(Panel,undefined),
    label(Banner, wb_conflict_item, "", "wb_section"),
    Nav = row(Banner),
    label(Nav, wb_conflict_path, "", "wb_path"),
    button(Nav, wb_conflict_previous, "Previous file", []),
    button(Nav, wb_conflict_next, "Next file", []),
    button(Nav, wb_next_open, "Next unreviewed", []),
    label(Banner, wb_conflict_reason, "", "wb_note"),
    Controls = row(Panel),
    button(Controls, wb_show_diff, "Show diff", []),
    button(Controls, wb_edit_resolution, "Edit resolution", []),
    button(Controls, wb_undo, "Undo", [{tooltip,"Restore the last change and its review notes"}]),
    label(Controls,wb_decisions,"","wb_section"),
    %% Only the middle scrolls. File navigation and the review bar stay reachable.
    Scroll = widget(scrolled,wb_review_scroll,Panel,[{expand,true},{hscroll,automatic},{vscroll,automatic}]),
    Body = widget(frame,undefined,Scroll,[{orient,vertical},{spacing,6},{expand,true}]),
    Summary = group(Body,wb_summary_panel),
    Overview = widget(frame,wb_overview,Summary,[{orient,vertical},{spacing,4}]),
    label(Overview, wb_change_title, "", "wb_section"),
    label(Overview, wb_change_summary, "", "wb_summary"),
    [begin
        Line = widget(frame,Row,Overview,[{orient,horizontal},{spacing,8},{hexpand,true}]),
        button(Line,Jump,"Open",[{tooltip,"Jump to this chunk"}]),
        label(Line,Brief,"","wb_section")
    end || {Row,Jump,Brief} <- jump_rows()],
    Pager = widget(frame,wb_group_pager,Overview,[{orient,horizontal},{spacing,6}]),
    button(Pager,wb_group_prev,"Previous 3",[]),
    button(Pager,wb_group_next,"Next 3",[]),
    Hold = group(Summary,wb_note_hold),
    label(Hold,wb_held_note,"","wb_note"),
    button(Hold,wb_ack_note,"Acknowledge note",[]),
    label(Summary, wb_chunk_info, "", "wb_note"),
    Actions = widget(frame, wb_chunk_nav, Summary, [{orient,vertical},{spacing,5}]),
    label(Actions,wb_selected_brief,"","wb_selected"),
    label(Actions, wb_chunk_choices, "", "wb_section"),
    Jump = row(Actions),
    button(Jump, wb_chunk_prev, "Previous chunk", []),
    button(Jump, wb_chunk_next, "Skip to next", [{tooltip,"Leave this chunk open and move to the next one"}]),
    button(Jump, wb_next_flag, "Next flagged", [{tooltip,"Cycle through flagged chunks in this file"}]),
    button(Jump, wb_approve_next, "Approve & next", [{class,"wb_primary"},
        {tooltip,"Approve the suggested combination, or review both choices if the edits overlap"}]),
    Notes = row(Actions),
    entry(Notes,wb_review_note,"Optional note for this chunk",[{tooltip,"Local only. Up to 1024 UTF-8 bytes."}]),
    button(Notes,wb_flag_review,"Flag for review",[{tooltip,"Check this chunk locally. Hold for your decision."}]),
    button(Notes,wb_unflag,"Clear flag",[{tooltip,"Allow automatic staging again. Keep the note."}]),
    label(Actions,wb_review_result,"","wb_note"),
    Stage = row(Actions),
    button(Stage, wb_auto_chunk, "Auto-resolve chunk", [{tooltip,"Stage the suggestion in the draft"}]),
    button(Stage, wb_auto_file, "Auto-resolve file", [{tooltip,"Stage independent edits. Skip flagged chunks."}]),
    label(Stage,undefined,"Staged changes need file review.","wb_section"),
    Comparison = widget(frame, wb_diff_panel, Body, [{orient,vertical},{spacing,6},{class,"wb_group"},
                                                     {expand,true},{show,false}]),
    label(Comparison,wb_diff_title,"","wb_section"),
    Compare = row(Comparison),
    button(Compare, wb_diff_scope, "Whole file", []),
    button(Compare, wb_suggestion, "See suggestion", []),
    button(Compare, wb_keep_main, "Approve main", [{tooltip,"Use only main for this chunk and advance"}]),
    button(Compare, wb_use_candidate, "Approve candidate", [{tooltip,"Use only the candidate for this chunk and advance"}]),
    Diff = widget(scrolled,wb_diff_scroll,Comparison,[{expand,true},{min_height,240},
                                                       {hscroll,automatic},{vscroll,automatic}]),
    diff_label(Diff,wb_numbered_diff,"Numbered comparison with additions and removals"),
    Panes = widget(frame, wb_conflict_panes, Body, [{orient, horizontal}, {homogeneous, true}, {show,false},
                                                   {class,"wb_group"},{expand, true}, {spacing, 12}]),
    Left = widget(frame, undefined, Panes, [{orient, vertical}, {spacing, 6}, {expand, true}]),
    Tabs = row(Left),
    button(Tabs, wb_conflict_base, "Base", []),
    button(Tabs, wb_conflict_main, "Main", []),
    button(Tabs, wb_conflict_candidate, "Candidate", []),
    label(Left, wb_conflict_ref, "", "wb_section"),
    conflict_editor(Left, wb_conflict_left, wb_conflict_source, false, "Read-only source"),
    Right = widget(frame, undefined, Panes, [{orient, vertical}, {spacing, 6}, {expand, true}]),
    Tools = row(Right),
    label(Tools, undefined, "Resolution", "wb_section"),
    button(Tools, wb_conflict_find, "Find marker", [{tooltip, "Show the first remaining conflict marker"}]),
    label(Right, wb_conflict_state, "", "wb_section"),
    conflict_editor(Right, wb_conflict_right, wb_resolution, true, "Resolved file"),
    Bar = widget(frame,undefined,Panel,[{orient,horizontal},{spacing,8},{hexpand,true},{class,"wb_group"}]),
    button(Bar, wb_conflict_discard, "Close editor", [{tooltip, "Discard unsaved edits and return to the work item"}]),
    label(Bar, wb_conflict_progress, "", "wb_note"),
    button(Bar, wb_keep_main_file, "Keep main file", [{show,false},{class,"wb_primary"},
        {tooltip,"Keep this exact main file and preserve the remaining candidate changes. Confirm before verification."}]),
    button(Bar, wb_conflict_mark, "Mark reviewed", []),
    button(Bar, wb_conflict_verify, "Verify resolution", [{enable, false}, {class, "wb_primary"}]).

group(Parent, Name) ->
    widget(frame,Name,Parent,[{orient,vertical},{spacing,5},{hexpand,true},{class,"wb_group"}]).

diff_label(Parent,Name,Description) ->
    widget(label,Name,Parent,[{selectable,true},{wrap,false},{align,start},{class,"wb_diff"},
                              {accessible_label,Description}]).

conflict_editor(Parent, Scroll, Name, Editable, Description) ->
    Pane = widget(scrolled, Scroll, Parent, [{min_height,300},{expand, true}, {hscroll, automatic}, {vscroll, automatic}]),
    widget(editor, Name, Pane, [{expand, true}, {editable, Editable}, {wrap, false},
                                {class, "wb_diff"}, {accessible_label, Description}]).

primary(N) ->
    case lists:member(N, [wb_export,wb_prepare,wb_report,wb_conflicts,wb_accept,wb_queue,wb_merge,wb_recover]) of
        true -> [{class, "wb_primary"}];
        false -> []
    end.

widget(T, N, P, Options) -> {gtkgs_ref, _, _} = gtkgs:create(T, N, P, Options).
row(P) -> widget(frame, undefined, P, [{orient, horizontal}, {spacing, 8}, {hexpand, true}]).
entry(P, N, Hint, Options) ->
    widget(entry, N, P, [{placeholder, Hint}, {accessible_label, Hint}, {hexpand, true} | Options]).
button(P, N, Label, Options) ->
    %% GTK renders ordinary child buttons visible by default, whereas the
    %% protocol test backend defaults to hidden. Make the contract explicit
    %% without overriding the conditional action buttons' show=false option.
    Visibility = case proplists:is_defined(show, Options) orelse proplists:is_defined(map, Options) of
        true -> [];
        false -> [{show, true}]
    end,
    widget(button, N, P, [{label, Label} | Visibility ++ Options]).
label(P, N, Label, Class) ->
    widget(label, N, P, [{label, Label}, {class, Class}, {align, fill}, {wrap, true},
                         {hexpand, true}, {max_width_chars, 112}]).

css() -> <<".erm_workbench { background: {{bg}}; color: {{text}}; font-family: {{font}}; }"
".erm_workbench label { color: {{text}}; font-size: {{14px}}; }"
".erm_workbench .wb_item_title { color: {{text}}; font-size: {{16px}}; font-weight: 700; }"
".erm_workbench .wb_row_title { color: {{text}}; font-weight: 500; }"
".erm_workbench .wb_current { box-shadow: inset 4px 0 {{accent}}; }"
".erm_workbench .wb_title { font-size: {{23px}}; font-weight: 700; }"
".erm_workbench .wb_section { color: {{muted}}; font-weight: 600; }"
".erm_workbench .wb_summary { background: {{surface}}; border-radius: 8px; padding: 12px; font-weight: 600; }"
".erm_workbench .wb_note { color: {{accent_text}}; }"
".erm_workbench .wb_path { font-family: monospace; font-size: {{13px}}; }"
".erm_workbench .wb_diff, .erm_workbench .wb_diff text { background: {{input}}; color: {{text}};"
" font-family: monospace; font-size: {{13px}}; padding: 6px; }"
".erm_workbench .wb_card, .erm_workbench .wb_group { background: {{surface}};"
" border: 1px solid {{border}}; padding: 6px 8px; border-radius: 8px; }"
".erm_workbench .wb_confirmation { background: {{tint}}; border: 2px solid {{focus}};"
" padding: 8px 10px; border-radius: 8px; }"
".erm_workbench .wb_selected { background: {{tint}}; border-left: 3px solid {{focus}};"
" font-weight: 600; padding: 6px 8px; }"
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
".erm_workbench button.wb_primary:disabled { background: {{button}}; border-color: {{border}}; }"
".erm_workbench button.wb_primary:disabled label { color: {{text}}; }"
".erm_workbench button:disabled { opacity: 0.5; }">>.
