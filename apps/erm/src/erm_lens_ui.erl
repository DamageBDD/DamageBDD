%%%-------------------------------------------------------------------
%%% @doc GTKGS-only frontend for ERM Lens.
%%%
%%% External I/O and decoding use separate workers. UI construction is
%%% deferred until gtkgs/gtknode4 are ready and is retried without taking down
%%% the Lens supervision tree. A page is a stable snapshot: updates do not
%%% reorder cards under a finger.
%%%-------------------------------------------------------------------
-module(erm_lens_ui).

-ifdef(TEST).
-export([compact_term/1, render/1, action/2, lens_tree/1, check_video_timeouts/1, refresh_tail/2]).
-endif.
-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/1, show/0, status/0, audio_status/0, acknowledge_wallet_check/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TICK_MS, 2000).
-define(SYNC_TIMEOUT, 5000).

start_link(C) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, C, []).

show() ->
    gen_server:call(?MODULE, show, 10000).

status() ->
    gen_server:call(?MODULE, status, 3000).

%% Explicit synchronous native probe; status/0 itself only returns cached state.
audio_status() ->
    gen_server:call(?MODULE, audio_status, 10000).

%% Explicit operator acknowledgment only; status() never clears an uncertain
%% payment. This session interlock is not a durable transaction ledger.
acknowledge_wallet_check() -> gen_server:call(?MODULE, acknowledge_wallet_check, 3000).

init(C) ->
    process_flag(trap_exit, true),
    ShowOnStart = maps:get(show_on_start, C, true),
    ?LOG_INFO(
        "ERM Lens UI initialized show_on_start=~p gtkgs=~p gtknode4=~p",
        [ShowOnStart, whereis(gtkgs), whereis(gtknode4)]
    ),
    Timer = erlang:start_timer(0, self(), tick),
    {ok, #{
        config => C,
        window => undefined,
        gui_monitor => undefined,
        closed => false,
        want_visible => ShowOnStart,
        cards => [],
        photos => #{},
        rows => [],
        snapshot_loaded => false,
        page => 0,
        mode => maps:get(feed_mode, C, shorts),
        active_video => undefined,
        video_order => [],
        viewports => #{},
        blocks => [],
        rendered_end => 0,
        playback_paused => not maps:get(autoplay, C, true),
        video_muted => maps:get(muted_video, C, true),
        playability_failures => erm_lens_playability:new(),
        skipped_videos => 0,
        playback_blocked => undefined,
        pending_video => undefined,
        generation => 0,
        revision => -1,
        job => undefined,
        pending_tip => undefined,
        message => <<>>,
        feed_info => #{}, relay_info => #{},
        timer => Timer,
        wallet_outcome_unknown => false,
        build_failures => 0,
        next_build_mono => undefined,
        last_ui_error => undefined,
        ui_capabilities => #{}
    }}.

handle_call(show, _From, S0) ->
    ?LOG_DEBUG("ERM Lens show requested window=~p", [maps:get(window, S0, undefined)]),
    S = S0#{closed := false, want_visible := true},
    case show_now(S) of
        {ok, S1} ->
            {reply, {ok, visible}, clear_ui_error(S1)};
        {error, Reason, S1} ->
            %% Store/log the root cause directly. Wrapping the same cause as
            %% show_failed/build_failed made the periodic retry look like a
            %% different failure and produced duplicate, very large warnings.
            S2 = note_ui_error(Reason, S1),
            {reply, {error, Reason}, S2}
    end;
