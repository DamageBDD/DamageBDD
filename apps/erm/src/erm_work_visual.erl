%% Default GTKGS view of the current Workbench result set. No second
%% watcher, independent action implementation or persisted retry intent.
-module(erm_work_visual).
-export([open/1, close/1, event/2, css/0]).

-define(M, erm_work_visual_model).
-define(TICK, 250).
-define(DELAY, 10000).

open(S) ->
    build(),
    set(wb_browser, {show, false}),
    set(wb_flow_host, {show, true}),
    set(wb_workflow, {label, "Cards & setup"}),
    F = #{ref => make_ref(), group => all, query => <<>>, item => undefined,
          rows => [], shown => [], gate => none, stamp => make_ref(), worker => none,
          scale => max(100, maps:get(scale, erm_theme:settings())), axis => horizontal},
    schedule(layout(refresh(maps:get(selected, S), S#{workflow => F}))).

close(#{workflow := #{timer := T}} = S) ->
    erlang:cancel_timer(T),
    set(wb_workflow, {setfocus, true}),
    set(wb_flow_host, {show, false}),
    ok = gtkgs:destroy(wb_flow_page),
    set(wb_browser, {show, true}),
    set(wb_workflow, {label, "Workflow"}),
    case maps:get(target,S) of undefined -> set(wb_repo,{setfocus,true}); _ -> ok end,
    maps:remove(workflow, S).

schedule(#{workflow := #{ref := Ref} = F} = S) ->
    T = erlang:send_after(?TICK, self(), {work_visual, Ref, tick}),
    S#{workflow := F#{timer => T}}.

event({work_visual, Ref, tick}, #{workflow := #{ref := Ref}} = S) ->
    tick(S);
event({work_visual, Ref, {preview, Result}}, #{workflow := #{worker := Ref} = F} = S) ->
    case maps:get(preview, F) of
        {reading, Ref} ->
            case current(S) of
                true -> show_evidence(Result);
                false -> ok
            end,
            S#{workflow := F#{worker := none, preview := done}};
        _ -> S#{workflow := F#{worker := none}}
    end;
event({gtkgs, wb_flow_search, change, _, _}, #{workflow := F} = S) ->
    Query = string:casefold(string:trim(text(gtkgs:read(wb_flow_search, text)))),
    refresh(id(F), S#{workflow := F#{query := Query, gate := none}});
event({gtkgs, wb_flow_list, select, Ref, [N | _]},
      #{workflow := #{list_ref := Ref, shown := Rows} = F} = S)
  when is_integer(N), N >= 0, N < length(Rows) ->
    Item = lists:nth(N+1, Rows),
    case Item =:= maps:get(item,F) of
        true -> S;
        false -> details(Item, S)
    end;
event({gtkgs, Name, click, Stamp, _}, #{workflow := #{stamp := Stamp, item := Item} = F} = S) ->
    case lists:keyfind(Name, 2, groups()) of
        {Group, _, _} -> refresh(id(F), S#{workflow := F#{group := Group, gate := none}});
        false when is_map(Item) -> clicked(Name, Item, S);
        _ -> S
    end;
event(_, S) -> S.

clicked(wb_flow_cancel, _, S) -> cancel(S);
clicked(wb_flow_retry, Item, #{workflow := #{gate := none} = F} = S) ->
    case eligible(S) of
        true ->
            Manual = erm_work_feedback_ui:manual(Item,S),
            Armed = countdown(?DELAY div 1000, stamp(Manual#{workflow := F#{gate := {Item, now_ms()+?DELAY}}})),
            set(wb_flow_cancel, {setfocus,true}),
            Armed;
        false -> cancel(S)
    end;
clicked(Name, Item, S) ->
    case lists:keyfind(Name, 1, shortcuts()) of
        {_, Action, _, Verb} ->
            case current(S) andalso permitted(Verb, Item) of
                true -> {dispatch, Action, Item, close(S)};
                false -> S
            end;
        _ -> S
    end.

%% Expiry can only request the existing, locked, identity-checked retry.
%% A late delivery (e.g. suspend/resume) or any loss of eligibility disarms it.
tick(#{rows := Rows, watching := Watching, target := Target, workflow := F} = S) ->
    S1 = case F of
        #{rows := Rows, watching := Watching, target := Target} -> S;
        _ -> refresh(id(F), S)
    end,
    case gate(layout(S1)) of
        {dispatch, _, _, _} = Action -> Action;
        Next -> schedule(preview(Next))
    end.

gate(#{workflow := #{gate := none}} = S) -> S;
gate(#{workflow := #{gate := {Pinned, End}, item := Item, seconds := Last}} = S) ->
    Remaining = End - now_ms(),
    case Pinned =:= Item andalso eligible(S) andalso Remaining >= -1000 of
        false -> cancel(S);
        true when Remaining =< 0 -> {dispatch, wb_retry, Item, close(S)};
        true when (Remaining+999) div 1000 =:= Last -> S;
        true -> countdown((Remaining+999) div 1000, S)
    end.

countdown(N, #{workflow := F} = S) ->
    set(wb_flow_cancel, [{show,true}, {label, text(["Cancel retry   ·   Queue checks in ",integer_to_list(N),"s"])}]),
    set(wb_flow_retry, {show,false}),
    S#{workflow := F#{seconds => N}}.

cancel(#{workflow := F} = S) ->
    set(wb_flow_cancel, {show,false}),
    set(wb_flow_retry, {show,eligible(S) andalso not erm_work_feedback_ui:pending(maps:get(item,F),S)}),
    stamp(S#{workflow := F#{gate := none}}).

eligible(#{workflow := #{item := Item}, watching := true} = S) ->
    ?M:retryable(Item) andalso current(S);
eligible(_) -> false.

current(#{target := Repo, cards := Cards, job := idle, conflict := none,
          confirm := none, merge_progress := none, repos := Repos,
          workflow := #{item := #{<<"id">> := Id, <<"repository">> := Repo} = Item}})
  when is_binary(Repo) ->
    case maps:find(Id, Cards) of
        {ok, #{item := Item}} ->
            lists:any(fun(R) -> maps:get(<<"path">>,R) =:= Repo andalso
                                maps:get(<<"available">>,R,false) =:= true end, Repos)
                andalso gtkgs:read(wb_repo, text) =:= Repo;
        _ -> false
    end;
current(_) -> false.

id(#{item := #{<<"id">> := Id}}) -> Id;
id(_) -> undefined.

%% Search the current result set locally. Retain the exact selection across
%% status refreshes even if its list position changed.
refresh(Id, #{rows := Rows, watching := Watching, workflow := #{query := Q, group := Group} = F} = S) ->
    Entries = [{?M:group(R), R} || R <- Rows, matches(Q, R)],
    lists:foreach(fun({G, Name, Label}) ->
        Count = length([ok || {K,_} <- Entries, G =:= all orelse K =:= G]),
        Class = case G =:= Group of true -> "vf_selected"; false -> "vf_filter" end,
        set(Name, [{label,text([Label,"   ",integer_to_list(Count)])}, {classes,Class},
                   {enable, Count > 0 orelse G =:= all orelse G =:= Group}])
    end, groups()),
    Visible = [R || {G,R} <- Entries, Group =:= all orelse G =:= Group],
    Selected = case [R || #{<<"id">> := I} = R <- Visible, I =:= Id] of
        [R|_] -> R;
        [] -> case Visible of [R|_] -> R; [] -> undefined end
    end,
    Index = case Selected of
        undefined -> -1;
        _ -> length(lists:takewhile(fun(X) -> X =/= Selected end, Visible))
    end,
    Ref = make_ref(),
    set(wb_flow_list, [{data,Ref}, {items,[row(R) || R <- Visible]}, {selected_index,Index}]),
    Note = case Watching of true -> "Current results"; false -> "Updates paused" end,
    set(wb_flow_count, {label,text([Note,"   ·   ",integer_to_list(length(Visible))])}),
    F1 = F#{list_ref => Ref, rows := Rows, shown := Visible, watching => Watching, target => maps:get(target,S)},
    S1 = S#{workflow := F1},
    case F of
        _ when Selected =:= undefined -> details(undefined,S1);
        %% A different worker completing must not consume a scheduled retry.
        #{item := Selected, gate := {Selected,_}, watching := true} when Watching -> S1;
        #{item := Selected, preview := _} -> cancel(S1);
        _ -> details(Selected, S1)
    end.

matches(<<>>, _) -> true;
matches(Q, R) ->
    lists:any(fun(K) -> binary:match(string:casefold(field(K,R)), Q) =/= nomatch end,
              [<<"title">>,<<"scope">>,<<"status_label">>,<<"id">>,<<"candidate">>]).

row(I) ->
    Icon = case ?M:group(I) of
        attention -> "!"; running -> "▶"; waiting -> "◷"; ready -> "→"; merged -> "✓"; other -> "–"
    end,
    text([Icon,"   ",field(<<"title">>,I),"\n     ",field(<<"status_label">>,I)]).

details(undefined, #{workflow := F} = S) ->
    set(wb_flow_detail, {show,false}),
    Empty = case maps:get(target,S) of
        undefined -> "Choose Cards & setup to open a trusted repository.";
        _ -> "No matches. Clear the filter or use Cards & setup to start new work."
    end,
    set(wb_flow_empty, [{label,Empty},{show,true}]),
    cancel(S#{workflow := F#{item := undefined, preview => done}});
details(Item, #{workflow := F} = S) ->
    set(wb_flow_empty, {show,false}),
    set(wb_flow_detail, {show,true}),
    set(wb_flow_title, {label,field(<<"title">>,Item)}),
    set(wb_flow_meta, {label,meta(Item)}),
    lists:foreach(fun({{Name,Title}, Mark}) ->
        {Symbol,Style} = marker(Mark),
        set(Name, [{label,text([Symbol,"  ",Title])},{classes,"vf_stage "++Style}])
    end, lists:zip(stages(), ?M:stages(Item))),
    set(wb_flow_status, [{label,field(<<"status_label">>,Item)},
        {classes,"vf_status vf_"++atom_to_list(?M:group(Item))}]),
    Hint = case {erm_work_feedback_ui:pending(Item,S), ?M:retryable(Item) andalso
                 permitted(<<"report">>,Item) andalso maps:get(watching,S)} of
        {true,_} -> <<"Cancel the automatic request above to handle this failure manually.">>;
        {_,true} -> <<"Draft a report for Codex, or retry once if the failure was temporary.">>;
        _ -> field(<<"hint">>,Item)
    end,
    set(wb_flow_hint, {label,Hint}),
    Verb = case permitted(<<"log">>,Item) andalso ?M:group(Item) =:= attention of
        true -> <<"log">>;
        false -> <<"history">>
    end,
    Heading = case Verb of <<"log">> -> "Failure excerpt"; _ -> "Recent activity  ·  UTC" end,
    set(wb_flow_heading, {label,Heading}),
    set(wb_flow_outcome, {show,false}),
    set(wb_flow_evidence, {label,"Loading local details…"}),
    Next = S#{workflow := F#{item := Item, preview => {wait,now_ms()+300,Verb}}},
    [set(N, {show, permitted(V, Item)}) || {N,_,_,V} <- shortcuts()],
    cancel(Next).

meta(I) ->
    Info = [field(<<"scope">>,I) |
            [[Label,string:slice(V,0,10)] || {K,Label} <- [{<<"candidate">>,"Candidate "},
               {<<"main_head">>,"Main "},{<<"parent">>,"Follow-up to "}],
               V <- [field(K,I)], V =/= <<>>]],
    text(lists:join("     ·     ", Info)).

field(Key, Item) ->
    case maps:get(Key, Item, null) of V when is_binary(V) -> V; _ -> <<>> end.

marker(done) -> {"✓","vf_done"};
marker(current) -> {"→","vf_current"};
marker(blocked) -> {"!","vf_blocked"};
marker(pending) -> {"○","vf_pending"};
marker(unknown) -> {"?","vf_pending"}.

stamp(#{workflow := F} = S) ->
    Ref = make_ref(),
    [set(N,{data,Ref}) || N <- [wb_flow_retry,wb_flow_cancel] ++
        [Name || {_,Name,_} <- groups()] ++ [Name || {Name,_,_,_} <- shortcuts()]],
    S#{workflow := F#{stamp := Ref}}.

permitted(select, _) -> true;
permitted(Verb, I) -> lists:member(Verb, maps:get(<<"actions">>,I,[])).

%% Debounce keyboard navigation. One local read at a time, and only the
%% result for the same page, selected item and saved checkout is displayed.
preview(#{target := Repo, workflow := #{preview := {wait,Due,Verb}, worker := none, item := I} = F} = S) ->
    case {now_ms() >= Due, permitted(Verb,I) andalso current(S)} of
        {false,_} -> S;
        {true,false} ->
            set(wb_flow_evidence, {label,"No local preview available."}),
            S#{workflow := F#{preview := done}};
        {true,true} ->
            Owner = self(), Ref = make_ref(),
            spawn(fun() ->
                process_flag(sensitive,true),
                Value = try evidence(erm_work:perform(Repo,Verb,I))
                        catch _:_ -> <<"Local preview unavailable.">> end,
                Owner ! {work_visual,Ref,{preview,Value}}
            end),
            S#{workflow := F#{worker := Ref, preview := {reading,Ref}}}
    end;
preview(S) -> S.

show_evidence({log, Excerpt, Summary}) ->
    set(wb_flow_outcome,[{label,Summary},{show,Summary =/= <<>>}]),
    set(wb_flow_evidence,{label,Excerpt});
show_evidence(Text) -> set(wb_flow_evidence,{label,Text}).

evidence({ok,#{<<"log_text">> := Bytes}}) ->
    Excerpt = erm_work_info:diagnostic_excerpt(Bytes),
    {log, Excerpt, ?M:outcome(Excerpt)};
evidence({ok,#{<<"events">> := Events}}) ->
    Lines = [[calendar:system_time_to_rfc3339(At,[{unit,second},{offset,"Z"}]), "    ",
              binary:replace(Action,<<"_">>,<<" ">>,[global])]
             || #{<<"at">> := At, <<"action">> := Action} <- lists:sublist(lists:reverse(Events),7)],
    case Lines of [] -> <<"No recent events.">>; _ -> text(lists:join("\n", Lines)) end;
evidence(_) -> <<"Local preview unavailable. Open the item for details.">>.

now_ms() -> erlang:monotonic_time(millisecond).
text(T) -> unicode:characters_to_binary(T).
set(Name, Opts) -> ok = gtkgs:config(Name,Opts).

groups() ->
    [{all,wb_flow_all,"All"}, {attention,wb_flow_attention,"Attention"},
     {running,wb_flow_running,"Running"}, {waiting,wb_flow_waiting,"Waiting"},
     {ready,wb_flow_ready,"Ready"}, {merged,wb_flow_merged,"Merged"},
     {other,wb_flow_other,"Other"}].

stages() ->
    [{wb_flow_tree,"Worktree"}, {wb_flow_patch,"Patch"}, {wb_flow_checks,"Checks"},
     {wb_flow_accept,"Accept"}, {wb_flow_main,"Local main"}].

shortcuts() ->
    [{wb_flow_open,wb_select,"Open item",select},
     {wb_flow_report,wb_report,"Draft report",<<"report">>},
     {wb_flow_review,wb_review,"Review diff",<<"review">>},
     {wb_flow_log,wb_log,"Full log",<<"log">>},
     {wb_flow_history,wb_history,"History",<<"history">>}].

%% Longer work titles need more than a fixed sidebar on a large display.
%% Reserve close to a third of the window, with room for a log alongside.
layout(#{workflow := #{axis := Axis, scale := Scale} = F} = S) ->
    case gtkgs:read(wb_window, allocated_width) of
        W when is_integer(W), W > 1 ->
            Direction = if W*100 >= 1000*Scale -> horizontal;
                           W*100 < 960*Scale -> vertical;
                           true -> Axis
                        end,
            Width = case Direction of
                horizontal -> min(720, max(338, W*32 div 100));
                vertical -> 338
            end,
            case F of
                #{axis := Direction, queue_width := Width} -> S;
                _ ->
                    set(wb_flow_axis,{orient,Direction}),
                    set(wb_flow_queue,[{min_width,Width},{vexpand,Direction =:= horizontal}]),
                    S#{workflow := F#{axis := Direction, queue_width => Width}}
            end;
        _ -> S
    end.

build() ->
    Page = widget(frame,wb_flow_page,wb_flow_host,[{orient,vertical},{spacing,6},{expand,true}]),
    %% Keep cancel reachable while the operator scrolls a long excerpt.
    button(Page,wb_flow_cancel,"Cancel retry",[{class,"wb_primary"},{show,false}]),
    Root = widget(scrolled,wb_flow_scroll,Page,
        [{orient,vertical},{expand,true},{spacing,12},{hscroll,automatic},{vscroll,automatic}]),
    Filters = widget(flow,wb_flow_filters,Root,[{min_children,2},{max_children,7},
        {homogeneous,true},{spacing,4},{hexpand,true}]),
    [button(Filters,Name,Label,[]) || {_,Name,Label} <- groups()],
    Axis = widget(frame,wb_flow_axis,Root,[{orient,horizontal},{expand,true},{spacing,16}]),
    Queue = widget(frame,wb_flow_queue,Axis,[{orient,vertical},{spacing,10},{min_width,338},
                                              {hexpand,false},{vexpand,true}]),
    label(Queue,wb_flow_count,"","wb_section"),
    widget(entry,wb_flow_search,Queue,[{placeholder,"Filter by title, scope or ID"},
        {accessible_label,"Filter current work items"},{change_events,true},{hexpand,true}]),
    widget(listbox,wb_flow_list,Queue,[{items,[]},{min_height,200},{expand,true},
        {accessible_label,"Work items and current status"},{class,"vf_list"}]),
    label(Axis,wb_flow_empty,"No matching items. Try All or clear the filter.","wb_section"),
    Detail = widget(frame,wb_flow_detail,Axis,[{orient,vertical},{spacing,14},
        {class,"vf_detail"},{expand,true}]),
    label(Detail,wb_flow_title,"","vf_title"),
    label(Detail,wb_flow_meta,"","vf_meta"),
    Track = widget(frame,wb_flow_track,Detail,[{orient,horizontal},{spacing,5},
                                                 {homogeneous,true},{hexpand,true}]),
    [label(Track,N,T,"vf_stage") || {N,T} <- stages()],
    label(Detail,wb_flow_status,"","vf_status"),
    label(Detail,wb_flow_outcome,"","vf_outcome"),
    label(Detail,wb_flow_hint,"","vf_hint"),
    Actions = widget(flow,wb_flow_actions,Detail,[{min_children,1},{max_children,6},
        {homogeneous,false},{spacing,2},{hexpand,true}]),
    button(Actions,wb_flow_retry,"Retry in 10s",[{class,"wb_primary"},{show,false},
        {tooltip,"Schedule one retry of these checks. Cancel before the countdown ends."}]),
    [button(Actions,N,Title,[]) || {N,_,Title,_} <- shortcuts()],
    label(Detail,wb_flow_heading,"","wb_section"),
    Box = widget(scrolled,wb_flow_excerpt,Detail,[{orient,vertical},{min_height,190},
        {class,"vf_excerpt"},{expand,true},{hscroll,never},{vscroll,automatic}]),
    widget(label,wb_flow_evidence,Box,[{label,""},{align,fill},{wrap,true},{selectable,true},
        {max_width_chars,100},{class,"vf_code"},{hexpand,true}]).

widget(Type,N,P,Opts) ->
    {gtkgs_ref,_,_} = gtkgs:create(Type,N,P,Opts).
button(P,N,T,Opts) ->
    widget(button,N,P,[{label,T},{show,proplists:get_value(show,Opts,true)}|proplists:delete(show,Opts)]).
label(P,N,T,Class) ->
    widget(label,N,P,[{label,T},{class,Class},{wrap,true},{align,fill},{hexpand,true},{max_width_chars,75}]).

css() -> <<"
.erm_workbench .vf_detail { background: {{surface}}; border-radius: 12px; padding: 22px; }
.erm_workbench .vf_title { font-size: {{23px}}; font-weight: 700; }
.erm_workbench .vf_meta { color: {{muted}}; font-family: monospace; font-size: {{13px}}; }
.erm_workbench .vf_stage { font-weight: 600; border-top: 4px solid {{border}}; padding: 12px 3px 8px; }
.erm_workbench .vf_outcome { background: {{danger_tint}}; padding: 10px 12px; border-radius: 6px; font-weight: 600; }
.erm_workbench .vf_status { font-size: {{18px}}; font-weight: 700; }
.erm_workbench .vf_pending, .erm_workbench .vf_other { color: {{muted}}; }
.erm_workbench .vf_blocked, .erm_workbench .vf_attention { color: {{danger}}; border-color: {{danger}}; }
.erm_workbench .vf_merged, .erm_workbench .vf_done { color: {{good}}; border-color: {{good}}; }
.erm_workbench .vf_running, .erm_workbench .vf_current { color: {{info}}; border-color: {{info}}; }
.erm_workbench .vf_ready { color: {{accent_text}}; }
.erm_workbench .vf_waiting { color: {{secondary}}; }
.erm_workbench .vf_excerpt { background: {{input}}; border-radius: 8px; }
.erm_workbench .vf_code { padding: 16px; font-family: monospace; font-size: {{14px}}; }
.erm_workbench .vf_list row:selected { box-shadow: inset 4px 0 {{accent}}; }
.erm_workbench button.vf_filter, .erm_workbench button.vf_selected { padding: 11px; }
.erm_workbench button.vf_selected { background: {{tint}}; border-color: {{accent}}; }
.erm_workbench button.vf_selected label { color: {{accent_text}}; font-weight: 700; }
">>.