handle_call(acknowledge_wallet_check, _From, S = #{job := undefined}) ->
    {reply, ok, S#{wallet_outcome_unknown := false}};
handle_call(acknowledge_wallet_check, _From, S) ->
    {reply, {error, operation_in_progress}, S};
handle_call(status, _From, S) ->
    {reply, status_snapshot(S), S};
handle_call(audio_status, _From, S) ->
    {reply, audio_snapshot(S), S};
handle_call(_, _, S) ->
    {reply, {error, unsupported_call}, S}.

%% Backwards-compatible cast; erm_lens:show/0 now uses the synchronous call.
handle_cast(show, S) ->
    self() ! async_show,
    {noreply, S#{closed := false, want_visible := true}};
handle_cast(_, S) ->
    {noreply, S}.

handle_info(async_show, S) ->
    case show_now(S) of
        {ok, S1} -> {noreply, clear_ui_error(S1)};
        {error, Reason, S1} -> {noreply, note_ui_error(Reason, S1)}
    end;
handle_info({timeout, Ref, tick}, S0 = #{timer := Ref}) ->
    S1 = update_safe(S0),
    Timer = erlang:start_timer(?TICK_MS, self(), tick),
    {noreply, S1#{timer := Timer}};
handle_info({gtkgs, lens_window, destroy, _, _}, S) ->
    ?LOG_INFO("ERM Lens window closed by user", []),
    _ = pause_videos(S),
    demonitor_ref(maps:get(gui_monitor, S, undefined)),
    Gen = erlang:unique_integer([monotonic, positive]),
    erm_lens_media:cancel_before(self(), Gen),
    {noreply, S#{
        gui_monitor := undefined,
        generation := Gen,
        pending_tip := undefined,
        closed := true,
        want_visible := false,
        window := undefined,
        cards := [],
        photos := #{},
        active_video => undefined, video_order => [], viewports => #{}, blocks => []
    }};
handle_info({gtkgs, Ref, viewport, {video, Gen, Id}, [View]}, S = #{generation := Gen})
    when is_map(View) ->
    {noreply, viewport(Ref, Id, View, S)};
handle_info({gtkgs, Ref, viewport, {video, Gen, Id}, View}, S = #{generation := Gen})
    when is_map(View) ->
    {noreply, viewport(Ref, Id, View, S)};
handle_info({gtkgs, Ref, video_error, {video, Gen, Id}, [Error]}, S = #{generation := Gen}) ->
    case maps:get(Id, maps:get(photos, S), undefined) of
        #{video := Ref} = Photo ->
            case current_video_source(Error, Photo) of
                true ->
                    Reason = case Error of #{reason := Why} -> Why; _ -> native_video_error end,
                    {noreply, failed_video(Id, Reason, S)};
                false -> {noreply, S}
            end;
        _ -> {noreply, S}
    end;
handle_info({gtkgs, Ref, video_prepared, {video, Gen, Id}, [Info]}, S = #{generation := Gen})
  when is_map(Info) ->
    {noreply, video_prepared(Ref, Id, Info, S)};
handle_info({gtkgs, Ref, video_state, {video, Gen, Id}, [State]}, S = #{generation := Gen})
  when is_map(State) ->
    {noreply, native_video_state(Ref, Id, State, S)};
handle_info({gtkgs, lens_window, keypress, _, [Key, _]}, S) ->
    case Key of
        toggle_play -> {noreply, keyboard_playback(video_pause, S)};
        toggle_mute -> {noreply, keyboard_playback(video_mute, S)};
        next -> {noreply, action(next, S)};
        previous -> {noreply, action(previous, S)};
        _ -> {noreply, S}
    end;
handle_info({gtkgs, lens_confirm, destroy, _, _}, S) ->
    {noreply, S#{pending_tip := undefined}};
handle_info({gtkgs, _, click, Action, _}, S) ->
    try action(Action, S) of
        S1 -> {noreply, S1}
    catch
        Class:Reason:Stacktrace ->
            ?LOG_WARNING(
                "ERM Lens action failed action=~p error=~p:~p stack=~p",
                [
                    compact_term(Action),
                    Class,
                    compact_term(Reason),
                    erm_lens_diagnostics:stack(Stacktrace)
                ]
            ),
            {noreply, message(<<"Action could not be completed; check configuration.">>, S)}
    end;
handle_info({lens_media, {Gen, Id, Index}, Result}, S = #{generation := Gen}) ->
    {noreply, media_result(Id, Index, Result, S)};
handle_info(
    {action_result, Pid, Result}, S = #{job := #{pid := Pid, mon := Mon, timer := T, kind := Kind}}
) ->
    erlang:demonitor(Mon, [flush]),
    erlang:cancel_timer(T),
    S1 = S#{job := undefined},
    try finish(Kind, Result, S1) of
        S2 -> {noreply, S2}
    catch
        Class:Reason:Stacktrace ->
            ?LOG_WARNING(
                "ERM Lens result rendering failed kind=~p result=~p error=~p:~p stack=~p",
                [
                    Kind,
                    compact_term(Result),
                    Class,
                    compact_term(Reason),
                    erm_lens_diagnostics:stack(Stacktrace)
                ]
            ),
            {noreply, message(<<"Result could not be displayed.">>, S1)}
    end;
handle_info({action_timeout, Pid}, S = #{job := #{pid := Pid, mon := Mon, kind := Kind}}) ->
    exit(Pid, kill),
    erlang:demonitor(Mon, [flush]),
    ?LOG_WARNING("ERM Lens action timed out pid=~p", [Pid]),
    {noreply,
        message(
            <<"Timed out. A payment may still have been submitted; check the wallet before retrying.">>,
            mark_uncertain(Kind, S#{job := undefined})
        )};
handle_info({'DOWN', Mon, process, Pid, Reason}, S = #{gui_monitor := Mon}) ->
    ?LOG_WARNING("ERM Lens GTKGS server went down pid=~p reason=~p", [Pid, Reason]),
    {noreply,
        note_ui_error(
            {gtkgs_down, Reason},
            S#{window := undefined, cards := [], photos := #{}, gui_monitor := undefined}
        )};
handle_info({'DOWN', Mon, process, _, _}, S = #{job := #{mon := Mon, timer := T, kind := Kind}}) ->
    erlang:cancel_timer(T),
    {noreply,
        message(
            <<"Operation stopped. Check wallet transaction history before retrying a payment.">>,
            mark_uncertain(Kind, S#{job := undefined})
        )};
handle_info(Info, S) ->
    ?LOG_DEBUG("ERM Lens UI ignored message: ~p", [compact_term(Info)]),
    {noreply, S}.

terminate(Reason, S) ->
    ?LOG_INFO("Stopping ERM Lens UI reason=~p", [Reason]),
    case maps:get(timer, S, undefined) of
        undefined -> ok;
        T -> erlang:cancel_timer(T)
    end,
    case maps:get(job, S, undefined) of
        undefined -> ok;
        #{pid := P} -> exit(P, shutdown)
    end,
    _ = pause_videos(S),
    lists:foreach(fun destroy/1, [
        lens_window, lens_compose, lens_wallet, lens_tip, lens_confirm, lens_comment
    ]),
    ok.

code_change(_, S, _) ->
    case maps:get(timer, S, undefined) of
        Ref when is_reference(Ref) -> erlang:cancel_timer(Ref);
        _ -> ok
    end,
    {ok, S#{
        timer => erlang:start_timer(?TICK_MS, self(), tick),
        snapshot_loaded => maps:get(snapshot_loaded, S, false),
        wallet_outcome_unknown => maps:get(wallet_outcome_unknown, S, false),
        build_failures => maps:get(build_failures, S, 0),
        next_build_mono => maps:get(next_build_mono, S, undefined),
        active_video => maps:get(active_video, S, undefined),
        video_order => maps:get(video_order, S, []),
        viewports => maps:get(viewports, S, #{}),
        blocks => maps:get(blocks, S, []),
        rendered_end => maps:get(rendered_end, S, 0),
        playback_paused => maps:get(playback_paused, S, false),
        video_muted => maps:get(video_muted, S, true),
        playability_failures => maps:get(playability_failures, S, erm_lens_playability:new()),
        skipped_videos => maps:get(skipped_videos, S, 0),
        playback_blocked => maps:get(playback_blocked, S, undefined),
        playback_error => maps:get(playback_error, S, undefined),
        pending_video => maps:get(pending_video, S, undefined)
    }}.

%%%===================================================================
%%% UI lifecycle
%%%===================================================================

show_now(S = #{window := undefined}) ->
    build(S);
show_now(S) ->
    case ui_config(lens_window, [{map, true}]) of
        ok ->
            case sync_ui() of
                ok -> {ok, S#{closed := false, want_visible := true}};
                {error, Reason} -> {error, Reason, S}
            end;
        {error, _} = Error ->
            %% The logical window disappeared underneath us. Clear the stale
            %% state and perform one immediate rebuild for the caller.
            ?LOG_DEBUG("ERM Lens existing window could not be shown: ~p; rebuilding", [Error]),
            build(S#{window := undefined, cards := [], photos := #{}})
    end.

update_safe(S) ->
    try update(S) of
        S1 -> S1
    catch
        Class:Reason:Stacktrace ->
            note_ui_error({tick_failed, Class, Reason, Stacktrace}, S)
    end.

update(S = #{window := undefined, closed := false, want_visible := true}) ->
    Next = maps:get(next_build_mono, S, undefined),
    case is_integer(Next) andalso Next > erlang:monotonic_time(millisecond) of
        true ->
            S;
        false ->
            case build(S) of
                {ok, S1} -> clear_ui_error(S1);
                {error, Reason, S1} -> note_ui_error(Reason, S1)
            end
    end;
update(S = #{window := undefined}) ->
    S;
update(S) ->
    case safe_read_shown() of
        {error, Reason} ->
            ?LOG_DEBUG("ERM Lens window no longer readable: ~p", [Reason]),
            destroy(lens_window),
            S#{window := undefined, cards := [], photos := #{}};
        false ->
            pause_videos(S#{viewports => #{}, active_video => undefined});
        _Shown ->
            Info = gen_server:call(erm_lens_feed, status, 1000),
            SyncStatus = gen_server:call(erm_lens_sync, status, 1000),
            SPruned = prune_playability(S),
            SInfo = SPruned#{feed_info => Info, relay_info => SyncStatus},
            update_summary(SInfo),
            update_empty(SInfo),
            Revision = {maps:get(epoch, Info, undefined), maps:get(revision, Info)},
            S1 = case Revision =/= maps:get(revision, S) orelse
                    maps:get(playability_failures, SPruned) =/= maps:get(playability_failures, S, #{}) of
                true -> refresh_tail(Revision, SInfo);
                false -> SInfo
            end,
            maybe_extend(check_video_timeouts(reconcile_video(resize_media(S1))))
    end.

build(S) ->
    case backend_status() of
        {ok, Caps} ->
            log_backend_profile(Caps, S),
            do_build(S#{ui_capabilities := Caps});
        {error, Reason} ->
            {error, Reason, S}
    end.

do_build(S) ->
    ?LOG_DEBUG(
        "Building ERM Lens UI gtkgs=~p gtknode4=~p visible=~p",
        [whereis(gtkgs), whereis(gtknode4), maps:get(want_visible, S, false)]
    ),
    try
        Server = gtkgs:server(),
        ok = expect_ok(gtkgs:set_stylesheet(lens_feed, erm_lens_theme:stylesheet()), stylesheet),
        Tree = lens_tree(S),
        case gtkgs:create_tree(Server, Tree) of
            {ok, [Window]} ->
                demonitor_ref(maps:get(gui_monitor, S, undefined)),
                Mon = erlang:monitor(process, Server),
                S0 = S#{window := Window, gui_monitor := Mon, cards := [], photos := #{}},
                try
                    S1 = render(S0),
                    Visible = maps:get(want_visible, S1, false),
                    ok = expect_ok(gtkgs:config(Window, [{map, Visible}]), map_window),
                    ok = expect_ok(sync_ui(), sync_window),
                    ?LOG_INFO("ERM Lens UI built successfully visible=~p window=~p", [
                        Visible, Window
                    ]),
                    {ok, S1}
                catch
                    Class1:Reason1:Stack1 ->
                        ?LOG_WARNING(
                            "ERM Lens UI post-build setup failed: ~p:~p stack=~p",
                            [Class1, compact_term(Reason1), erm_lens_diagnostics:stack(Stack1)]
                        ),
                        safe(fun() -> gtkgs:destroy(Window) end),
                        demonitor_ref(Mon),
                        {error, {post_build_failed, Class1, Reason1, Stack1}, S#{
                            window := undefined, gui_monitor := undefined
                        }}
                end;
            {ok, Other} ->
                {error, {unexpected_create_tree_result, Other}, S};
            {error, Reason} ->
                {error, {create_tree_failed, Reason}, S};
            Other ->
                {error, {create_tree_failed, Other}, S}
        end
    catch
        Class:Reason0:Stacktrace ->
            {error, {ui_build_exception, Class, Reason0, Stacktrace}, S}
    end.

lens_tree(S) ->
    Layout = case ui_capability(lens_layout, S) of
        true -> [{lens_shortcuts, true}]; false -> []
    end,
    [{window, lens_window, [{title, "ERM Lens"}, {width, 520}, {height, 860},
                           {class, 'lens-feed'}, {map, false}] ++ Layout, [
        {frame, lens_root, [{orient, vertical}, {spacing, 10}, {margin, 12},
                           {hexpand, true}, {vexpand, true}, {class, 'lens-feed'}], [
            {frame, lens_header, row_options() ++ bounded_width(640, S) ++ [{class, 'lens-header'}], [
                {label, undefined, [{text, "◉"}, {class, 'lens-mark'}]},
                {label, lens_title, [{text, "Lens"}, {align, start}, {class, 'lens-brand'}]},
                {frame, undefined, [{hexpand, true}, {vexpand, false}], []},
                icon_button(lens_refresh, "Refresh feed", refresh, refresh, S),
                icon_button(lens_new, "Compose a post", compose, compose, S),
                icon_button(lens_account, "Wallet and account", wallet, wallet, S)
            ]},
            {frame, lens_modes_shell, row_options() ++ bounded_width(640, S), [
                {frame, lens_modes, row_options() ++ [{homogeneous, true}, {class, 'lens-tabs'}], [
                    tab(lens_shorts, "Shorts", shorts, S), tab(lens_popular, "Popular", popular, S),
                    tab(lens_newest, "Newest", newest, S), tab(lens_following, "Following", following, S)
                ]}
            ]},
            {frame, lens_playback, row_options() ++ bounded_width(640, S), [
                {label, lens_scope, [{text, scope_text(maps:get(mode, S))}, {align, fill},
                    {hexpand, true}, {vexpand, false}, {wrap, true}, {class, 'lens-muted'}]},
                icon_button(lens_play, playback_label(S), video_pause, playback_icon(S), S),
                icon_button(lens_sound, sound_label(S), video_mute, sound_icon(S), S)
            ]},
            lens_body_node(S),
            {frame, lens_pages, row_options() ++ bounded_width(640, S) ++ [{class, 'lens-footer'}], [
                icon_button(lens_prev, "Previous page", previous, previous, S),
                {label, lens_status, [{text, "Discovering posts…"}, {wrap, true},
                    {hexpand, true}, {vexpand, false}, {class, 'lens-muted'}]},
                icon_button(lens_diagnostics, "Feed details", diagnostics, diagnostics, S),
                icon_button(lens_next, "Next page", next, next, S)
            ]}
        ]}
    ]}].

row_options() -> [{orient, horizontal}, {spacing, 6}, {hexpand, true}, {vexpand, false}].

scope_text(shorts) -> "Short videos · scroll to explore";
scope_text(popular) -> "Popular across Nostr";
scope_text(newest) -> "Fresh from the relays";
scope_text(following) -> "From authors you follow".

tab(Name, Text, Mode, S) ->
    {button, Name, [{label, Text}, {data, Mode}, {min_height, 32},
        {hexpand, true}, {vexpand, false}, {accessible_label, tab_a11y(Text, Mode, S)},
        {classes, erm_lens_theme:tab_classes(Mode, maps:get(mode, S))}]}.

tab_a11y(Text, Mode, S) ->
    case maps:get(mode, S) of Mode -> Text ++ ", selected"; _ -> Text end.

icon_button(Name, Text, Data, Icon, S) ->
    {button, Name, icon_options(Text, Data, Icon, S)}.

icon_options(Text, Data, Icon, S) ->
    Base = [{data, Data}, {min_height, 32}, {hexpand, false}, {vexpand, false},
            {tooltip, Text}, {accessible_label, Text}, {class, 'lens-icon'}],
    case ui_capability(lens_layout, S) of
        true -> [{icon_name, erm_lens_theme:icon(Icon)}, {min_width, 32} | Base];
        false -> [{label, short_action(Text)} | Base]
    end.

short_action("Refresh feed") -> "Refresh";
short_action("Compose a post") -> "Post";
short_action("Wallet and account") -> "Wallet";
short_action("Previous page") -> "Previous";
short_action("Next page") -> "Next";
short_action("Feed details") -> "Details";
short_action("Follow author") -> "Follow";
short_action("Hide this author") -> "Hide";
short_action("Like post") -> "Like";
short_action("Write a comment") -> "Reply";
short_action("Preview a tip") -> "Tip";
short_action("Play videos") -> "Play";
short_action("Pause videos") -> "Pause";
short_action("Unmute videos") -> "Unmute";
short_action("Mute videos") -> "Mute";
short_action(Text) -> Text.

bounded_width(Width, S) ->
    case ui_capability(lens_layout, S) of true -> [{max_width, Width}]; false -> [] end.

backend_status() ->
    case {whereis(gtknode4), whereis(gtkgs)} of
        {undefined, undefined} ->
            {error, {gtk_backend_not_started, gtknode4_and_gtkgs}};
        {undefined, _} ->
            {error, gtknode4_not_started};
        {_, undefined} ->
            {error, gtkgs_not_started};
        {_GtkNode, _GtkGs} ->
            try gtknode4:await_ready(0) of
                ok -> widget_profile();
                {error, timeout} -> {error, gtknode4_not_ready};
                Other -> {error, {gtknode4_not_ready, Other}}
            catch
                Class:Reason:Stacktrace ->
                    {error, {gtknode4_status_failed, Class, Reason, lists:sublist(Stacktrace, 6)}}
            end
    end.

%% Keep a small hard core of widgets required to present a functional Lens.
%% Rich media/scrolling are optional and have deterministic fallbacks, so an
%% older but otherwise compatible C-node can still show a usable window.
widget_profile() ->
    Core = [window, box, button, label, entry],
    Optional = [picture, scrolled_box, video],
    case safe_gtknode4_status() of
        #{ready := true, capabilities := Caps} ->
            Widgets = maps:get(widgets, Caps, []),
            MissingCore = [W || W <- Core, not lists:member(W, Widgets)],
            MissingOptional = [W || W <- Optional, not lists:member(W, Widgets)],
            case MissingCore of
                [] ->
                    {ok, #{
                        widgets => Widgets,
                        lens_layout => maps:get(lens_layout, Caps, false),
                        video_audio => maps:get(video_audio, Caps, false),
                        video_preflight => maps:get(video_preflight, Caps, false),
                        picture => lists:member(picture, Widgets),
                        video => lists:member(video, Widgets),
                        scrolled => lists:member(scrolled_box, Widgets),
                        degraded => MissingOptional =/= [],
                        missing_optional => MissingOptional
                    }};
                _ ->
                    {error, {gtk_backend_missing_core_widgets, MissingCore, Widgets}}
            end;
        #{ready := false} = Status ->
            {error, {gtknode4_not_ready, Status}};
        {error, Reason} ->
            {error, {gtknode4_status_failed, Reason}};
        Other ->
            {error, {unexpected_gtknode4_status, Other}}
    end.

lens_body_node(S) ->
    Body = {frame, lens_body, [{orient, vertical}, {spacing, 16}, {hexpand, true},
                              {vexpand, false}, {valign, start}] ++ bounded_width(640, S), []},
    case ui_capability(scrolled, S) of
        true -> {scrolled, lens_scroll, [{orient, vertical}, {hexpand, true}, {vexpand, true}, {hscroll, never}], [Body]};
        false -> Body
    end.

ui_capability(Key, S) ->
    maps:get(Key, maps:get(ui_capabilities, S, #{}), false).

log_backend_profile(Caps, S) ->
    Old = maps:get(ui_capabilities, S, #{}),
    case {maps:get(degraded, Caps, false), Caps =:= Old} of
        {true, false} ->
            ?LOG_WARNING(
                "ERM Lens using degraded GTK profile missing_optional=~p widgets=~p",
                [maps:get(missing_optional, Caps, []), maps:get(widgets, Caps, [])]
            );
        {false, false} when Old =/= #{} ->
            ?LOG_INFO("ERM Lens GTK capabilities upgraded to full profile widgets=~p", [
                maps:get(widgets, Caps, [])
            ]);
        _ ->
            ok
    end.

sync_ui() ->
    try gtkgs:sync(?SYNC_TIMEOUT) of
        ok -> ok;
        {error, _} = Error -> Error;
        Other -> {error, {unexpected_sync_result, Other}}
    catch
        error:undef ->
            %% Older gtkgs builds exposed sync/0 only.
            try gtkgs:sync() of
                ok -> ok;
                {error, _} = Error2 -> Error2;
                Other2 -> {error, {unexpected_sync_result, Other2}}
            catch
                Class2:Reason2 -> {error, {sync_failed, Class2, Reason2}}
            end;
        Class:Reason ->
            {error, {sync_failed, Class, Reason}}
    end.

ui_config(Ref, Options) ->
    try gtkgs:config(Ref, Options) of
        ok -> ok;
        {error, _} = Error -> Error;
        Other -> {error, {unexpected_config_result, Other}}
    catch
        Class:Reason -> {error, {config_failed, Class, Reason}}
    end.

safe_read_shown() ->
    try gtkgs:read(lens_window, shown) of
        {error, _} = Error -> Error;
        Value -> Value
    catch
        Class:Reason -> {error, {read_failed, Class, Reason}}
    end.

status_snapshot(S) ->
    %% Status must not depend on GTK/feed/relay gen_servers replying. Report
    %% cached logical visibility explicitly rather than probing a hung backend.
    #{
        pid => self(),
        window => maps:get(window, S, undefined),
        shown => maps:get(window, S, undefined) =/= undefined andalso
            maps:get(want_visible, S, false) andalso not maps:get(closed, S, false),
        shown_is_cached => true,
        closed => maps:get(closed, S, false),
        want_visible => maps:get(want_visible, S, false),
        last_ui_error => maps:get(last_ui_error, S, undefined),
        ui_capabilities => maps:get(ui_capabilities, S, #{}),
        backend => not_probed,
        gtkgs => whereis(gtkgs),
        gtknode4 => whereis(gtknode4),
        gtknode4_status => not_probed,
        feed => whereis(erm_lens_feed),
        sync => whereis(erm_lens_sync),
        media => whereis(erm_lens_media),
        wallet_outcome_unknown => maps:get(wallet_outcome_unknown, S, false),
        mode => maps:get(mode, S, shorts),
        active_video => maps:get(active_video, S, undefined),
        playback_paused => maps:get(playback_paused, S, false),
        video_muted => maps:get(video_muted, S, true),
        rendered_videos => length(maps:get(video_order, S, [])),
        skipped_videos => maps:get(skipped_videos, S, 0),
        playback_blocked => maps:get(playback_blocked, S, undefined),
        playback_error => maps:get(playback_error, S, undefined),
        playability => erm_lens_playability:summary(maps:get(playability_failures, S, #{}), now_ms()),
        operation =>
            case maps:get(job, S, undefined) of
                undefined -> idle;
                #{kind := Kind} -> Kind
            end
    }.

audio_snapshot(S) ->
    Id = maps:get(active_video, S, undefined),
    Base = #{active_video => Id, requested_muted => maps:get(video_muted, S, true),
             playback_paused => maps:get(playback_paused, S, false)},
    case {ui_capability(video_audio, S), maps:get(Id, maps:get(photos, S, #{}), undefined)} of
        {_, undefined} -> Base#{state => no_video};
        {false, _} -> Base#{state => unsupported_backend};
        {true, #{video := Ref}} when Ref =/= undefined ->
            case safe_native_read(Ref, video_audio) of
                Stream when is_map(Stream) -> Base#{state => audio_state(Stream), stream => Stream};
                _ -> Base#{state => probe_failed}
            end;
        _ -> Base#{state => no_video}
    end.

audio_state(#{error := Error}) when is_binary(Error), Error =/= <<>> -> backend_error;
audio_state(#{available := false}) -> loading;
audio_state(#{prepared := false}) -> loading;
audio_state(#{has_audio := false}) -> no_decoded_audio;
audio_state(#{muted := true}) -> muted;
audio_state(#{volume := Volume}) when is_number(Volume), Volume =< 0 -> zero_volume;
audio_state(#{playing := false}) -> paused;
audio_state(#{has_audio := true, muted := false, volume := Volume}) when is_number(Volume), Volume > 0 ->
    output_unconfirmed;
audio_state(_) -> probe_failed.

audio_description(Report) ->
    Message = case maps:get(state, Report) of
        no_video -> "No video is selected.";
        unsupported_backend -> "Rebuild the native GTK bridge for audio diagnostics.";
        loading -> "The selected clip is still loading.";
        no_decoded_audio -> "The player has no decoded audio track. The clip may be silent or its audio codec unavailable.";
        muted -> "The selected player is muted.";
        zero_volume -> "The selected player's volume is zero. Toggle sound to restore it.";
        paused -> "The selected player is paused.";
        output_unconfirmed -> "The player is unmuted with a decoded audio track. Check the session output device if it remains silent.";
        backend_error -> "The media backend reported an error.";
        _ -> "Audio diagnostics are unavailable."
    end,
    fmt("Audio: ~ts\n~ts", [Message, compact_term(maps:get(stream, Report, #{}))]).

safe_gtknode4_status() ->
    case whereis(gtknode4) of
        undefined ->
            not_started;
        _ ->
            try gtknode4:status() of
                Status -> Status
            catch
                Class:Reason -> {error, {Class, Reason}}
            end
    end.

note_ui_error(Reason, S) ->
    Summary = ui_error_summary(Reason),
    Previous = maps:get(last_ui_error, S, undefined),
    case Previous of
        Summary ->
            ?LOG_DEBUG("ERM Lens UI still unavailable reason=~p", [Summary]);
        _ ->
            ?LOG_WARNING(
                "ERM Lens UI unavailable reason=~p previous=~p",
                [Summary, ui_error_summary(Previous)]
            )
    end,
    Failures = maps:get(build_failures, S, 0) + 1,
    Delay = min(30000, 1000 * (1 bsl min(5, Failures - 1))),
    S#{
        last_ui_error => Summary,
        build_failures => Failures,
        next_build_mono => erlang:monotonic_time(millisecond) + Delay
    }.

ui_error_summary(undefined) ->
    undefined;
ui_error_summary({create_tree_failed, Reason}) ->
    {create_tree_failed, compact_term(Reason)};
ui_error_summary({post_build_failed, Class, Reason, _Stack}) ->
    {post_build_failed, Class, compact_term(Reason)};
ui_error_summary({ui_build_exception, Class, Reason, _Stack}) ->
    {ui_build_exception, Class, compact_term(Reason)};
ui_error_summary({tick_failed, Class, Reason, _Stack}) ->
    {tick_failed, Class, compact_term(Reason)};
ui_error_summary(Reason) ->
    compact_term(Reason).

compact_term(Term) -> erm_lens_diagnostics:summary(Term).

clear_ui_error(S) ->
    case maps:get(last_ui_error, S, undefined) of
        undefined ->
            S;
        Previous ->
            ?LOG_INFO("ERM Lens UI recovered from: ~p", [Previous]),
            S#{last_ui_error => undefined, build_failures => 0, next_build_mono => undefined}
    end.

expect_ok(ok, _Op) -> ok;
expect_ok({error, Reason}, Op) -> error({Op, Reason});
expect_ok(Other, Op) -> error({Op, Other}).

demonitor_ref(undefined) ->
    ok;
demonitor_ref(Ref) when is_reference(Ref) ->
    erlang:demonitor(Ref, [flush]),
    ok;
demonitor_ref(_) ->
    ok.

button(Name, Text, Data) ->
    {button, Name, [{label, Text}, {data, Data}, {min_height, 36},
                    {hexpand, true}, {vexpand, false}, {class, 'lens-primary'}]}.

new(Type, Parent, Options) ->
    case gtkgs:create(Type, Parent, Options) of
        {gtkgs_ref, _, _} = Ref -> Ref;
        Other -> error({widget_failed, Type, Parent, Other})
    end.

render(S) ->
    try
        Rows =
            case maps:get(snapshot_loaded, S, false) of
                true -> maps:get(rows, S);
                false -> gen_server:call(erm_lens_feed, {snapshot, maps:get(mode, S)}, 1000)
            end,
        true = is_list(Rows),
        render_rows(playable_rows(Rows, S), S)
    catch
        _:_ -> message(<<"Feed unavailable; the previous page is preserved.">>, S)
    end.

render_rows(Rows, S) ->
    PageSize = page_size(S),
    Page = min(maps:get(page, S), max(0, (length(Rows) - 1) div PageSize)),
    Start = Page * PageSize,
    Visible = lists:sublist(lists:nthtail(min(Start, length(Rows)), Rows), PageSize),
    Gen = erlang:unique_integer([monotonic, positive]),
    PageRoot = new(frame, lens_body, [{orient, vertical}, {spacing, 16},
        {hexpand, true}, {vexpand, false}, {map, false}]),
    try
        Photos = make_cards(Visible, PageRoot, Gen, S),
        EmptyRefs = case Visible of
            [] -> empty_card(PageRoot, S#{rows := Rows});
            _ -> #{}
        end,
        ok = expect_ok(gtkgs:config(PageRoot, [{map, true}]), map_page),
        _ = pause_videos(S),
        lists:foreach(fun destroy/1, maps:get(cards, S)),
        erm_lens_media:cancel_before(self(), Gen),
        reset_scroll(S),
        S1 = S#{rows := Rows, page := Page, generation := Gen,
            cards := [PageRoot], photos := Photos, snapshot_loaded := true, empty_refs => EmptyRefs,
            active_video => undefined, pending_video => first_video(Visible),
            video_order => video_ids(Visible), viewports => #{},
            blocks => [#{root => PageRoot, ids => [maps:get(id, P) || P <- Visible], start => Start}],
            rendered_end => Start + length(Visible)},
        request_images(Photos, Gen, maps:get(config, S)),
        update_navigation(S1),
        S1
    catch
        _:_ ->
            destroy(PageRoot),
            message(<<"Could not render this page; the previous page is preserved.">>, S)
    end.

current_page(S) ->
    Active = maps:get(active_video, S, undefined),
    Rows = maps:get(rows, S),
    Before = lists:takewhile(fun(P) -> is_map(P) andalso maps:get(id, P) =/= Active end, Rows),
    case Active =/= undefined andalso length(Before) < length(Rows) of
        true -> length(Before) div page_size(S);
        false -> maps:get(page, S)
    end.

page_size(S) ->
    case ui_capability(scrolled, S) of
        true -> erm_lens_config:integer(page_size, maps:get(config, S), 6, 1, 12);
        false -> 1
    end.

empty_card(Parent, S) ->
    {Heading, Copy} = empty_text(S),
    Box = new(frame, Parent, [{orient, vertical}, {spacing, 16}, {margin, 4},
        {min_height, 330}, {hexpand, true}, {vexpand, false}, {class, 'lens-empty'}]),
    new(label, Box, [{text, "◉"}, {class, 'lens-empty-mark'}, {margin, 12}]),
    H = new(label, Box, [{text, Heading}, {wrap, true},
                     {max_width_chars, 26}, {class, 'lens-empty-title'}]),
    C = new(label, Box, [{text, Copy}, {wrap, true},
                     {max_width_chars, 32}, {class, 'lens-empty-copy'}]),
    Buttons = action_row(Box, empty_actions(S)),
    new(label, Box, [{text, "Independent voices. One post at a time."}, {wrap, true}, {class, 'lens-muted'}]),
    #{heading => H, copy => C, actions => Buttons}.

empty_actions(S) ->
    Health = maps:get(health, maps:get(feed_info, S, #{}), #{}),
    case maps:get(state, Health, ready) of
        ready -> case maps:get(skipped_videos, S, 0) > 0 of
            true -> [{"Refresh", refresh}, {"Retry skipped videos", retry_skipped}];
            false -> [{"Refresh feed", refresh}, {"Explore Popular", popular}]
        end;
        _ -> [{"Feed details", diagnostics}, {"Try again", refresh}]
    end.

make_cards(Posts, Parent, Gen, S) ->
    maps:from_list([{maps:get(id, P), card(P, Parent, Gen, S)} || P <- Posts]).

card(P, Parent, Gen, S) ->
    Id = maps:get(id, P),
    Author = maps:get(author, P),
    Card = new(frame, Parent, [{orient, vertical}, {spacing, 10}, {margin, 3},
                              {hexpand, true}, {vexpand, false}, {class, 'lens-card'}]),
    Byline = new(frame, Card, row_options()),
    _ = new(label, Byline, [{text, <<"◉"/utf8>>}, {class, 'lens-mark'}]),
    _ = new(label, Byline, [{text, <<"nostr:", (binary:part(Author, 0, min(12, byte_size(Author))))/binary, "…"/utf8>>},
        {align, start}, {hexpand, true}, {class, 'lens-author'}]),
    _ = new(button, Byline, icon_options("Follow author", {follow, Author}, follow, S)),
    _ = new(button, Byline, icon_options("Hide this author", {mute, Author}, mute, S)),
    Media = case maps:get(videos, P, []) of
        [Video | _] ->
            Ref = case ui_capability(video, S) of
                true -> new(video, Card, [{min_height, maps:get(media_height, S, 380)}, {hexpand, true}, {vexpand, false},
                    {class, 'lens-media'}, {playing, false}, {muted, maps:get(video_muted, S, true)},
                    {loop, true}, {viewport, true}, {data, {video, Gen, Id}}]);
                false -> undefined
            end,
            Text = case Ref of
                undefined -> "This backend cannot play video yet. You can still explore posts and authors.";
                _ -> "Scroll into view to load"
            end,
            Detail = new(label, Card, [{text, Text}, {wrap, true}, {class, 'lens-muted'}]),
            #{video => Ref, detail => Detail, index => 1, image => Video#{type => video},
              ready => false, requested => false, loaded => false, playing => false,
              preflight => ui_capability(video_preflight, S), native_ready => false,
              prepare_timeout => erm_lens_config:integer(video_prepare_timeout_ms,
                  maps:get(config, S), 10000, 1000, 60000)};
        [] ->
            Image = hd(maps:get(images, P)),
            Pic = case ui_capability(picture, S) of
                true -> new(picture, Card, [{min_height, 280}, {hexpand, true}, {vexpand, false},
                    {class, 'lens-media'}, {tooltip, maps:get(alt, Image, "Post image")}]);
                false -> undefined
            end,
            Detail = new(label, Card, [{text, "Loading image…"}, {wrap, true}, {class, 'lens-muted'}]),
            #{picture => Pic, detail => Detail, index => 1, image => Image}
    end,
    _ = new(label, Card, [{text, shorten(maps:get(caption, P), 240)}, {wrap, true},
        {align, start}, {max_width_chars, 48}, {class, 'lens-caption'}]),
    Actions = new(frame, Card, row_options()),
    lists:foreach(fun({Text, Key}) ->
        new(button, Actions, icon_options(Text, {Key, Id}, Key, S))
    end, [{"Like post", like}, {"Write a comment", comment}, {"Preview a tip", tip}]),
    _ = new(label, Actions, [{text, fmt("~p likes · ~p replies", [maps:get(likes, P), maps:get(comments, P)])},
        {wrap, true}, {hexpand, true}, {class, 'lens-counts'}]),
    case maps:is_key(picture, Media) andalso length(maps:get(images, P, [])) > 1 of
        true -> new(button, Actions, icon_options("Next image", {image, Id}, image, S));
        false -> ok
    end,
    Media#{card => Card, post => P}.

request_images(Photos, Gen, C) ->
    maps:foreach(fun(Id, Photo) ->
        case Photo of
            #{picture := Pic, detail := Detail, image := Image} ->
                safe(fun() -> maybe_request_image(Pic, Detail, Gen, Id, 1, Image, C) end);
            _ -> ok
        end
    end, Photos).

video_ids(Posts) -> [maps:get(id, P) || P <- Posts, maps:get(videos, P, []) =/= []].

reset_scroll(S) ->
    case ui_capability(video, S) andalso ui_capability(scrolled, S) of
        true -> safe(fun() -> gtkgs:config(lens_scroll, [{scroll_y, 0}]) end);
        false -> ok
    end.

%% The event includes the rendering generation as well as the widget identity;
%% old media jobs and queued native events cannot start a replacement card.
viewport(Ref, Id, View, S) ->
    case maps:get(Id, maps:get(photos, S), undefined) of
        #{video := Ref} when Ref =/= undefined ->
            Views = (maps:get(viewports, S, #{}))#{Id => View},
            Active = erm_lens_viewport:select(maps:get(video_order, S, []), Views,
                                             maps:get(active_video, S, undefined)),
            %% Geometry events can briefly leave no card selected between two
            %% viewports. Keep that preload horizon near the last visible card.
            Pending = case Active of
                undefined -> maps:get(pending_video, S, undefined);
                _ -> Active
            end,
            Next = maybe_extend(reconcile_video(S#{viewports => Views, active_video => Active,
                pending_video => Pending})),
            case Active =/= maps:get(active_video, S, undefined) of
                true -> update_navigation(Next);
                false -> ok
            end,
            Next;
        _ -> S
    end.

media_result(Id, Index, Result, S) ->
    Photos = maps:get(photos, S),
    case maps:get(Id, Photos, undefined) of
        #{video := Video, detail := Label, index := Index} = Photo when Video =/= undefined ->
            case Result of
                {ok, Path} ->
                    safe(fun() -> gtkgs:config(Label, [{text, "Checking playback…"}]) end),
                    P1 = Photo#{ready => true, path => Path, requested => false},
                    reconcile_video(S#{photos := Photos#{Id := P1}});
                {error, Why} -> failed_video(Id, Why, S)
            end;
        #{picture := Pic, detail := Label, index := Index, image := Image} ->
            case Result of
                {ok, Path} ->
                    safe(fun() -> gtkgs:config(Pic, [{file, Path}]) end),
                    safe(fun() -> gtkgs:config(Label, [{text, maps:get(alt, Image, <<>>)}]) end);
                {error, Why} ->
                    safe(fun() -> gtkgs:config(Label,
                        [{text, "Image could not be loaded."}, {tooltip, compact_term(Why)}]) end)
            end,
            S;
        _ -> S
    end.

current_video_source(Info, Photo) ->
    case maps:get(preflight, Photo, false) of
        false -> true;
        true -> is_map(Info) andalso maps:get(source, Info, undefined) =:=
            maps:get(native_source, Photo, not_loaded)
    end.

video_prepared(Ref, Id, Info, S) ->
    case maps:get(Id, maps:get(photos, S), undefined) of
        #{video := Ref, loaded := true} = Photo ->
            case current_video_source(Info, Photo) of
                false -> S;
                true -> case maps:get(has_video, Info, false) of
                    true ->
                        P1 = Photo#{native_ready => true, prepare_started => undefined},
                        safe(fun() -> gtkgs:config(maps:get(detail, Photo), [{text, "Ready to play"}]) end),
                        reconcile_video(S#{photos := (maps:get(photos, S))#{Id := P1}});
                    false -> failed_video(Id, invalid_video, S)
                end
            end;
        _ -> S
    end.

reconcile_video(S) ->
    Active = maps:get(active_video, S, undefined),
    Anchor = case Active of undefined -> maps:get(pending_video, S, undefined); _ -> Active end,
    C = maps:get(config, S),
    Ahead = erm_lens_config:integer(preload_ahead, C, 2, 0, 5),
    Wanted = case maps:get(playback_blocked, S, undefined) of
        undefined -> erm_lens_viewport:preload(maps:get(video_order, S, []), Anchor, Ahead);
        _ -> []
    end,
    Gen = maps:get(generation, S),
    Photos = maps:get(photos, S),
    erm_lens_media:retain_videos(self(), [{Gen, Id, maps:get(index, maps:get(Id, Photos), 1)} || Id <- Wanted,
                                        maps:is_key(Id, Photos)]),
    Allowed = maps:get(window, S, undefined) =/= undefined andalso
        maps:get(want_visible, S, false) andalso not maps:get(closed, S, false) andalso
        not maps:get(playback_paused, S, false) andalso maps:get(playback_blocked, S, undefined) =:= undefined,
    %% Pause before loading or starting another card, independent of map order.
    Paused = maps:map(fun(Id, P) ->
        case P of
            #{video := V} when V =/= undefined ->
                case Id =/= Active orelse not Allowed of
                    true ->
                        safe(fun() -> gtkgs:config(V, [{playing, false}]) end),
                        case Id =:= Active andalso maps:get(ready, P, false) of
                            true -> safe(fun() -> gtkgs:config(maps:get(detail, P), [{text, "Paused"}]) end);
                            false -> ok
                        end,
                        P#{playing => false};
                    false -> P
                end;
            _ -> P
        end
    end, Photos),
    Prepared = maps:map(fun(Id, P) -> prepare_video(Id, P, Wanted, Active, Gen) end, Paused),
    Final = case maps:get(Active, Prepared, undefined) of
        #{video := V, loaded := true} = P when V =/= undefined ->
            Ready = not maps:get(preflight, P, false) orelse maps:get(native_ready, P, false),
            Desired = erm_lens_viewport:playing(Active, Active, Ready, Allowed),
            case maps:get(playing, P, false) =:= Desired of
                true -> Prepared;
                false ->
                    case ui_config(V, [{playing, Desired}]) of
                        ok ->
                            DetailText = case Desired of true -> "Playing"; false -> "Paused" end,
                            safe(fun() -> gtkgs:config(maps:get(detail, P), [{text, DetailText}]) end),
                            Prepared#{Active := P#{playing => Desired}};
                        _ -> Prepared#{Active := P#{load_failed => true}}
                    end
            end;
        _ -> Prepared
    end,
    S#{photos := Final}.

prepare_video(Id, #{video := V} = P, Wanted, Active, Gen) when V =/= undefined ->
    case {lists:member(Id, Wanted), maps:get(ready, P, false), maps:get(loaded, P, false)} of
        {false, _, true} ->
            safe(fun() -> gtkgs:config(V, [{playing, false}, {file, <<>>}]) end),
            P#{loaded => false, playing => false, native_ready => false,
               native_source => undefined, prepare_started => undefined, requested => false};
        {false, _, _} -> P#{requested => false};
        {true, true, false} ->
            Path = maps:get(path, P),
            case filelib:is_regular(Path) of
                true ->
                    case ui_config(V, [{file, Path}]) of
                        ok ->
                            Source = case maps:get(preflight, P, false) of
                                true -> safe_native_read(V, video_source);
                                false -> undefined
                            end,
                            P#{loaded => true, native_ready => false, native_source => Source,
                               prepare_started => now_ms()};
                        _ -> P#{load_failed => true}
                    end;
                false ->
                    %% Revalidate a bounded cache entry evicted while its card
                    %% remained in scroll history. No remote URL reaches GTK.
                    prepare_video(Id, maps:remove(path, P#{ready => false, requested => false}),
                                  Wanted, Active, Gen)
            end;
        {true, false, _} ->
            Now = now_ms(),
            case Now >= maps:get(retry_after, P, Now) of
                false -> P;
                true ->
                    Priority = case Id =:= Active of true -> active; false -> preload end,
                    erm_lens_media:request({Gen, Id, maps:get(index, P, 1)}, maps:get(image, P), self(), Priority),
                    case maps:get(requested, P, false) of
                        false -> safe(fun() -> gtkgs:config(maps:get(detail, P),
                            [{text, "Loading video…"}]) end);
                        true -> ok
                    end,
                    P#{requested => true}
            end;
        _ -> P
    end;
prepare_video(_, P, _, _, _) -> P.

check_video_timeouts(S) ->
    Now = now_ms(),
    Expired = [{Id, maps:get(index, P, 1), maps:get(native_source, P, undefined),
                case maps:get(load_failed, P, false) of true -> native_video_error; false -> video_prepare_timeout end}
        || {Id, P = #{video := V}} <- maps:to_list(maps:get(photos, S)), V =/= undefined,
           maps:get(load_failed, P, false) orelse
           (maps:get(preflight, P, false) andalso maps:get(loaded, P, false) andalso
            not maps:get(native_ready, P, false) andalso is_integer(maps:get(prepare_started, P, undefined))
            andalso Now - maps:get(prepare_started, P) >= maps:get(prepare_timeout, P, 10000))],
    lists:foldl(fun({Id, Index, Source, Reason}, Acc) ->
        %% Rejecting a shared URL can move several cards to another candidate.
        %% A timeout captured before that switch belongs only to its old source.
        case maps:get(Id, maps:get(photos, Acc), undefined) of
            #{index := Index} = Current ->
                case maps:get(native_source, Current, undefined) =:= Source of
                    true -> failed_video(Id, Reason, Acc);
                    false -> Acc
                end;
            _ -> Acc
        end
    end, S, Expired).

now_ms() -> erlang:monotonic_time(millisecond).

prune_playability(S) ->
    S#{playability_failures => erm_lens_playability:prune(maps:get(playability_failures, S, #{}), now_ms())}.

playable_rows(Rows, S) ->
    erm_lens_playability:filter(Rows, maps:get(playability_failures, S, #{}), now_ms()).

first_video(Rows) ->
    case video_ids(Rows) of [Id | _] -> Id; [] -> undefined end.

empty_text(S) ->
    Health = maps:get(state, maps:get(health, maps:get(feed_info, S, #{}), #{}), ready),
    case Health =:= ready andalso maps:get(rows, S, []) =:= [] andalso maps:get(skipped_videos, S, 0) > 0 of
        true -> {"No playable videos in this sample", "Unavailable clips were skipped. Refresh to find another sample; temporarily unavailable clips are retried later."};
        false -> erm_lens_theme:empty(maps:get(mode, S), maps:get(feed_info, S, #{}), maps:get(relay_info, S, #{}))
    end.

failed_video(Id, Reason, S) ->
    case maps:get(Id, maps:get(photos, S), undefined) of
        #{video := V, image := Media} = Photo when V =/= undefined ->
            case erm_lens_playability:classify(Reason) of
                local_unavailable ->
                    safe(fun() -> gtkgs:config(maps:get(detail, Photo),
                        [{text, "Playback needs attention. Open Feed details, then refresh after repair."}]) end),
                    reconcile_video(pause_videos(S#{playback_blocked => local_unavailable, playback_error => Reason,
                        message => <<"Playback needs attention · open Feed details">>}));
                busy ->
                    S#{photos := (maps:get(photos, S))#{Id := Photo#{requested => false,
                        retry_after => now_ms() + 2000}}};
                _ ->
                    Failures = erm_lens_playability:reject(Media, Reason, now_ms(), maps:get(playability_failures, S, #{})),
                    apply_video_filter(S#{playability_failures => Failures,
                        skipped_videos => maps:get(skipped_videos, S, 0) + 1})
            end;
        _ -> S
    end.

apply_video_filter(S) ->
    OldRows = maps:get(rows, S),
    Rows = playable_rows(OldRows, S),
    ById = maps:from_list([{maps:get(id, P), P} || P <- Rows]),
    Photos = maps:get(photos, S),
    Removed = [Id || Id <- maps:keys(Photos), not maps:is_key(Id, ById)],
    Active0 = maps:get(active_video, S, undefined),
    OldOrder = maps:get(video_order, S, []),
    BeforeActive = lists:takewhile(fun(Id) -> Id =/= Active0 end, [maps:get(id, P) || P <- OldRows]),
    %% Compensate only removals above the current card. Removing the current
    %% card naturally brings its successor into the same viewport position.
    AboveHeight = lists:sum([case safe_native_read(maps:get(card, maps:get(Id, Photos)), allocated_height) of
        H when is_number(H), H > 0 -> H + 16; _ -> 0 end || Id <- Removed,
        Active0 =/= undefined, lists:member(Id, BeforeActive)]),
    Scroll = safe_native_read(lens_scroll, scroll_y),
    lists:foreach(fun(Id) -> destroy(maps:get(card, maps:get(Id, Photos))) end, Removed),
    Kept = maps:fold(fun(Id, Photo, Acc) ->
        case maps:find(Id, ById) of
            error -> Acc;
            {ok, Post} -> Acc#{Id => update_media_candidate(Photo, Post)}
        end
    end, #{}, Photos),
    Blocks = lists:filtermap(fun(B) ->
        Ids = [Id || Id <- maps:get(ids, B), maps:is_key(Id, Kept)],
        case Ids of
            [] -> destroy(maps:get(root, B)), false;
            [First | _] -> {true, B#{ids := Ids, start := row_index(First, Rows)}}
        end
    end, maps:get(blocks, S, [])),
    End0 = maps:get(rendered_end, S, 0),
    DroppedBeforeEnd = length([P || P <- lists:sublist(OldRows, End0), not maps:is_key(maps:get(id, P), ById)]),
    Order = [Id || Id <- OldOrder, maps:is_key(Id, Kept)],
    Active = case maps:is_key(Active0, Kept) of true -> Active0; false -> undefined end,
    Anchor0 = case Active0 of undefined -> maps:get(pending_video, S, undefined); _ -> Active0 end,
    Pending = case lists:member(Anchor0, Order) of
        true -> Anchor0;
        false -> next_survivor(OldOrder, Anchor0, Order)
    end,
    S1 = S#{rows := Rows, photos := Kept, cards := [maps:get(root, B) || B <- Blocks], blocks := Blocks,
        rendered_end => max(0, End0 - DroppedBeforeEnd), video_order => Order,
        viewports => maps:without(Removed, maps:get(viewports, S, #{})), active_video => Active,
        pending_video => case Active of undefined -> Pending; _ -> Active end},
    case AboveHeight > 0 andalso is_number(Scroll) of
        true -> safe(fun() -> gtkgs:config(lens_scroll, [{scroll_y, max(0, Scroll - AboveHeight)}]) end);
        false -> ok
    end,
    S2 = case {Rows, map_size(Kept), maps:get(rendered_end, S1) < length(Rows)} of
        {[], _, _} -> render_rows([], S1);
        {_, 0, true} -> do_append_block(S1);
        {_, 0, false} -> render_rows(Rows, S1#{page := max(0, (length(Rows) - 1) div page_size(S1))});
        _ -> maybe_extend(S1)
    end,
    Pending2 = case maps:get(pending_video, S2, undefined) of
        undefined -> case maps:get(video_order, S2, []) of [FirstId | _] -> FirstId; [] -> undefined end;
        Existing -> Existing
    end,
    S3 = reconcile_video(S2#{pending_video => Pending2}),
    update_navigation(S3),
    S3.

row_index(Id, Rows) -> length(lists:takewhile(fun(P) -> maps:get(id, P) =/= Id end, Rows)).

next_survivor(Old, Current, Remaining) ->
    case lists:dropwhile(fun(Id) -> Id =/= Current end, Old) of
        [_ | After] -> case [Id || Id <- After, lists:member(Id, Remaining)] of
            [Next | _] -> Next;
            [] -> case Remaining of [] -> undefined; _ -> lists:last(Remaining) end
        end;
        _ -> case Remaining of [Next | _] -> Next; [] -> undefined end
    end.

update_media_candidate(#{video := V, image := Old} = Photo, #{videos := [New | _]} = Post) when V =/= undefined ->
    %% A recovered earlier alternative must not restart the current source.
    %% Switch only when the current media is no longer eligible.
    CurrentEligible = lists:any(fun(M) ->
        erm_lens_playability:key(Old) =:= erm_lens_playability:key(M)
    end, maps:get(videos, Post)),
    case CurrentEligible of
        true -> Photo#{post := Post};
        false ->
            safe(fun() -> gtkgs:config(V, [{playing, false}, {file, <<>>}]) end),
            maps:without([path, error, load_failed, retry_after], Photo#{post := Post, image := New#{type => video},
                index := maps:get(index, Photo, 1) + 1, ready := false, loaded := false, playing := false,
                requested := false, native_ready => false, native_source => undefined, prepare_started => undefined})
    end;
update_media_candidate(Photo, Post) -> Photo#{post := Post}.

pause_videos(S) ->
    Photos = maps:map(fun(_, P) ->
        case P of
            #{video := V} when V =/= undefined ->
                safe(fun() -> gtkgs:config(V, [{playing, false}]) end),
                P#{playing => false};
            _ -> P
        end
    end, maps:get(photos, S, #{})),
    S#{photos := Photos}.

playback_label(S) ->
    case maps:get(playback_paused, S, false) of true -> "Play videos"; false -> "Pause videos" end.
sound_label(S) ->
    case maps:get(video_muted, S, true) of true -> "Unmute videos"; false -> "Mute videos" end.

keyboard_playback(Action, S) ->
    case ui_capability(video, S) andalso maps:get(video_order, S, []) =/= [] of
        true -> action(Action, S);
        false -> S
    end.

playback_icon(S) -> case maps:get(playback_paused, S, false) of true -> play; false -> pause end.
sound_icon(S) -> case maps:get(video_muted, S, true) of true -> muted; false -> sound end.

update_playback(S) ->
    HasVideo = ui_capability(video, S) andalso maps:get(video_order, S, []) =/= [],
    lists:foreach(fun({Ref, Text, Data, Icon}) ->
        safe(fun() -> gtkgs:config(Ref, [{enable, HasVideo} | icon_options(Text, Data, Icon, S)]) end)
    end, [{lens_play, playback_label(S), video_pause, playback_icon(S)},
          {lens_sound, sound_label(S), video_mute, sound_icon(S)}]).

update_navigation(S) ->
    lists:foreach(fun({Ref, Mode, Text}) ->
        safe(fun() -> gtkgs:config(Ref, [{classes, erm_lens_theme:tab_classes(Mode, maps:get(mode, S))},
            {accessible_label, tab_a11y(Text, Mode, S)}]) end)
    end, [{lens_shorts, shorts, "Shorts"}, {lens_popular, popular, "Popular"},
          {lens_newest, newest, "Newest"}, {lens_following, following, "Following"}]),
    safe(fun() -> gtkgs:config(lens_scope, [{text, scope_text(maps:get(mode, S))}]) end),
    Page = current_page(S),
    safe(fun() -> gtkgs:config(lens_prev, [{enable, Page > 0}]) end),
    safe(fun() -> gtkgs:config(lens_next, [{enable, (Page + 1) * page_size(S) < length(maps:get(rows, S))}]) end),
    update_playback(S),
    update_summary(S).

update_summary(S) ->
    Text = case maps:get(message, S, <<>>) of
        <<>> -> case maps:get(rows, S, []) of
            [] -> case maps:get(state, maps:get(health, maps:get(feed_info, S, #{}), #{}), ready) of
                ready -> "Discovering posts";
                _ -> "Feed needs attention"
            end;
            _ -> "Scroll to discover"
        end;
        Message -> Message
    end,
    safe(fun() -> gtkgs:config(lens_status, [{text, Text}]) end).

update_empty(S) ->
    case maps:get(empty_refs, S, #{}) of
        #{heading := H, copy := C} ->
            {Heading, Copy} = empty_text(S),
            safe(fun() -> gtkgs:config(H, [{text, Heading}]) end),
            safe(fun() -> gtkgs:config(C, [{text, Copy}]) end),
            Refs = maps:get(actions, maps:get(empty_refs, S), []),
            lists:foreach(fun({Ref, {Text, Action}}) ->
                safe(fun() -> gtkgs:config(Ref, [{label, Text}, {data, Action}]) end)
            end, lists:zip(Refs, lists:sublist(empty_actions(S), length(Refs))));
        _ -> ok
    end.

resize_media(S) ->
    Height = safe_native_read(lens_scroll, viewport_height),
    Width = safe_native_read(lens_body, allocated_width),
    case is_number(Height) andalso Height > 0 andalso is_number(Width) andalso Width > 0 of
        true ->
            Target = erm_lens_theme:media_height(Height, min(640, Width)),
            case maps:get(media_height, S, undefined) =:= Target of
                true -> S;
                false ->
                    maps:foreach(fun(_, P) -> case P of
                        #{video := V} when V =/= undefined ->
                            safe(fun() -> gtkgs:config(V, [{min_height, Target}]) end);
                        _ -> ok
                    end end, maps:get(photos, S, #{})),
                    S#{media_height => Target}
            end;
        false -> S
    end.

native_video_state(Ref, Id, State, S) ->
    case maps:get(Id, maps:get(photos, S), undefined) of
        #{video := Ref} = Photo ->
            Playing = maps:get(playing, State, maps:get(playing, Photo, false)),
            Changed = maps:get(changed, State, legacy),
            Muted = case Changed of
                playing -> maps:get(video_muted, S, true);
                _ -> maps:get(muted, State, maps:get(video_muted, S, true))
            end,
            case is_boolean(Playing) andalso is_boolean(Muted) of
                true ->
                    Active = Id =:= maps:get(active_video, S, undefined),
                    %% A manual start on a partially visible neighboring card
                    %% cannot override selection from the actual viewport.
                    %% Native exclusivity may have paused the current card:
                    %% invalidate cached playback before reconciling it.
                    Photos = maps:map(fun(_, P) -> case P of
                        #{video := V} when V =/= undefined ->
                            safe(fun() -> gtkgs:config(V, [{muted, Muted}]) end),
                            P#{playing => false};
                        _ -> P
                    end end, maps:get(photos, S)),
                    Paused = case Active andalso (Changed =:= playing orelse Changed =:= legacy) of
                        true -> not Playing;
                        false -> maps:get(playback_paused, S, false)
                    end,
                    S1 = S#{playback_paused => Paused, video_muted => Muted, photos := Photos},
                    update_playback(S1),
                    reconcile_video(S1);
                false -> S
            end;
        _ -> S
    end.

refresh_tail(Revision, S = #{rows := []}) ->
    render(S#{snapshot_loaded := false, revision := Revision});
refresh_tail(Revision, S) ->
    Fresh = playable_rows(gen_server:call(erm_lens_feed, {snapshot, maps:get(mode, S)}, 1000), S),
    Limit = erm_lens_config:integer(max_events, maps:get(config, S), 4000, 1, 20000),
    FreshById = maps:from_list([{maps:get(id, P), P} || P <- Fresh]),
    %% Keep display order and the current decoder, while restoring candidates
    %% whose temporary quarantine expired even when the post itself survived.
    Existing = [maps:get(maps:get(id, P), FreshById, P) || P <- maps:get(rows, S)],
    Rows = erm_lens_viewport:merge(Existing, Fresh, Limit),
    Photos = maps:map(fun(Id, P) -> case maps:find(Id, FreshById) of
        {ok, Post} -> P#{post := Post};
        error -> P
    end end, maps:get(photos, S)),
    Next = S#{rows := Rows, photos := Photos, revision := Revision},
    update_navigation(Next),
    Next.

maybe_extend(S) ->
    End = maps:get(rendered_end, S, 0),
    Rows = maps:get(rows, S),
    %% Older backends keep the existing explicit paging fallback.
    case ui_capability(video, S) andalso ui_capability(scrolled, S) andalso
            End > 0 andalso End < length(Rows) andalso near_tail(S) of
        true -> append_block(S);
        false -> trim_blocks(S)
    end.

near_tail(S) ->
    Order = maps:get(video_order, S, []),
    Tail = lists:nthtail(max(0, length(Order) - 2), Order),
    Active = maps:get(active_video, S, undefined),
    case Active =/= undefined andalso lists:member(Active, Tail) of
        true -> true;
        false ->
            case {safe_native_read(lens_scroll, scroll_y),
                  safe_native_read(lens_scroll, scroll_max)} of
                {Y, Max} when is_number(Y), is_number(Max) -> Max > 0 andalso Y >= Max - 160;
                _ -> false
            end
    end.

append_block(S) ->
    %% Keep at most three page blocks alive. If the oldest block cannot yet be
    %% evicted, scrolling farther makes it eligible on the next viewport tick.
    S0 = trim_blocks(S),
    case length(maps:get(blocks, S0, [])) >= 3 of
        true -> S0;
        false -> do_append_block(S0)
    end.

do_append_block(S) ->
    Start = maps:get(rendered_end, S),
    Posts = lists:sublist(lists:nthtail(Start, maps:get(rows, S)), page_size(S)),
    Root = new(frame, lens_body, [{orient, vertical}, {spacing, 16}, {map, false}]),
    try
        Gen = maps:get(generation, S),
        Photos = make_cards(Posts, Root, Gen, S),
        ok = expect_ok(gtkgs:config(Root, [{map, true}]), append_page),
        request_images(Photos, Gen, maps:get(config, S)),
        S#{cards := maps:get(cards, S) ++ [Root],
           photos := maps:merge(maps:get(photos, S), Photos),
           video_order => maps:get(video_order, S, []) ++ video_ids(Posts),
           blocks => maps:get(blocks, S, []) ++ [#{root => Root,
               ids => [maps:get(id, P) || P <- Posts], start => Start}],
           rendered_end => Start + length(Posts)}
    catch
        _:_ -> destroy(Root), S
    end.

trim_blocks(S) ->
    case maps:get(blocks, S, []) of
        [#{root := Root, ids := Ids}, #{start := Start} | _] = Blocks when length(Blocks) >= 3 ->
            Active = maps:get(active_video, S, undefined),
            case {lists:member(Active, Ids), safe_native_read(Root, allocated_height),
                  safe_native_read(lens_scroll, scroll_y)} of
                {false, H, Y} when is_number(H), H > 0, is_number(Y), Y >= H + 16 ->
                    destroy(Root),
                    safe(fun() -> gtkgs:config(lens_scroll, [{scroll_y, max(0, Y - H - 16)}]) end),
                    S#{cards := lists:delete(Root, maps:get(cards, S)),
                       photos := maps:without(Ids, maps:get(photos, S)),
                       viewports => maps:without(Ids, maps:get(viewports, S, #{})),
                       video_order => maps:get(video_order, S, []) -- Ids,
                       blocks => tl(Blocks), page := Start div page_size(S)};
                _ -> S
            end;
        _ -> S
    end.

safe_native_read(Ref, Key) ->
    try gtkgs:read(Ref, Key) catch _:_ -> unavailable end.

maybe_request_image(undefined, Detail, _Gen, _Id, _Index, Image, _C) ->
    gtkgs:config(Detail, [{text, fallback_image_text(Image)}]);
maybe_request_image(Pic, Detail, Gen, Id, Index, Image, C) ->
    case maps:get(load_images, C, true) of
        true -> erm_lens_media:request({Gen, Id, Index}, Image, self());
        false -> gtkgs:config(Detail, [{text, "Images disabled in configuration"}])
    end,
    _ = Pic,
    ok.

fallback_image_text(Image) ->
    Alt = maps:get(alt, Image, <<>>),
    Url = maps:get(url, Image, <<>>),
    case Alt of
        <<>> -> fmt("Image: ~ts", [Url]);
        _ -> fmt("Image: ~ts\n~ts", [Url, Alt])
    end.

action_row(Parent, Actions) ->
    %% Natural button widths keep the explicit retry label within narrow windows.
    Row = new(frame, Parent, [{orient, horizontal}, {spacing, 6}, {homogeneous, false}]),
    [
        new(button, Row, [{label, L}, {data, A}, {min_height, 36}, {hexpand, true}, {vexpand, false}])
     || {L, A} <- Actions
    ].

action(Mode, S) when Mode =:= shorts; Mode =:= popular; Mode =:= newest; Mode =:= following ->
    change_view(#{mode => Mode, page => 0, snapshot_loaded => false}, S);
action(video_pause, S) ->
    S1 = S#{playback_paused => not maps:get(playback_paused, S, false)},
    update_playback(S1),
    reconcile_video(S1);
action(video_mute, S) ->
    S1 = S#{video_muted => not maps:get(video_muted, S, true)},
    update_playback(S1),
    maps:foreach(fun(_, P) ->
        case P of
            #{video := V} when V =/= undefined ->
                safe(fun() -> gtkgs:config(V, [{muted, maps:get(video_muted, S1)}]) end);
            _ -> ok
        end
    end, maps:get(photos, S1)),
    S1;
action(retry_skipped, S) ->
    action(refresh, S#{playability_failures => erm_lens_playability:new(),
        playback_error => undefined});
action(refresh, S) ->
    erm_lens_sync:refresh(),
    change_view(#{page => 0, snapshot_loaded => false},
        S#{message := <<>>, playback_blocked => undefined, playback_error => undefined});
action(next, S) ->
    Page = current_page(S),
    case (Page + 1) * page_size(S) < length(maps:get(rows, S)) of
        true -> change_view(#{page => Page + 1}, S);
        false -> S
    end;
action(previous, S) ->
    case current_page(S) of
        0 -> S;
        Page -> change_view(#{page => Page - 1}, S)
    end;
action({mute, Pub}, S) ->
    erm_lens_feed:mute(Pub),
    render(message(<<"Muted locally for this session.">>, S#{snapshot_loaded := false}));
action({follow, Pub}, S) ->
    erm_lens_feed:follow(Pub),
    message(<<"Following locally for this session.">>, S);
action({image, Id}, S) ->
    Photo = maps:get(Id, maps:get(photos, S)),
    P = maps:get(post, Photo),
    Images = maps:get(images, P),
    Index = maps:get(index, Photo) rem length(Images) + 1,
    Image = lists:nth(Index, Images),
    Pic = maps:get(picture, Photo, undefined),
    Detail = maps:get(detail, Photo),
    case Pic of
        undefined ->
            gtkgs:config(Detail, [{text, fallback_image_text(Image)}]);
        _ ->
            gtkgs:config(Pic, [{file, <<>>}]),
            maybe_request_image(
                Pic, Detail, maps:get(generation, S), Id, Index, Image, maps:get(config, S)
            )
    end,
    S#{photos := (maps:get(photos, S))#{Id := Photo#{index := Index, image := Image}}};
action({like, Id}, S) ->
    E = event(Id, S),
    C = maps:get(config, S),
    run(
        publish, fun() -> erm_lens_wallet:sign_publish(erm_lens_nostr:reaction(pub(C), E), C) end, S
    );
action(diagnostics, S) ->
    Info = maps:get(feed_info, S, #{}),
    Relay = maps:get(relay_info, S, #{}),
    Health = maps:get(health, Info, #{}),
    panel(lens_details, "Feed details", [
        label(maps:get(message, Health, <<"Relay samples are checked before entering your feed.">>)),
        label(maps:get(action, Health, <<"Refresh to request a new sample.">>)),
        label(fmt("Cached events: ~p\nAccepted events: ~p\nRejected events: ~p\nLast rejection: ~ts", [
            maps:get(events, Info, 0), maps:get(verified, Info, 0), maps:get(rejected, Info, 0),
            compact_term(maps:get(last_rejection, Info, none))])),
        label(fmt("Relay connections: ~p\n~ts", [map_size(Relay),
            compact_term(maps:map(fun(_, V) -> maps:get(state, V, unknown) end, Relay))])),
        label(audio_description(audio_snapshot(S))),
        label(fmt("Skipped videos: ~p\nPlayback: ~ts\n~ts", [maps:get(skipped_videos, S, 0),
            compact_term(maps:get(playback_error, S, maps:get(playback_blocked, S, undefined))),
            compact_term(erm_lens_playability:summary(maps:get(playability_failures, S, #{}), now_ms()))])),
        button(lens_details_refresh, "Refresh feed", refresh),
        button(lens_details_retry, "Retry skipped videos", retry_skipped)
    ]),
    S;
action(compose, S) ->
    panel(lens_compose, "New picture", [
        label("Paste an already-uploaded HTTPS image URL. Uploading is not included yet."),
        entry(lens_picture_title, "Picture title"),
        entry(lens_image_url, "https://…"),
        entry(lens_mime, "image/jpeg"),
        entry(lens_alt, "Image description for accessibility"),
        entry(lens_caption, "Caption"),
        button(lens_publish, "Sign and publish", publish_picture)
    ]),
    S;
action(publish_picture, S) ->
    C = maps:get(config, S),
    U = read(lens_image_url),
    M = read(lens_mime),
    Alt = read(lens_alt),
    Caption = read(lens_caption),
    Title = read(lens_picture_title),
    run(
        publish,
        fun() ->
            case erm_lens_nostr:picture(pub(C), U, M, Alt, Caption, Title) of
                {ok, D} -> erm_lens_wallet:sign_publish(D, C);
                Err -> Err
            end
        end,
        S
    );
action({comment, Id}, S) ->
    panel(lens_comment, "Comment", [
        label("Write a public comment"),
        entry(lens_comment_text, ""),
        button(lens_comment_send, "Sign and publish", {send_comment, Id})
    ]),
    S;
action({send_comment, Id}, S) ->
    C = maps:get(config, S),
    E = event(Id, S),
    Text = read(lens_comment_text),
    run(
        publish,
        fun() -> erm_lens_wallet:sign_publish(erm_lens_nostr:comment(pub(C), E, Text), C) end,
        S
    );
action(wallet, S) ->
    panel(lens_wallet, "Wallet and account", [
        {label, lens_wallet_info, [{text, "Requesting wallet status…"}, {wrap, true}]},
        label("Nostr owns the profile. Aeternity owns settlement. Linking is optional."),
        button(lens_link, "Link Nostr account", link_account)
    ]),
    C = maps:get(config, S),
    run(wallet_status, fun() -> erm_lens_wallet:status(C) end, S);
action(link_account, S) ->
    C = maps:get(config, S),
    run(link, fun() -> erm_lens_wallet:link_account(C) end, S);
action({tip, Id}, S) ->
    Tokens = maps:get(tokens, maps:get(config, S), []),
    Token =
        case Tokens of
            [T | _] -> T;
            [] -> <<>>
        end,
    panel(lens_tip, "AEX9 tip", [
        label("Allowlisted AEX9 contract"),
        entry(lens_tip_token, Token),
        label("Token amount (not AE gas)"),
        entry(lens_tip_amount, "1"),
        label("The recipient must have a verified Nostr ↔ wallet link."),
        button(lens_tip_preview, "Preview payment", {preview_tip, Id})
    ]),
    S;
action({preview_tip, Id}, S) ->
    C = maps:get(config, S),
    E = event(Id, S),
    Token = read(lens_tip_token),
    Amount = read(lens_tip_amount),
    run(preview_tip, fun() -> erm_lens_wallet:prepare_tip(E, Token, Amount, C) end, S);
action(
    {confirm_tip, RequestId},
    S = #{
        job := undefined,
        wallet_outcome_unknown := false,
        pending_tip := Prepared = #{request := #{request_id := RequestId}}
    }
) ->
    C = maps:get(config, S),
    destroy(lens_confirm),
    run(payment, fun() -> erm_lens_wallet:submit_tip(Prepared, C) end, S#{pending_tip := undefined});
action(_, S) ->
    S.

finish(preview_tip, {ok, Prepared = #{request := Req, fee_aettos := Fee}}, S) ->
    Text = fmt(
        "Send ~ts ~ts\nNetwork: ~ts\nFrom: ~ts\nTo: ~ts\nToken: ~ts\nEstimated gas: ~ts AE\nPost: ~ts\nThe external wallet must approve the actual transaction.",
        [
            erm_lens_wallet:format_amount(
                maps:get(amount_base_units, Req), maps:get(decimals, Req)
            ),
            maps:get(symbol, Req),
            maps:get(network, Req),
            maps:get(sender, Req),
            maps:get(recipient, Req),
            maps:get(token, Req),
            erm_lens_wallet:format_amount(Fee, 18),
            maps:get(post_id, Req)
        ]
    ),
    panel(lens_confirm, "Review token payment", [
        label(Text),
        button(lens_confirm_send, "Continue to wallet", {confirm_tip, maps:get(request_id, Req)})
    ]),
    S#{pending_tip := Prepared};
finish(wallet_status, Result, S) ->
    safe(fun() -> gtkgs:config(lens_wallet_info, [{text, fmt("~p", [Result])}]) end),
    message(<<"Wallet status received. No transaction submitted.">>, S);
finish(Kind, {error, _}, S) when Kind =:= payment; Kind =:= link ->
    message(
        <<"Wallet operation failed or is uncertain. Check wallet history before retrying.">>,
        mark_uncertain(Kind, S)
    );
finish(payment, {ok, Result}, S) ->
    message(fmt("Wallet result: ~p. Submission is not final confirmation.", [Result]), S);
finish(_, Result, S) ->
    message(shorten(fmt("~p", [Result]), 500), S).
run(Kind, _, S = #{wallet_outcome_unknown := true}) when Kind =:= payment; Kind =:= link ->
    message(
        <<"Wallet outcome is uncertain. Check wallet history, then explicitly acknowledge that check.">>,
        S
    );
run(_, _, S = #{job := Job}) when Job =/= undefined ->
    message(<<"An operation is already awaiting a result.">>, S);
run(Kind, Fun, S) ->
    {Pid, Mon} = erm_lens_worker:start(action_result, fun() ->
        Result =
            try
                Fun()
            catch
                _:_ -> {error, operation_failed}
            end,
        Result
    end),
    Timer = erlang:send_after(120000, self(), {action_timeout, Pid}),
    message(
        <<"Operation in progress; wallet signing may need your approval.">>,
        S#{job := #{pid => Pid, mon => Mon, timer => Timer, kind => Kind}}
    ).
event(Id, S) -> maps:get(event, hd([P || P <- maps:get(rows, S), maps:get(id, P) =:= Id])).
pub(C) ->
    P = maps:get(nostr_pubkey, C),
    true = erm_lens_nostr:is_hex(P, 64),
    P.
panel(Name, Title, Children) ->
    destroy(Name),
    {ok, [_]} = gtkgs:create_tree(gtkgs:server(), [
        {window, Name, [{title, Title}, {width, 360}, {height, 440}, {class, 'lens-feed'}, {map, true}], [
            {frame, undefined, [{orient, vertical}, {spacing, 10}, {margin, 16}], Children}
        ]}
    ]),
    ok.
entry(Name, Text) -> {entry, Name, [{text, Text}, {min_height, 36}, {hexpand, true}, {vexpand, false}]}.
label(Text) -> {label, undefined, [{text, Text}, {wrap, true}, {max_width_chars, 28}, {align, start}]}.
read(Name) ->
    case gtkgs:read(Name, text) of
        B when is_binary(B) -> B;
        L when is_list(L) -> unicode:characters_to_binary(L);
        _ -> error(read_failed)
    end.
message(Text, S) ->
    safe(fun() -> gtkgs:config(lens_status, [{text, Text}]) end),
    S#{message := Text}.
destroy(Ref) -> safe(fun() -> gtkgs:destroy(Ref) end).
safe(F) ->
    try F() of
        Result -> Result
    catch
        Class:Reason:Stacktrace ->
            ?LOG_DEBUG(
                "ERM Lens best-effort UI operation failed error=~p:~p stack=~p",
                [Class, compact_term(Reason), erm_lens_diagnostics:stack(Stacktrace)]
            ),
            ok
    end.
fmt(Format, Args) -> unicode:characters_to_binary(io_lib:format(Format, Args)).
shorten(Text, N) ->
    L = unicode:characters_to_list(Text),
    unicode:characters_to_binary(
        case length(L) > N of
            true -> lists:sublist(L, N) ++ "…";
            false -> L
        end
    ).

mark_uncertain(Kind, S) when Kind =:= payment; Kind =:= link ->
    S#{wallet_outcome_unknown := true};
mark_uncertain(_, S) ->
    S.

change_view(Changes, S) ->
    Next = render(maps:merge(S, Changes)),
    case maps:get(generation, Next) =:= maps:get(generation, S) of
        false ->
            update_navigation(Next),
            Next;
        true ->
            %% A failed render must not advance navigation metadata while old
            %% cards are still on screen.
            maps:merge(Next, maps:with([mode, page, snapshot_loaded, revision], S))
    end.
