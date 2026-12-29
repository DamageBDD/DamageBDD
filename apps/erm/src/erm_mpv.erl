%%%-------------------------------------------------------------------
%%% @doc GTK4/gtkgs frontend for the ERM MPV player.
%%%
%%% The frontend owns only logical UI objects. The native widgets belong to
%%% gtkgs/gtknode4 and the MPV operating-system process belongs to
%%% erm_mpv_proc. UI creation is deferred until the C-node handshake is ready,
%%% which keeps the ERM supervision tree healthy while GTK starts. MPV itself
%%% is kept hidden by erm_mpv_proc and all controls use bounded owner-mediated
%%% IPC calls.
%%% @end
%%%-------------------------------------------------------------------
-module(erm_mpv).
-behaviour(gen_server).

-include("erm_playlist.hrl").
-include_lib("kernel/include/logger.hrl").
-include("erm_log.hrl").

-export([
    show/0,
    close/0,
    status/0,
    start/1,
    start_link/0,
    set_layout/1,
    reload_layout/0,
    set_theme/1,
    reload_theme/0,
    stop_mpv/0,
    restart_mpv/0
]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SERVER, ?MODULE).
-define(APP_TITLE, "ERM · Listen").
-define(UI_RETRY_MS, 1000).
-define(REFRESH_MS, 1000).
-define(MPV_RETRY_MS, 2000).
-define(MPV_RETRY_MAX_MS, 30000).
-define(MPV_CMD_TIMEOUT_MS, 3000).
-define(SEEK_DEBOUNCE_MS, 120).
-define(VOLUME_DEBOUNCE_MS, 80).
-define(DEFAULT_VOLUME, 50).
-define(DEFAULT_LAYOUT, listening).
-define(DEFAULT_THEME, "listening").
-define(LOG_DOMAIN, ?ERM_LOG_DOMAIN_MPV_UI).
-define(LOG_META, ?ERM_LOG_META(?LOG_DOMAIN)).

-record(state, {
    window = undefined,
    ui_monitor = undefined,
    ipc = undefined,
    ipc_monitor = undefined,
    volume = ?DEFAULT_VOLUME,
    playback_state = idle,
    loaded_track_id = undefined,
    loaded_track_path = undefined,
    layout = ?DEFAULT_LAYOUT,
    theme = ?DEFAULT_THEME,
    ui_retry = undefined,
    refresh_timer = undefined,
    mpv_timer = undefined,
    mpv_retry_ms = ?MPV_RETRY_MS,
    seek_timer = undefined,
    pending_seek = undefined,
    volume_timer = undefined,
    pending_volume = undefined,
    mpv_errors = #{},
    show_requested = true,
    last_ui_error = undefined,
    dj_status = #{},
    dj_action = undefined,
    dj_poll = undefined,
    catalog_poll = undefined,
    dj_notice = undefined,
    listening_media = #{},
    listening_view = #{},
    visual_scene = 0,
    cover_path = unrendered,
    cover_worker = undefined,
    cover_slot = 0,
    beat_sync = undefined
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start(Config) ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, options_map(Config), []).

start_link() ->
    start(#{}).

show() ->
    call_or_start(show).

close() ->
    case whereis(?SERVER) of
        undefined -> ok;
        _Pid -> safe_server_call(close)
    end.

%% A diagnostic must not start the player, GTK, or a second MPV process. In
%% particular, erm_mpv_proc:status/0 is a call-or-start API, so do not use it
%% here. Keep this callable even when the media worker is absent or busy.
status() ->
    Runtime = ui_runtime_status(),
    case whereis(?SERVER) of
        undefined ->
            Runtime#{server => not_started, ui => not_started};
        Pid ->
            try gen_server:call(Pid, status, 1500) of
                StateStatus -> maps:merge(Runtime, StateStatus#{server => Pid})
            catch
                exit:Reason -> Runtime#{server => Pid, ui => unavailable,
                                       status_error => Reason}
            end
    end.

stop_mpv() ->
    call_or_start(stop_mpv).

restart_mpv() ->
    call_or_start(restart_mpv).

set_layout(Layout) when Layout =:= listening; Layout =:= classic; Layout =:= compact; Layout =:= playlist ->
    call_or_start({set_layout, Layout});
set_layout(Layout) ->
    {error, {bad_layout, Layout}}.

reload_layout() ->
    call_or_start(reload_layout).

set_theme(Theme0) ->
    case resource_name(Theme0) of
        {ok, Theme} -> call_or_start({set_theme, Theme});
        {error, _Reason} = Error -> Error
    end.

reload_theme() ->
    call_or_start(reload_theme).

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init(_Config) ->
    init_logging(),
    process_flag(trap_exit, true),
    Layout = saved_layout(),
    Theme = saved_theme(),
    self() ! build_ui,
    RefreshTimer = erlang:send_after(?REFRESH_MS, self(), refresh_playlist),
    MpvTimer = erlang:send_after(0, self(), connect_mpv),
    {ok, #state{
        layout = Layout,
        theme = Theme,
        refresh_timer = RefreshTimer,
        mpv_timer = MpvTimer
    }}.

handle_call(show, _From, State = #state{window = undefined}) ->
    self() ! build_ui,
    {reply, ok, State#state{show_requested = true}};
handle_call(show, _From, State) ->
    Reply = ui_config(mpv_window, [{show, true}]),
    {reply, Reply, poll_listening(render_listening(State#state{show_requested = true}))};
handle_call(close, _From, State) ->
    _ = ui_config(mpv_window, [{show, false}]),
    {reply, ok, leave_listening(State#state{show_requested = false})};
handle_call(status, _From, State) ->
    Ui = case {State#state.window, State#state.show_requested} of
        {undefined, _} -> waiting;
        {_, true} -> ready;
        {_, false} -> hidden
    end,
    {reply, #{ui => Ui, window => State#state.window,
              show_requested => State#state.show_requested,
              last_ui_error => State#state.last_ui_error,
              ui_retry_pending => State#state.ui_retry =/= undefined,
              mpv_connected => State#state.ipc =/= undefined,
              playback_state => State#state.playback_state,
              last_mpv_errors => State#state.mpv_errors}, State};
handle_call(stop_mpv, _From, State) ->
    {Reply, State1} = stop_playback(State),
    {reply, Reply, State1};
handle_call(restart_mpv, _From, State) ->
    {Reply, State1} = restart_backend(State),
    {reply, Reply, State1};
handle_call({set_layout, Layout}, _From, State) ->
    save_layout(Layout),
    {reply, ok, change_layout(Layout, State)};
handle_call(reload_layout, _From, State) ->
    {reply, apply_layout(State#state.layout), State};
handle_call({set_theme, Theme}, _From, State) ->
    save_theme(Theme),
    Reply = apply_mpv_theme(Theme),
    {reply, Reply, State#state{theme = Theme}};
handle_call(reload_theme, _From, State) ->
    {reply, apply_mpv_theme(State#state.theme), State};
handle_call(_Request, _From, State) ->
    {reply, {error, unsupported_call}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(build_ui, State = #state{window = undefined}) ->
    case build_ui(State#state.layout, State#state.show_requested) of
        {ok, Window} ->
            cancel_timer(State#state.ui_retry),
            demonitor_ref(State#state.ui_monitor),
            ReadyState = State#state{
                window = Window,
                ui_monitor = monitor_registered_process(gtkgs),
                ui_retry = undefined,
                last_ui_error = undefined
            },
            ?LOG_NOTICE("ERM media UI initialized (shown=~p)", [ReadyState#state.show_requested]),
            _ = apply_mpv_theme(ReadyState#state.theme),
            _ = apply_layout(ReadyState#state.layout),
            render_visual_scene(ReadyState),
            _ = refresh_playlist(ReadyState),
            {noreply, poll_listening(render_listening(ReadyState))};
        {retry, Reason} ->
            {noreply, retry_ui(Reason, State)};
        {error, Reason} ->
            {noreply, retry_ui(Reason, State)}
    end;
handle_info(build_ui, State) ->
    {noreply, State};
handle_info(connect_mpv, State = #state{ipc = undefined}) ->
    case safe_mpv_connect(ipc_path()) of
        {ok, Ipc} ->
            cancel_timer(State#state.mpv_timer),
            demonitor_ipc(State#state.ipc_monitor),
            ?LOG_INFO("Connected to existing MPV IPC at ~ts without touching playback", [ipc_path()]),
            ConnectedState = State#state{
                ipc = Ipc,
                ipc_monitor = monitor_ipc(Ipc),
                mpv_timer = undefined,
                mpv_retry_ms = ?MPV_RETRY_MS,
                mpv_errors = maps:remove(connect, State#state.mpv_errors)
            },
            %% Reconstruct UI state from the already-running MPV process. Do
            %% not load, seek, pause, or otherwise recover playback here: an
            %% OTP application restart is only a controller/UI restart.
            {noreply, refresh_mpv_status(ConnectedState)};
        {error, Reason} ->
            Delay = State#state.mpv_retry_ms,
            Timer = replace_timer(State#state.mpv_timer, Delay, connect_mpv),
            FailedState = report_mpv_error(connect, Reason, State),
            {noreply, FailedState#state{
                mpv_timer = Timer,
                mpv_retry_ms = erlang:min(Delay * 2, ?MPV_RETRY_MAX_MS)
            }}
    end;
handle_info(connect_mpv, State) ->
    {noreply, State#state{mpv_timer = undefined}};
handle_info(refresh_playlist, State0) ->
    %% MPV is authoritative for automatic progression. Sync its path into the
    %% logical playlist before moving the native GtkListBox highlight.
    State1 = refresh_mpv_status(State0),
    _ = refresh_playlist(State1),
    Timer = replace_timer(State1#state.refresh_timer, ?REFRESH_MS, refresh_playlist),
    {noreply, poll_listening(resize_listening(State1#state{refresh_timer = Timer}))};
handle_info({mpv, status, Status}, State) when is_map(Status) ->
    {noreply, apply_playback_status(Status, State)};
handle_info({mpv, disconnected, Reason}, State) ->
    {noreply, mark_mpv_disconnected(Reason, State)};
handle_info(
    {'DOWN', MonitorRef, process, Ipc, Reason},
    State = #state{ipc = Ipc, ipc_monitor = MonitorRef}
) ->
    {noreply, mark_mpv_disconnected({ipc_process_down, Reason}, State)};
handle_info(
    {'DOWN', MonitorRef, port, Ipc, Reason},
    State = #state{ipc = Ipc, ipc_monitor = MonitorRef}
) ->
    {noreply, mark_mpv_disconnected({ipc_port_down, Reason}, State)};
handle_info(
    {'DOWN', MonitorRef, process, _GtkgsPid, Reason},
    State = #state{ui_monitor = MonitorRef}
) ->
    ?LOG_WARNING("gtkgs media UI transport stopped: ~p", [Reason]),
    Timer = replace_timer(State#state.ui_retry, ?UI_RETRY_MS, build_ui),
    {noreply, leave_listening(State#state{
        window = undefined,
        ui_monitor = undefined,
        ui_retry = Timer
    })};
%% DJ controls run outside the UI server, including startup and capture setup.
handle_info({gtkgs, Button, click, _, _}, State = #state{layout=listening,show_requested=true,window=W})
  when W =/= undefined, (Button =:= dj_scene_prev orelse Button =:= dj_scene_next) ->
    Direction = case Button of dj_scene_prev -> -1; dj_scene_next -> 1 end,
    Count = tuple_size(visual_scenes()),
    Scene = (State#state.visual_scene + Direction + Count) rem Count,
    Next = State#state{visual_scene=Scene},
    render_visual_scene(Next),
    {noreply,Next};
handle_info({gtkgs, dj_request_button, click, _Data, _Args}, State) ->
    {noreply, submit_dj_request(State)};
handle_info({gtkgs, dj_request_entry, keypress, _Data, ['Return', _Text]}, State) ->
    {noreply, submit_dj_request(State)};
handle_info({gtkgs, dj_voice_settings, click, _, _},
            State = #state{layout = listening, show_requested = true, window = Window})
  when Window =/= undefined ->
    Player = self(),
    spawn(fun() ->
        case safe_apply_quiet(whisper_trigger_ui, show_settings, []) of
            {error, Reason} -> Player ! {voice_settings_error, Window, Reason};
            _ -> ok
        end
    end),
    {noreply, State};
handle_info({voice_settings_error, Window, Reason},
            State = #state{layout = listening, show_requested = true, window = Window}) ->
    ?LOG_WARNING("Could not open voice settings: ~p", [Reason]),
    Message = "Could not open Voice settings. Check the ERM desktop log.",
    update_status(Message),
    {noreply, State#state{dj_notice = Message}};
handle_info({gtkgs, dj_mic_button, click, _Data, _Args}, State) ->
    {noreply, dj_action(listen, [], State)};
handle_info({gtkgs, dj_auto_button, click, _Data, _Args}, State) ->
    Enabled = maps:get(enabled, State#state.dj_status, false),
    {noreply, dj_action(enable, [not Enabled], State)};
handle_info({dj_action_done, Token, Result}, State = #state{dj_action = {_, Ref, Token}}) ->
    demonitor_ref(Ref),
    {noreply, finish_dj_action(Result, State#state{dj_action = undefined})};
handle_info({dj_status, Token, Status}, State = #state{dj_poll = {_, Ref, Token}}) ->
    demonitor_ref(Ref),
    Next = State#state{dj_poll = undefined},
    case Status of
        Map when is_map(Map) ->
            %% Keep a submission error visible across idle polls. An external
            %% request can also start a new session before the next UI action.
            Prev = Next#state.dj_status,
            Changed = maps:is_key(last_request, Prev) andalso
                      maps:get(last_request, Map, undefined) =/= maps:get(last_request, Prev),
            Visible = case maps:get(busy, Map, false) orelse Changed of
                true -> Next#state{dj_notice = undefined};
                false -> Next
            end,
            refresh_dj_labels(Map, Visible),
            {noreply, render_listening(Visible#state{dj_status = Map})};
        _ when Next#state.dj_notice =:= undefined ->
            update_status("Waiting for the DJ session to respond…"),
            {noreply, Next};
        _ -> {noreply, Next}
    end;
handle_info({dj_catalog_status, Token, Status}, State = #state{catalog_poll = {_, Ref, Token}}) ->
    demonitor_ref(Ref),
    case State of
        #state{layout = listening, show_requested = true, window = W} when W =/= undefined ->
            Text = catalog_progress(Status),
            _ = ui_config(dj_catalog_status, [{text, Text}, {show, Text =/= <<>>}]);
        _ -> ok
    end,
    {noreply, State#state{catalog_poll = undefined}};
handle_info({dj_mic_level, Ref, Level},
            State = #state{layout = listening, show_requested = true, window = W,
                           dj_status = #{phase := listening, mic_ref := Ref} = DJ})
  when W =/= undefined, is_reference(Ref), is_number(Level), Level >= 0, Level =< 1 ->
    {noreply, render_mic(State#state{dj_status = DJ#{mic_level => Level}})};
%% Beats can arrive after a seek, scene rebuild, or close. The clock identity
%% and the current MPV anchor both have to agree before a pulse reaches GTK.
handle_info({dj_beat, Pid, Media, At, Strength},
            S=#state{beat_sync={Pid,Media,Pos,Rate,Stamp}, playback_state=playing,
                     layout=listening, show_requested=true, window=W})
    when W =/= undefined, is_integer(At), is_number(Strength), Strength > 0, Strength =< 1 ->
    Age = erlang:monotonic_time(millisecond)-Stamp,
    Offset = (At-Pos)/Rate-Age,
    case Age >= 0 andalso Age =< 1800 andalso Offset >= -110 andalso Offset =< 35 of
        true -> _ = ui_config(dj_now,[{orbit_pulse,Strength}]);
        false -> ok
    end,
    {noreply,S};
handle_info({'EXIT',Pid,_}, S=#state{beat_sync={Pid,_,_,_,_}}) ->
    {noreply,S#state{beat_sync=undefined}};
handle_info({dj_cover, Token, Result}, State = #state{cover_worker = {_, Ref, Token}}) ->
    demonitor_ref(Ref),
    {noreply, show_cover(Result, State#state{cover_worker = undefined})};
handle_info({'DOWN', Ref, process, _, _}, State = #state{cover_worker = {_, Ref, _}}) ->
    {noreply, State#state{cover_worker = undefined}};
handle_info({'DOWN', Ref, process, _, _}, State = #state{catalog_poll = {_, Ref, _}}) ->
    {noreply, State#state{catalog_poll = undefined}};
handle_info({'DOWN', Ref, process, _, Reason}, State = #state{dj_action = {_, Ref, _}}) ->
    ?LOG_WARNING("DJ UI action stopped: ~p", [Reason]),
    {noreply, finish_dj_action({error,worker_stopped}, State#state{dj_action = undefined})};
handle_info({'DOWN', Ref, process, _, _}, State = #state{dj_poll = {_, Ref, _}}) ->
    {noreply, State#state{dj_poll = undefined}};
handle_info({gtkgs, play_button, click, _Data, _Args}, State = #state{layout = listening}) ->
    {noreply, dj_action(toggle, [], State)};
handle_info({gtkgs, next_button, click, _Data, _Args}, State = #state{layout = listening}) ->
    {noreply, dj_action(next, [], State)};
handle_info({gtkgs, previous_button, click, _Data, _Args}, State = #state{layout = listening}) ->
    {noreply, dj_action(previous, [], State)};
%% Transport controls.
handle_info({gtkgs, previous_button, click, _Data, _Args}, State) ->
    %% Peek first and only advance playlist state after MPV confirms the load.
    %% This keeps playlist progression aligned when a media load fails.
    {noreply, play_selected(safe_playlist(peek_prev), State)};
handle_info({gtkgs, play_button, click, _Data, _Args}, State) ->
    {noreply, play_or_recover(State)};
handle_info({gtkgs, next_button, click, _Data, _Args}, State) ->
    %% Peek first and only advance playlist state after MPV confirms the load.
    {noreply, play_selected(safe_playlist(peek_next), State)};
%% Playlist and library actions.
handle_info({gtkgs, playlist_list, select, _Data, [Index, _Text, true]}, State) when
    is_integer(Index), Index >= 0
->
    %% A listbox selection is a request to jump to that logical playlist
    %% position. Do not load the selected file as a singleton: doing so replaces
    %% MPV's queue, loses progression, and lets later playlist synchronisation
    %% collapse the logical playlist to one item.
    {noreply, play_playlist_index(Index, State)};
handle_info({gtkgs, like_button, click, _Data, _Args}, State) ->
    case safe_playlist(toggle_like_current) of
        {error, Reason} ->
            update_status(io_lib:format("Could not update favourite: ~p", [Reason]));
        _ ->
            _ = refresh_playlist(State)
    end,
    {noreply, State};
handle_info({gtkgs, share_button, click, _Data, _Args}, State) ->
    share_current(State),
    {noreply, State};
handle_info({gtkgs, ipfs_button, click, _Data, _Args}, State) ->
    add_current_to_ipfs(State),
    {noreply, State};
handle_info({gtkgs, rescan_button, click, _Data, _Args}, State) ->
    case safe_playlist(rescan_all) of
        {error, Reason} ->
            update_status(io_lib:format("Playlist rescan failed: ~p", [Reason]));
        _ ->
            _ = refresh_playlist(State),
            update_status("Playlist rescan complete")
    end,
    {noreply, State};
handle_info({gtkgs, random_all_button, click, _Data, _Args}, State) ->
    {noreply, randomize_playlist(track, State)};
handle_info({gtkgs, random_album_button, click, _Data, _Args}, State) ->
    {noreply, randomize_playlist(album, State)};
handle_info({gtkgs, random_artist_button, click, _Data, _Args}, State) ->
    {noreply, randomize_playlist(artist, State)};
handle_info({gtkgs, random_genre_button, click, _Data, _Args}, State) ->
    {noreply, randomize_playlist(genre, State)};
handle_info({gtkgs, random_latest_button, click, _Data, _Args}, State) ->
    {noreply, randomize_playlist(latest, State)};
handle_info({gtkgs, random_directory_button, click, _Data, _Args}, State) ->
    {noreply, randomize_playlist(directory, State)};
handle_info({gtkgs, clear_button, click, _Data, _Args}, State) ->
    case safe_playlist(clear) of
        {error, Reason} ->
            update_status(io_lib:format("Could not clear playlist: ~p", [Reason]));
        _ ->
            _ = refresh_playlist(State),
            update_status("Playlist cleared")
    end,
    {noreply, State};
handle_info({gtkgs, add_folder_button, click, _Data, _Args}, State) ->
    add_folder_from_entry(State),
    {noreply, State};
handle_info({gtkgs, folder_entry, keypress, _Data, ['Return', _Text]}, State) ->
    add_folder_from_entry(State),
    {noreply, State};
%% Continuous controls. Programmatic GTK changes are suppressed natively, so
%% MPV status updates do not feed back into seek commands.
handle_info({gtkgs, seek_scale, change, _Data, [#{value := Value}]}, State) when
    is_number(Value)
->
    Percent = clamp(float(Value) / 10.0, 0.0, 100.0),
    Timer = replace_tagged_timer(
        State#state.seek_timer,
        ?SEEK_DEBOUNCE_MS,
        apply_seek
    ),
    {noreply, stop_visual_beats(State#state{seek_timer = Timer, pending_seek = Percent})};
handle_info({gtkgs, volume_scale, change, _Data, [#{value := Value}]}, State) when
    is_number(Value)
->
    Volume = clamp(round(Value), 0, 100),
    _ = ui_config(volume_value, [{text, volume_text(Volume)}]),
    Timer = replace_tagged_timer(
        State#state.volume_timer,
        ?VOLUME_DEBOUNCE_MS,
        apply_volume
    ),
    {noreply, State#state{
        volume = Volume,
        volume_timer = Timer,
        pending_volume = Volume
    }};
handle_info(
    {apply_seek, Token},
    State = #state{seek_timer = {_TimerRef, Token}, pending_seek = Percent}
) when is_number(Percent) ->
    NextState = mpv_action(seek_percent, [Percent], State),
    {noreply, NextState#state{seek_timer = undefined, pending_seek = undefined}};
handle_info({apply_seek, _StaleToken}, State) ->
    {noreply, State};
handle_info(
    {apply_volume, Token},
    State = #state{volume_timer = {_TimerRef, Token}, pending_volume = Volume}
) when is_integer(Volume) ->
    NextState = mpv_action(set_volume, [Volume], State),
    {noreply, NextState#state{volume_timer = undefined, pending_volume = undefined}};
handle_info({apply_volume, _StaleToken}, State) ->
    {noreply, State};
handle_info({gtkgs, layout_classic_button, click, _Data, _Args}, State) ->
    save_layout(classic),
    {noreply, change_layout(classic, State)};
handle_info({gtkgs, layout_compact_button, click, _Data, _Args}, State) ->
    save_layout(compact),
    {noreply, change_layout(compact, State)};
handle_info({gtkgs, layout_playlist_button, click, _Data, _Args}, State) ->
    save_layout(playlist),
    {noreply, change_layout(playlist, State)};
handle_info({gtkgs, stop_button, click, _Data, _Args}, State) ->
    {_Reply, State1} = stop_playback(State),
    {noreply, State1};
handle_info({gtkgs, restart_backend_button, click, _Data, _Args}, State) ->
    {_Reply, State1} = restart_backend(State),
    {noreply, State1};
handle_info({gtkgs, close_button, click, _Data, _Args}, State) ->
    _ = ui_config(mpv_window, [{show, false}]),
    {noreply, leave_listening(State#state{show_requested = false})};
handle_info({gtkgs, mpv_window, destroy, _Data, _Args}, State) ->
    {noreply, leave_listening(State#state{window = undefined, show_requested = false})};
handle_info({gtkgs, _Object, _Event, _Data, _Args}, State) ->
    {noreply, State};
handle_info(_Message, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    cancel_timer(State#state.ui_retry),
    cancel_timer(State#state.refresh_timer),
    cancel_timer(State#state.mpv_timer),
    cancel_timer(State#state.seek_timer),
    cancel_timer(State#state.volume_timer),
    demonitor_ref(State#state.ui_monitor),
    demonitor_ipc(State#state.ipc_monitor),
    stop_ui_worker(State#state.dj_action),
    stop_ui_worker(State#state.dj_poll),
    stop_ui_worker(State#state.catalog_poll),
    stop_ui_worker(State#state.cover_worker),
    _ = stop_visual_beats(State),
    case State#state.window of
        undefined -> ok;
        _ -> best_effort(fun() -> gtkgs:destroy(mpv_window) end)
    end,
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

init_logging() ->
    _ = erm_log:ensure_handler(),
    erm_log:set_process_domain(?LOG_DOMAIN).

%%%===================================================================
%%% GTK UI
%%%===================================================================

build_ui(Layout, Show) ->
    case {whereis(gtkgs), whereis(gtknode4)} of
        {undefined, _} ->
            {retry, gtk_startup_reason()};
        {_, undefined} ->
            {retry, gtknode4_not_started};
        {Gtkgs, _Controller} ->
            case safe_gtknode4_ready() of
                ok -> create_ui_tree(Gtkgs, Layout, Show);
                {error, Reason} -> {retry, Reason}
            end
    end.

create_ui_tree(Gtkgs, Layout, Show) ->
    Tree0 =
        case load_player_tree(Layout) of
            {ok, LoadedTree} ->
                LoadedTree;
            {error, TreeReason} ->
                %% Missing resource files must not trap the media UI in a
                %% one-second retry loop. Use a small built-in fallback so the
                %% player still comes up, while the real layout remains
                %% editable under priv/erm_mpv/layouts/player.term.
                ?LOG_WARNING(
                    "ERM MPV player layout resource unavailable; using built-in fallback: ~p",
                    [TreeReason]
                ),
                builtin_player_tree(Layout)
        end,
    %% A close request can arrive while the C-node is still starting. Apply
    %% its visibility before native creation, otherwise a later retry opens
    %% the window again (and can briefly flash even if hidden afterwards).
    Tree = player_tree_visibility(Tree0, Show),
    try gtkgs:create_tree(Gtkgs, Tree) of
        {ok, [Window]} -> {ok, Window};
        {error, CreateReason} -> {error, CreateReason};
        Other -> {error, {unexpected_create_tree_reply, Other}}
    catch
        Class:ExceptionReason:Stacktrace ->
            {error, {create_tree_failed, Class, ExceptionReason, Stacktrace}}
    end.

player_tree_visibility(Tree, Show) ->
    [case Node of
         {window, mpv_window, Options, Children} when is_list(Options) ->
             {window, mpv_window, lists:keystore(show, 1, Options, {show, Show}), Children};
         _ -> Node
     end || Node <- Tree].

retry_ui(Reason, State) ->
    case Reason =:= State#state.last_ui_error of
        true -> ok;
        false ->
            ?LOG_WARNING(
                "ERM media UI waiting: ~p. Inspect erm_mpv:status() and erm_sup:optional_status().",
                [Reason])
    end,
    Timer = replace_timer(State#state.ui_retry, ?UI_RETRY_MS, build_ui),
    State#state{ui_retry = Timer, last_ui_error = Reason}.

gtk_startup_reason() ->
    Config = gtk_config(),
    case {maps:get(enabled, Config, false), maps:get(mode, Config, local_cnode), node()} of
        {false, _, _} -> gtknode4_disabled;
        {true, local_cnode, nonode@nohost} -> erlang_distribution_not_started;
        _ -> gtkgs_not_started
    end.

gtk_config() ->
    case application:get_env(erm, gtknode4, #{}) of
        Map when is_map(Map) -> Map;
        List when is_list(List) ->
            try maps:from_list(List) catch _:_ -> #{} end;
        _ -> #{}
    end.

ui_runtime_status() ->
    Config = gtk_config(),
    #{node => node(),
      media_enabled => application:get_env(erm, media_enabled, auto),
      display => os:getenv("DISPLAY"),
      wayland_display => os:getenv("WAYLAND_DISPLAY"),
      gtknode4_enabled => maps:get(enabled, Config, false),
      gtknode4_mode => maps:get(mode, Config, local_cnode),
      gtkgs => whereis(gtkgs),
      gtknode4 => process_status(gtknode4),
      gtknode4_port => process_status(gtknode4_port),
      startup_blocker => case whereis(gtkgs) of
          undefined -> gtk_startup_reason();
          _ -> undefined
      end}.

process_status(Name) ->
    case whereis(Name) of
        undefined -> not_started;
        Pid ->
            try gen_server:call(Pid, status, 500) of
                Result -> Result
            catch exit:Reason -> {unavailable, Reason}
            end
    end.

builtin_listening_tree() ->
    [
    {window, mpv_window,
        [{title, "ERM · Listen"}, {width, 960}, {height, 700},
         {min_width, 320}, {min_height, 360}, {show, true},
         {wm_class, "erm_mpv"}, {wm_instance, "erm_mpv"},
         {window_role, "erm_mpv_player"}, {class, "erm_mpv dj-window"}],
        [
            {scrolled, listening_scroll,
                [{orient, vertical}, {hscroll, automatic}, {vscroll, automatic},
                 {hexpand, true}, {vexpand, true}, {class, "dj-scroll"}],
                [
                    {frame, player_root,
                        [{orient, vertical}, {align, fill}, {valign, fill},
                         {hexpand, true}, {vexpand, true}, {class, "dj-root"}],
                        [
                            {frame, dj_header,
                                [{orient, horizontal}, {spacing, 8}, {class, "dj-header"}],
                                [
                                    {label, title_label,
                                        [{text, "ERM / LISTEN"}, {align, start},
                                         {hexpand, true}, {class, "dj-wordmark"}]},
                                    {button, dj_voice_settings,
                                        [{icon_name, "preferences-system-symbolic"}, {icon_size, 20},
                                         {min_width, 44}, {min_height, 44},
                                         {accessible_label, "Voice settings"},
                                         {accessible_description, "Configure Whisper and wake words."},
                                         {tooltip, "Voice settings — Configure Whisper and wake words"},
                                         {class, "dj-pill dj-icon-button"}]},
                                    {button, dj_auto_button,
                                        [{icon_name, "media-playlist-repeat-symbolic"}, {icon_size, 20},
                                         {min_width, 44}, {min_height, 44},
                                         {accessible_label, "Enable automatic DJ"},
                                         {accessible_description, "Automatic DJ is off. Let the DJ keep choosing music."},
                                         {tooltip, "Enable automatic DJ — Keep choosing music"},
                                         {class, "dj-pill dj-icon-button"}]}
                                ]},
                            {frame, dj_now,
                                [{orient, vertical}, {spacing, 14}, {orbit_field, true}, {orbit_scene, 0},
                                 {hexpand, true}, {vexpand, true}, {class, "dj-now"}],
                                [
                                    {frame, dj_record,
                                        [{orient, vertical}, {spacing, 14}, {valign, center}, {hexpand, true}],
                                        [
                                            {frame, dj_sleeve_row,
                                                [{orient, horizontal}, {homogeneous, true}, {spacing, 8},
                                                 {hexpand, true}, {valign, center}],
                                                [
                                                    {frame, dj_sleeve,
                                                        [{orient, vertical}, {align, center}, {valign, center}],
                                                        [
                                                            {picture, dj_cover,
                                                                [{show, false}, {width, 136}, {height, 136},
                                                                 {tooltip, "Album artwork"}, {class, "dj-cover"}]},
                                                            {label, dj_orbit,
                                                                [{text, ""}, {width, 136}, {height, 136},
                                                                 {tooltip, "Album artwork unavailable"}, {class, "dj-orbit"}]}
                                                        ]},
                                                    {frame, dj_scene_viewport,
                                                        [{show, true}, {min_height, 136}, {hexpand, true},
                                                         {class, "dj-scene-viewport"}], []}
                                                ]},
                                            {frame, dj_identity,
                                                [{orient, vertical}, {spacing, 3}, {valign, center}, {hexpand, true}, {class, "dj-identity"}],
                                                [
                                                    {label, playback_detail,
                                                        [{text, "Ready"}, {align, fill}, {class, "dj-kicker"}]},
                                                    {label, now_playing,
                                                        [{text, "Choose music"}, {align, fill}, {wrap, true},
                                                         {width_chars, 1}, {class, "dj-title"}]},
                                                    {label, dj_artist,
                                                        [{text, ""}, {align, fill}, {wrap, true},
                                                         {width_chars, 1}, {class, "dj-artist"}]},
                                                    {label, dj_album,
                                                        [{text, ""}, {show, false}, {align, fill}, {wrap, true},
                                                         {width_chars, 1}, {class, "dj-album"}]},
                                                    {label, dj_track_detail,
                                                        [{text, ""}, {align, fill}, {wrap, true},
                                                         {width_chars, 1}, {class, "dj-metadata"}]},
                                                    {label, dj_format,
                                                        [{text, ""}, {show, false}, {align, fill}, {wrap, true},
                                                         {width_chars, 1}, {class, "dj-format"}]}
                                                ]}
                                        ]},
                                    {frame, dj_clearance,
                                        [{orient, vertical}, {valign, 'end'}, {hexpand, true}],
                                        [
                                            {frame, dj_scene_controls,
                                                [{orient, horizontal}, {align, center}, {class, "dj-scenes"}],
                                                [
                                                    {button, dj_scene_prev,
                                                        [{icon_name, "pan-start-symbolic"}, {icon_size, 18},
                                                         {min_width, 44}, {min_height, 44},
                                                         {accessible_label, "Previous visualization"},
                                                         {accessible_description, "Show the previous visualization style."},
                                                         {tooltip, "Previous visualization"}, {class, "dj-scene-button"}]},
                                                    {label, dj_scene_name,
                                                        [{text, "Orbit"}, {width_chars, 6}, {align, center},
                                                         {class, "dj-scene-name"}]},
                                                    {button, dj_scene_next,
                                                        [{icon_name, "pan-end-symbolic"}, {icon_size, 18},
                                                         {min_width, 44}, {min_height, 44},
                                                         {accessible_label, "Next visualization"},
                                                         {accessible_description, "Show the next visualization style."},
                                                         {tooltip, "Next visualization"}, {class, "dj-scene-button"}]}
                                                ]}
                                        ]}
                                ]},
                            {frame, dj_progress,
                                [{orient, vertical}, {class, "dj-progress"}],
                                [
                                    {scale, seek_scale,
                                        [{orient, horizontal}, {min, 0}, {max, 1000}, {step, 1},
                                         {value, 0}, {draw_value, false}, {min_height, 32}, {hexpand, true},
                                         {accessible_label, "Playback position"},
                                         {tooltip, "Playback position"}, {class, "dj-scale"}]},
                                    {frame, dj_times,
                                        [{orient, horizontal}],
                                        [
                                            {label, elapsed_label,
                                                [{text, "0:00"}, {align, start}, {hexpand, true}, {class, "dj-time"}]},
                                            {label, duration_label,
                                                [{text, "0:00"}, {align, 'end'}, {class, "dj-time"}]}
                                        ]}
                                ]},
                            {frame, dj_controls,
                                [{orient, vertical}, {spacing, 10}, {class, "dj-controls"}],
                                [
                                    {frame, dj_transport,
                                        [{orient, horizontal}, {align, center}, {spacing, 10}, {class, "dj-transport"}],
                                        [
                                            {button, dj_mic_button,
                                                [{icon_name, "audio-input-microphone-symbolic"}, {icon_size, 22},
                                                 {min_width, 50}, {min_height, 50}, {valign, center},
                                                 {accessible_label, "Talk"},
                                                 {accessible_description, "Record one music request. Activate again to cancel."},
                                                 {tooltip, "Talk — Record one music request"},
                                                 {class, "dj-button dj-icon-button dj-mic"}]},
                                            {button, previous_button,
                                                [{icon_name, "media-skip-backward-symbolic"}, {icon_size, 18},
                                                 {min_width, 40}, {min_height, 40}, {valign, center}, {enable, false},
                                                 {accessible_label, "Previous track"},
                                                 {accessible_description, "No previous track in this listening session yet."},
                                                 {tooltip, "Previous track — No playback history yet"},
                                                 {class, "dj-button dj-icon-button dj-previous"}]},
                                            {button, play_button,
                                                [{icon_name, "media-playback-start-symbolic"}, {icon_size, 26},
                                                 {min_width, 58}, {min_height, 54}, {valign, center},
                                                 {accessible_label, "Play"},
                                                 {accessible_description, "Start or resume music playback."},
                                                 {tooltip, "Play — Start or resume music"},
                                                 {class, "dj-button dj-icon-button dj-primary"}]},
                                            {button, next_button,
                                                [{icon_name, "media-skip-forward-symbolic"}, {icon_size, 22},
                                                 {min_width, 50}, {min_height, 50}, {valign, center},
                                                 {accessible_label, "Next track"},
                                                 {accessible_description, "Choose the next matching track."},
                                                 {tooltip, "Next track — Choose the next matching track"},
                                                 {class, "dj-button dj-icon-button"}]}
                                        ]},
                                    {frame, dj_request,
                                        [{orient, horizontal}, {spacing, 8}, {hexpand, true}, {class, "dj-request"}],
                                        [
                                            {entry, dj_request_entry,
                                                [{text, ""}, {placeholder, "Try a mood, style, artist or 'more like this'"},
                                                 {width_chars, 1}, {min_height, 44}, {hexpand, true},
                                                 {accessible_label, "Music request"},
                                                 {tooltip, "Type a music request and press Enter"}, {class, "dj-entry"}]},
                                            {button, dj_request_button,
                                                [{icon_name, "go-next-symbolic"}, {icon_size, 20},
                                                 {min_width, 44}, {min_height, 44},
                                                 {accessible_label, "Send music request"},
                                                 {accessible_description, "Find music matching the typed request."},
                                                 {tooltip, "Send music request"}, {class, "dj-button dj-icon-button"}]}
                                        ]},
                                    {frame, dj_volume,
                                        [{orient, horizontal}, {spacing, 10}, {class, "dj-volume"}],
                                        [
                                            {label, volume_label, [{text, "Volume"}, {class, "dj-muted"}]},
                                            {scale, volume_scale,
                                                [{orient, horizontal}, {min, 0}, {max, 100}, {step, 1},
                                                 {value, 50}, {draw_value, false}, {min_height, 36}, {hexpand, true},
                                                 {accessible_label, "Playback volume"},
                                                 {tooltip, "Playback volume"}, {class, "dj-scale dj-volume-scale"}]},
                                            {label, volume_value,
                                                [{text, "50%"}, {width_chars, 4}, {class, "dj-time"}]}
                                        ]}
                                ]},
                            {frame, dj_feedback,
                                [{orient, vertical}, {spacing, 4}, {class, "dj-feedback"}],
                                [
                                    {label, status_label,
                                        [{text, ""}, {align, fill}, {wrap, true}, {width_chars, 1},
                                         {class, "dj-status"}]},
                                    {label, dj_catalog_status,
                                        [{text, ""}, {show, false}, {align, fill}, {wrap, true},
                                         {width_chars, 1}, {class, "dj-muted"}]}
                                ]}
                        ]}
                ]}
        ]}
].

builtin_player_tree(listening) ->
    builtin_listening_tree();
builtin_player_tree(_) ->
    [
        {window, mpv_window,
            [
                {title, ?APP_TITLE},
                {width, 1000},
                {height, 560},
                {min_width, 560},
                {min_height, 340},
                {show, true},
                {wm_class, "erm_mpv"},
                {wm_instance, "erm_mpv"},
                {window_role, "erm_mpv_player"},
                {class, "erm_mpv cp-window"}
            ],
            [
                {frame, player_root,
                    [
                        {orient, vertical},
                        {spacing, 3},
                        {margin, 6},
                        {hexpand, true},
                        {vexpand, true},
                        {class, "cp-root"}
                    ],
                    [
                        {frame, top_strip,
                            [
                                {orient, horizontal},
                                {spacing, 4},
                                {height, 28},
                                {hexpand, true},
                                {vexpand, false},
                                {class, "cp-panel cp-top-strip"}
                            ],
                            [
                                {label, title_label, [
                                    {text, "ERM Media"},
                                    {class, "cp-title"},
                                    {width_chars, 12},
                                    {valign, center}
                                ]},
                                {label, playback_detail, [
                                    {text, "MPV connecting…"},
                                    {class, "cp-status"},
                                    {width_chars, 22},
                                    {valign, center}
                                ]},
                                {label, top_spacer, [{text, ""}, {hexpand, true}, {vexpand, false}]},
                                {button, layout_classic_button, [
                                    {label, "Classic"},
                                    {min_height, 24},
                                    {min_width, 72},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-layout-button"}
                                ]},
                                {button, layout_compact_button, [
                                    {label, "Compact"},
                                    {min_height, 24},
                                    {min_width, 76},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-layout-button"}
                                ]},
                                {button, layout_playlist_button, [
                                    {label, "Playlist"},
                                    {min_height, 24},
                                    {min_width, 76},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-layout-button"}
                                ]}
                            ]},
                        {frame, now_playing_strip,
                            [
                                {orient, horizontal},
                                {spacing, 4},
                                {height, 24},
                                {hexpand, true},
                                {vexpand, false},
                                {class, "cp-panel cp-now-strip"}
                            ],
                            [
                                {label, now_playing, [
                                    {text, "Nothing playing"},
                                    {class, "cp-now-playing"},
                                    {hexpand, true},
                                    {vexpand, false},
                                    {valign, center}
                                ]}
                            ]},
                        {frame, control_strip,
                            [
                                {orient, horizontal},
                                {spacing, 4},
                                {height, 38},
                                {hexpand, true},
                                {vexpand, false},
                                {class, "cp-control-strip"}
                            ],
                            [
                                {button, previous_button, [
                                    {label, "⏮"},
                                    {min_height, 28},
                                    {min_width, 38},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-button cp-transport"}
                                ]},
                                {button, play_button, [
                                    {label, "⏯"},
                                    {min_height, 32},
                                    {min_width, 50},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-button-primary cp-transport"}
                                ]},
                                {button, next_button, [
                                    {label, "⏭"},
                                    {min_height, 28},
                                    {min_width, 38},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-button cp-transport"}
                                ]},
                                {label, elapsed_label, [
                                    {text, "0:00"},
                                    {width_chars, 6},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-time"}
                                ]},
                                {scale, seek_scale, [
                                    {orient, horizontal},
                                    {min, 0},
                                    {max, 1000},
                                    {step, 1},
                                    {value, 0},
                                    {height, 22},
                                    {hexpand, true},
                                    {vexpand, false},
                                    {valign, center},
                                    {draw_value, false},
                                    {class, "cp-seek"}
                                ]},
                                {label, duration_label, [
                                    {text, "0:00"},
                                    {width_chars, 6},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-time"}
                                ]},
                                {label, volume_label, [
                                    {text, "Vol"},
                                    {width_chars, 4},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-dim"}
                                ]},
                                {scale, volume_scale, [
                                    {orient, horizontal},
                                    {min, 0},
                                    {max, 100},
                                    {step, 1},
                                    {value, ?DEFAULT_VOLUME},
                                    {width, 120},
                                    {height, 22},
                                    {vexpand, false},
                                    {valign, center},
                                    {draw_value, false},
                                    {class, "cp-volume"}
                                ]},
                                {label, volume_value, [
                                    {text, volume_text(?DEFAULT_VOLUME)},
                                    {width_chars, 5},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-time"}
                                ]}
                            ]},
                        {frame, utility_row,
                            [
                                {orient, horizontal},
                                {spacing, 4},
                                {height, 30},
                                {hexpand, true},
                                {vexpand, false},
                                {class, "cp-utility-strip"}
                            ],
                            [
                                {button, like_button, [
                                    {label, "☆"},
                                    {min_height, 24},
                                    {min_width, 38},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-button"}
                                ]},
                                {button, ipfs_button, [
                                    {label, "IPFS"},
                                    {min_height, 24},
                                    {min_width, 50},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-button"}
                                ]},
                                {button, share_button, [
                                    {label, "Share"},
                                    {min_height, 24},
                                    {min_width, 58},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-button"}
                                ]},
                                {button, clear_button, [
                                    {label, "Clear"},
                                    {min_height, 24},
                                    {min_width, 54},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-button"}
                                ]},
                                {label, utility_spacer, [
                                    {text, ""}, {hexpand, true}, {vexpand, false}
                                ]},
                                {button, close_button, [
                                    {label, "Hide"},
                                    {min_height, 24},
                                    {min_width, 54},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-button"}
                                ]}
                            ]},
                        {frame, body_row,
                            [
                                {orient, horizontal},
                                {spacing, 6},
                                {hexpand, true},
                                {vexpand, true},
                                {class, "cp-body-row"}
                            ],
                            [
                                {frame, playlist_panel,
                                    [
                                        {orient, vertical},
                                        {spacing, 3},
                                        {hexpand, true},
                                        {vexpand, true},
                                        {class, "cp-panel cp-playlist-panel"}
                                    ],
                                    [
                                        {label, playlist_heading, [
                                            {text, "Playlist"},
                                            {height, 20},
                                            {vexpand, false},
                                            {class, "cp-heading"}
                                        ]},
                                        {frame, randomize_row,
                                            [
                                                {orient, horizontal},
                                                {spacing, 3},
                                                {height, 38},
                                                {hexpand, true},
                                                {vexpand, false},
                                                {class, "cp-randomize-strip"}
                                            ],
                                            [
                                                {label, randomize_label, [
                                                    {text, "Mix"},
                                                    {width_chars, 4},
                                                    {valign, center},
                                                    {class, "cp-randomize-label"}
                                                ]},
                                                {button, random_all_button, [
                                                    {label, "All"},
                                                    {tooltip, "Shuffle all remaining tracks"},
                                                    {min_height, 32},
                                                    {min_width, 44},
                                                    {class, "cp-button cp-randomize-button"}
                                                ]},
                                                {button, random_album_button, [
                                                    {label, "Album"},
                                                    {tooltip,
                                                        "Shuffle remaining playlist by album"},
                                                    {min_height, 32},
                                                    {min_width, 56},
                                                    {class, "cp-button cp-randomize-button"}
                                                ]},
                                                {button, random_artist_button, [
                                                    {label, "Artist"},
                                                    {tooltip,
                                                        "Shuffle remaining playlist by artist"},
                                                    {min_height, 32},
                                                    {min_width, 56},
                                                    {class, "cp-button cp-randomize-button"}
                                                ]},
                                                {button, random_genre_button, [
                                                    {label, "Genre"},
                                                    {tooltip,
                                                        "Shuffle remaining playlist by genre"},
                                                    {min_height, 32},
                                                    {min_width, 56},
                                                    {class, "cp-button cp-randomize-button"}
                                                ]},
                                                {button, random_latest_button, [
                                                    {label, "New"},
                                                    {tooltip, "Prioritise newest remaining media"},
                                                    {min_height, 32},
                                                    {min_width, 48},
                                                    {class, "cp-button cp-randomize-button"}
                                                ]},
                                                {button, random_directory_button, [
                                                    {label, "Dir"},
                                                    {tooltip,
                                                        "Shuffle remaining playlist by directory"},
                                                    {min_height, 32},
                                                    {min_width, 44},
                                                    {class, "cp-button cp-randomize-button"}
                                                ]}
                                            ]},
                                        {listbox, playlist_list, [
                                            {items, []},
                                            {hexpand, true},
                                            {vexpand, true},
                                            {selection, single},
                                            {class, "cp-list"}
                                        ]}
                                    ]},
                                {frame, side_panel,
                                    [
                                        {orient, vertical},
                                        {spacing, 4},
                                        {width, 240},
                                        {min_width, 220},
                                        {vexpand, true},
                                        {class, "cp-panel cp-side-panel"}
                                    ],
                                    [
                                        {label, library_heading, [
                                            {text, "Library"},
                                            {height, 20},
                                            {vexpand, false},
                                            {class, "cp-heading"}
                                        ]},
                                        {entry, folder_entry, [
                                            {placeholder, "Music folder path"},
                                            {hexpand, true},
                                            {vexpand, false},
                                            {class, "cp-entry"}
                                        ]},
                                        {frame, library_button_row,
                                            [
                                                {orient, horizontal},
                                                {spacing, 4},
                                                {height, 28},
                                                {hexpand, true},
                                                {vexpand, false}
                                            ],
                                            [
                                                {button, add_folder_button, [
                                                    {label, "Add"},
                                                    {min_height, 24},
                                                    {min_width, 46},
                                                    {vexpand, false},
                                                    {valign, center},
                                                    {class, "cp-button"}
                                                ]},
                                                {button, rescan_button, [
                                                    {label, "Rescan"},
                                                    {min_height, 24},
                                                    {min_width, 62},
                                                    {vexpand, false},
                                                    {valign, center},
                                                    {class, "cp-button"}
                                                ]}
                                            ]}
                                    ]}
                            ]},
                        {frame, status_strip,
                            [
                                {orient, horizontal},
                                {height, 22},
                                {hexpand, true},
                                {vexpand, false},
                                {class, "cp-status-strip"}
                            ],
                            [
                                {label, status_label, [
                                    {text, "Ready"},
                                    {hexpand, true},
                                    {vexpand, false},
                                    {valign, center},
                                    {class, "cp-status-box"}
                                ]}
                            ]}
                    ]}
            ]}
    ].

apply_layout(listening) ->
    %% Natural wrapping and a vertical scroller keep controls usable at 320px.
    ok;
apply_layout(Layout) when Layout =:= listening; Layout =:= classic; Layout =:= compact; Layout =:= playlist ->
    case load_layout_rules(Layout) of
        {ok, Rules} ->
            apply_layout_rules(Rules),
            mark_layout_buttons(Layout),
            ok;
        {error, LoadReason} ->
            ?LOG_WARNING("Could not load ERM MPV layout ~p: ~p", [Layout, LoadReason]),
            apply_builtin_layout(Layout),
            mark_layout_buttons(Layout),
            {error, LoadReason}
    end.

apply_layout_rules(Rules) when is_list(Rules) ->
    lists:foreach(fun apply_layout_rule/1, Rules),
    ok.

apply_layout_rule({Widget, Options}) when is_atom(Widget), is_list(Options) ->
    _ = ui_config(Widget, Options),
    ok;
apply_layout_rule({comment, _Text}) ->
    ok;
apply_layout_rule(BadRule) ->
    ?LOG_WARNING("Ignoring bad ERM MPV layout rule: ~p", [BadRule]),
    ok.

%% Last-resort fallback only. The normal layout lives in
%% priv/erm_mpv/layouts/<layout>.term so UI iteration does not require editing
%% and recompiling erm_mpv.erl.
apply_builtin_layout(listening) ->
    ok;
apply_builtin_layout(classic) ->
    _ = ui_config(mpv_window, [{width, 1040}, {height, 620}]),
    _ = ui_config(now_playing_strip, [{show, true}]),
    _ = ui_config(utility_row, [{show, true}]),
    _ = ui_config(side_panel, [{show, true}]),
    ok;
apply_builtin_layout(compact) ->
    _ = ui_config(mpv_window, [{width, 860}, {height, 380}]),
    _ = ui_config(now_playing_strip, [{show, true}]),
    _ = ui_config(utility_row, [{show, true}]),
    _ = ui_config(side_panel, [{show, false}]),
    ok;
apply_builtin_layout(playlist) ->
    _ = ui_config(mpv_window, [{width, 900}, {height, 620}]),
    _ = ui_config(now_playing_strip, [{show, true}]),
    _ = ui_config(utility_row, [{show, false}]),
    _ = ui_config(side_panel, [{show, false}]),
    ok.

mark_layout_buttons(Layout) ->
    _ = ui_config(layout_classic_button, [{label, layout_button_label(classic, Layout)}]),
    _ = ui_config(layout_compact_button, [{label, layout_button_label(compact, Layout)}]),
    _ = ui_config(layout_playlist_button, [{label, layout_button_label(playlist, Layout)}]),
    ok.

layout_button_label(Layout, Layout) ->
    case Layout of
        classic -> "▣ Classic";
        compact -> "▣ Compact";
        playlist -> "▣ Playlist"
    end;
layout_button_label(classic, _Current) ->
    "□ Classic";
layout_button_label(compact, _Current) ->
    "□ Compact";
layout_button_label(playlist, _Current) ->
    "□ Playlist".

saved_layout() ->
    case application:get_env(erm, erm_mpv_layout, ?DEFAULT_LAYOUT) of
        listening -> listening;
        classic -> classic;
        compact -> compact;
        playlist -> playlist;
        _ -> ?DEFAULT_LAYOUT
    end.

save_layout(Layout) when Layout =:= listening; Layout =:= classic; Layout =:= compact; Layout =:= playlist ->
    application:set_env(erm, erm_mpv_layout, Layout).

saved_theme() ->
    case application:get_env(erm, erm_mpv_theme, ?DEFAULT_THEME) of
        Value when is_atom(Value); is_binary(Value); is_list(Value) ->
            case resource_name(Value) of
                {ok, Name} -> Name;
                {error, _} -> ?DEFAULT_THEME
            end;
        _ ->
            ?DEFAULT_THEME
    end.

save_theme(Theme) when is_list(Theme) ->
    application:set_env(erm, erm_mpv_theme, Theme).

apply_mpv_theme(Theme) ->
    CssResult =
        case load_theme_css(Theme) of
            {ok, Css} ->
                {ok, Css};
            {error, ThemeReason} when Theme =:= ?DEFAULT_THEME ->
                ?LOG_WARNING(
                    "Could not load ERM MPV default theme ~ts; using built-in fallback: ~p",
                    [Theme, ThemeReason]
                ),
                {ok, builtin_listening_css()};
            {error, _ThemeReason} when Theme =:= "cyberpunk" ->
                {ok, builtin_theme_css()};
            {error, ThemeReason} ->
                {error, ThemeReason}
        end,
    case CssResult of
        {ok, CssBin} ->
            case safe_apply_quiet(gtkgs, set_stylesheet, [erm_mpv_theme, CssBin]) of
                ok ->
                    ok;
                {error, {not_exported, gtkgs, set_stylesheet, 2}} ->
                    ?LOG_WARNING("gtkgs CSS API is not loaded; ERM MPV theme not applied", []),
                    {error, css_api_not_loaded};
                {error, StyleReason} ->
                    ?LOG_WARNING("Could not apply ERM MPV theme ~ts: ~p", [Theme, StyleReason]),
                    {error, StyleReason};
                Other ->
                    ?LOG_DEBUG("gtkgs:set_stylesheet returned ~p", [Other]),
                    ok
            end;
        {error, LoadReason} ->
            ?LOG_WARNING("Could not load ERM MPV theme ~ts: ~p", [Theme, LoadReason]),
            {error, LoadReason}
    end.

load_player_tree(Layout) ->
    File = case Layout of listening -> "listening_player.term"; _ -> "player.term" end,
    case consult_resource_term(["layouts", File]) of
        {ok, [Tree]} when is_list(Tree) -> {ok, Tree};
        {ok, Tree} when is_list(Tree) -> {ok, Tree};
        {ok, Other} -> {error, {bad_player_tree_resource, Other}};
        {error, _LoadReason} = Error -> Error
    end.

load_layout_rules(Layout) when Layout =:= listening; Layout =:= classic; Layout =:= compact; Layout =:= playlist ->
    Filename = atom_to_list(Layout) ++ ".term",
    case consult_resource_term(["layouts", Filename]) of
        {ok, [Rules]} when is_list(Rules) -> {ok, Rules};
        {ok, Rules} when is_list(Rules) -> {ok, Rules};
        {ok, Other} -> {error, {bad_layout_resource, Layout, Other}};
        {error, _LoadReason} = Error -> Error
    end.

load_theme_css(Theme) when is_list(Theme) ->
    read_resource_file(["themes", Theme ++ ".css"]).

consult_resource_term(Parts) ->
    case find_resource_file(Parts) of
        {ok, Path} ->
            try file:consult(Path) of
                {ok, Terms} -> {ok, Terms};
                {error, ConsultReason} -> {error, {Path, ConsultReason}}
            catch
                Class:ExceptionReason:Stacktrace ->
                    {error, {Path, Class, ExceptionReason, Stacktrace}}
            end;
        {error, _FindReason} = Error ->
            Error
    end.

read_resource_file(Parts) ->
    case find_resource_file(Parts) of
        {ok, Path} ->
            try file:read_file(Path) of
                {ok, Bin} -> {ok, Bin};
                {error, FileReason} -> {error, {Path, FileReason}}
            catch
                Class:ExceptionReason:Stacktrace ->
                    {error, {Path, Class, ExceptionReason, Stacktrace}}
            end;
        {error, _FindReason} = Error ->
            Error
    end.

find_resource_file(Parts) ->
    Candidates = [filename:join([Root | Parts]) || Root <- resource_roots()],
    case [Path || Path <- Candidates, filelib:is_regular(Path)] of
        [Path | _] -> {ok, Path};
        [] -> {error, {resource_not_found, Parts, Candidates}}
    end.

resource_roots() ->
    uniq_keep_order(
        configured_resource_roots() ++
            env_resource_roots() ++
            otp_priv_resource_roots() ++
            dev_source_resource_roots()
    ).

configured_resource_roots() ->
    case application:get_env(erm, erm_mpv_resource_dir) of
        {ok, Root} -> [filename:absname(to_text(Root))];
        undefined -> []
    end.

env_resource_roots() ->
    case os:getenv("ERM_MPV_RESOURCE_DIR") of
        false -> [];
        "" -> [];
        Root -> [filename:absname(Root)]
    end.

otp_priv_resource_roots() ->
    case code:priv_dir(erm) of
        {error, bad_name} -> [];
        PrivDir -> [filename:join(PrivDir, "erm_mpv")]
    end.

dev_source_resource_roots() ->
    Cwd =
        case file:get_cwd() of
            {ok, Dir} -> Dir;
            {error, _} -> "."
        end,
    [
        filename:absname(filename:join([Cwd, "apps", "erm", "priv", "erm_mpv"])),
        filename:absname(filename:join([Cwd, "..", "apps", "erm", "priv", "erm_mpv"])),
        filename:absname(filename:join([Cwd, "..", "..", "apps", "erm", "priv", "erm_mpv"]))
    ].

uniq_keep_order(List) ->
    {_Seen, Out} =
        lists:foldl(
            fun(Item, {Seen, Acc}) ->
                case maps:is_key(Item, Seen) of
                    true -> {Seen, Acc};
                    false -> {Seen#{Item => true}, [Item | Acc]}
                end
            end,
            {#{}, []},
            List
        ),
    lists:reverse(Out).

resource_name(Name) when is_atom(Name) ->
    resource_name(atom_to_list(Name));
resource_name(Name) when is_binary(Name) ->
    resource_name(unicode:characters_to_list(Name));
resource_name(Name) when is_list(Name) ->
    case valid_resource_name(Name) of
        true -> {ok, Name};
        false -> {error, {bad_resource_name, Name}}
    end;
resource_name(Name) ->
    {error, {bad_resource_name, Name}}.

valid_resource_name([]) ->
    false;
valid_resource_name(Name) ->
    length(Name) =< 64 andalso lists:all(fun valid_resource_char/1, Name).

valid_resource_char(C) when C >= $a, C =< $z -> true;
valid_resource_char(C) when C >= $A, C =< $Z -> true;
valid_resource_char(C) when C >= $0, C =< $9 -> true;
valid_resource_char($_) -> true;
valid_resource_char($-) -> true;
valid_resource_char(_) -> false.

builtin_listening_css() ->
    <<
        "/* Native GTK listening deck. Skin selectors stay inside ERM's DJ namespace. */\n"
        "window.dj-window, .dj-scroll, .dj-scroll > viewport {\n"
        "    background: #111516;\n"
        "    color: #eff0e9;\n"
        "}\n"
        ".dj-root {\n"
        "    background: #121917;\n"
        "    font-family: \"Inter\", \"Noto Sans\", sans-serif;\n"
        "    font-size: 14px;\n"
        "}\n"
        ".dj-header {\n"
        "    padding: 8px 16px;\n"
        "    border-bottom: 1px solid #343b3a;\n"
        "}\n"
        ".dj-wordmark {\n"
        "    color: #dcdfd5;\n"
        "    font-size: 12px;\n"
        "    font-weight: 700;\n"
        "    letter-spacing: 0.14em;\n"
        "}\n"
        ".dj-now { padding: 16px; }\n"
        "/* The mode and chevrons remain visible for touch. Hover and keyboard focus\n"
        "   bring up the full selector without moving the artwork or changing scenes. */\n"
        ".dj-scenes {\n"
        "    background: rgba(15,23,21,0.74);\n"
        "    border: 1px solid rgba(137,172,155,0.24);\n"
        "    border-radius: 24px;\n"
        "    color: #b7c8be;\n"
        "}\n"
        ".dj-scenes:hover, .dj-scenes:focus-within, .dj-now:hover .dj-scenes {\n"
        "    background: #202b26;\n"
        "    border-color: #607369;\n"
        "    color: #e3ece5;\n"
        "}\n"
        ".dj-scene-name {\n"
        "    font-family: \"IBM Plex Mono\", monospace;\n"
        "    font-size: 12px;\n"
        "}\n"
        "button.dj-scene-button {\n"
        "    background: transparent;\n"
        "    color: inherit;\n"
        "    border: none;\n"
        "    border-radius: 22px;\n"
        "    padding: 0;\n"
        "    box-shadow: none;\n"
        "    font-size: 22px;\n"
        "}\n"
        "button.dj-scene-button:hover, button.dj-scene-button:focus-visible {\n"
        "    background: #33423a;\n"
        "    color: #ecf7ea;\n"
        "}\n"
        "button.dj-scene-button:focus-visible {\n"
        "    outline: 2px solid #cfe3ca;\n"
        "    outline-offset: -3px;\n"
        "}\n"
        "button.dj-scene-button:active { background: #415448; }\n"
        ".dj-cover, .dj-orbit {\n"
        "    background-color: #171b1a;\n"
        "    border: 1px solid #404945;\n"
        "    border-radius: 5px;\n"
        "}\n"
        ".dj-orbit {\n"
        "    background-image: radial-gradient(circle,\n"
        "        #1c2422 0, #1c2422 3px, #b6d3ac 3px, #b6d3ac 22px,\n"
        "        #131817 22px, #252e2b 25px, #29332e 44px, #19201d 45px,\n"
        "        #303a35 46px, #252e2a 59px, #18201d 60px, #303a35 61px,\n"
        "        #242c29 79px, #121715 80px, #424f46 81px, transparent 82px),\n"
        "        linear-gradient(130deg, #38443e, #232b27);\n"
        "}\n"
        ".dj-kicker {\n"
        "    color: #bbd5ad;\n"
        "    font-size: 11px;\n"
        "    font-weight: 600;\n"
        "    letter-spacing: 0.08em;\n"
        "}\n"
        ".dj-title { color: #f2f1e9; font-size: 30px; font-weight: 700; }\n"
        ".dj-artist { color: #d3d9d1; font-size: 17px; }\n"
        ".dj-album { color: #b8c3bb; font-size: 14px; }\n"
        ".dj-metadata { color: #b3bfb4; font-size: 12px; }\n"
        ".dj-format, .dj-time {\n"
        "    font-family: \"IBM Plex Mono\", monospace;\n"
        "    color: #bfcec3;\n"
        "    font-size: 11px;\n"
        "    font-variant-numeric: tabular-nums;\n"
        "}\n"
        "/* The stage receives the spare height. Controls always have a solid surface. */\n"
        ".dj-progress { padding: 4px 16px 0; border-top: 1px solid #34443d; }\n"
        ".dj-controls { padding: 10px 16px 0; }\n"
        ".dj-feedback { padding: 8px 16px 12px; }\n"
        ".dj-progress, .dj-controls, .dj-feedback { background: #19201d; }\n"
        ".dj-status { color: #d1d7ce; font-size: 13px; }\n"
        ".dj-muted { color: #a8b6ac; font-size: 12px; }\n"
        ".dj-volume { padding: 0; }\n"
        ".dj-wide .dj-header { padding: 12px 36px; }\n"
        ".dj-wide .dj-now { padding: 28px 36px; }\n"
        ".dj-roomy .dj-title { font-size: 48px; letter-spacing: -0.04em; }\n"
        ".dj-wide .dj-artist { font-size: 22px; }\n"
        ".dj-wide .dj-album { font-size: 16px; }\n"
        ".dj-roomy .dj-cover, .dj-roomy .dj-orbit { min-width: 288px; min-height: 288px; }\n"
        ".dj-wide .dj-identity { padding-left: 10px; }\n"
        ".dj-wide .dj-progress { padding: 10px 36px 4px; }\n"
        ".dj-wide .dj-controls { padding: 10px 36px 4px; }\n"
        ".dj-wide .dj-volume { min-width: 165px; }\n"
        ".dj-wide .dj-feedback { padding: 6px 36px 16px; }\n"
        "button.dj-button, button.dj-pill {\n"
        "    background: #2c3433;\n"
        "    color: #e8ece4;\n"
        "    border: 1px solid #4a5550;\n"
        "    border-radius: 999px;\n"
        "    padding: 3px 12px;\n"
        "    font-size: 14px;\n"
        "    font-weight: 600;\n"
        "    box-shadow: none;\n"
        "}\n"
        "button.dj-pill { background: transparent; font-size: 12px; }\n"
        "button.dj-icon-button { padding: 0; }\n"
        "button.dj-previous { background: transparent; }\n"
        "button.dj-auto-on { background: #25392c; border-color: #507255; color: #cee4c4; }\n"
        "button.dj-primary { background: #bbd9aa; color: #19231a; border-color: #bbd9aa; }\n"
        "button.dj-button:hover, button.dj-pill:hover { background: #3b4741; }\n"
        "button.dj-primary:hover { background: #cfe6bf; }\n"
        "button.dj-button:active, button.dj-pill:active {\n"
        "    background: #4b5750;\n"
        "    box-shadow: 0 0 0 3px rgba(185,216,170,0.22);\n"
        "}\n"
        "button.dj-primary:active { background: #acc99b; }\n"
        "@keyframes erm-dj-play-ring {\n"
        "    from { box-shadow: 0 0 0 2px rgba(176,212,156,0.20); }\n"
        "    50% { box-shadow: 0 0 0 5px rgba(176,212,156,0.09); }\n"
        "    to { box-shadow: 0 0 0 2px rgba(176,212,156,0.20); }\n"
        "}\n"
        "button.dj-playing {\n"
        "    box-shadow: 0 0 0 2px rgba(176,212,156,0.20);\n"
        "    animation: erm-dj-play-ring 2600ms ease-in-out infinite;\n"
        "}\n"
        "button.dj-listening, button.dj-processing {\n"
        "    background: #432f25;\n"
        "    color: #ffe1bb;\n"
        "    border-color: #c69a6a;\n"
        "    box-shadow: 0 0 0 2px rgba(236,176,107,0.22);\n"
        "}\n"
        "button.dj-listening.dj-level-mid { box-shadow: 0 0 0 4px rgba(236,176,107,0.34); }\n"
        "button.dj-listening.dj-level-high { box-shadow: 0 0 0 6px rgba(248,185,115,0.53); }\n"
        "button.dj-processing { border-style: dashed; }\n"
        "button.dj-button:disabled, button.dj-pill:disabled { opacity: 0.5; }\n"
        "button.dj-button:focus-visible, button.dj-pill:focus-visible, entry.dj-entry:focus-within {\n"
        "    outline: 2px solid #dfefcd;\n"
        "    outline-offset: 2px;\n"
        "}\n"
        "entry.dj-entry {\n"
        "    background: #121817;\n"
        "    color: #eff0e8;\n"
        "    border: 1px solid #45504a;\n"
        "    border-radius: 8px;\n"
        "    box-shadow: none;\n"
        "    padding: 5px 10px;\n"
        "}\n"
        "scale.dj-scale { padding: 4px 0; }\n"
        "scale.dj-scale trough, scale.dj-scale highlight {\n"
        "    min-height: 3px; border: none; border-radius: 4px;\n"
        "}\n"
        "scale.dj-scale trough { background: #45504a; }\n"
        "scale.dj-scale highlight { margin: 0; min-width: 0; background: #b8d6a9; }\n"
        "scale.dj-scale slider {\n"
        "    min-width: 14px; min-height: 14px; margin: -6px 0;\n"
        "    background: #dce9d3; border: none; border-radius: 50%; box-shadow: none;\n"
        "}\n"
        "scale.dj-volume-scale slider { min-width: 10px; min-height: 10px; margin: -4px 0; }\n"
    >>.

builtin_theme_css() ->
    <<
        "\n"
        "window.cp-window {\n"
        "  background: #070a0f;\n"
        "  color: #d8f7ff;\n"
        "}\n"
        "\n"
        ".cp-root {\n"
        "  background: #070a0f;\n"
        "  color: #d8f7ff;\n"
        "  font-family: monospace;\n"
        "  font-size: 11px;\n"
        "}\n"
        "\n"
        ".cp-panel,\n"
        ".cp-control-strip,\n"
        ".cp-utility-strip,\n"
        ".cp-status-strip {\n"
        "  background: #0d141d;\n"
        "  border: 1px solid #203347;\n"
        "  border-radius: 5px;\n"
        "  padding: 3px;\n"
        "}\n"
        "\n"
        ".cp-title {\n"
        "  color: #75f7ff;\n"
        "  font-weight: 800;\n"
        "  letter-spacing: 0.08em;\n"
        "}\n"
        "\n"
        ".cp-now-playing {\n"
        "  color: #f2fbff;\n"
        "  font-weight: 700;\n"
        "}\n"
        "\n"
        ".cp-heading {\n"
        "  color: #ff5fd7;\n"
        "  font-weight: 800;\n"
        "}\n"
        "\n"
        ".cp-status,\n"
        ".cp-dim,\n"
        ".cp-time,\n"
        ".cp-status-box {\n"
        "  color: #9edfff;\n"
        "}\n"
        "\n"
        "button.cp-button,\n"
        "button.cp-layout-button,\n"
        "button.cp-button-primary {\n"
        "  min-height: 20px;\n"
        "  padding: 1px 7px;\n"
        "  border-radius: 4px;\n"
        "}\n"
        "\n"
        "button.cp-button,\n"
        "button.cp-layout-button {\n"
        "  background: #111b27;\n"
        "  color: #d8f7ff;\n"
        "  border: 1px solid #29465e;\n"
        "}\n"
        "\n"
        "button.cp-button-primary {\n"
        "  background: #102838;\n"
        "  color: #75f7ff;\n"
        "  border: 1px solid #4fe4ff;\n"
        "  font-weight: 800;\n"
        "}\n"
        "\n"
        ".cp-randomize-strip {\n"
        "  background: #09131d;\n"
        "  border: 1px solid #1d3448;\n"
        "  border-radius: 4px;\n"
        "  padding: 2px;\n"
        "}\n"
        "\n"
        ".cp-randomize-label {\n"
        "  color: #9edfff;\n"
        "  font-weight: 800;\n"
        "}\n"
        "\n"
        "button.cp-randomize-button {\n"
        "  min-height: 30px;\n"
        "  padding: 2px 7px;\n"
        "}\n"
        "\n"
        "button.cp-randomize-button:active {\n"
        "  background: #123145;\n"
        "  color: #75f7ff;\n"
        "  border-color: #4fe4ff;\n"
        "}\n"
        "\n"
        "entry.cp-entry,\n"
        "scrolledwindow.cp-list,\n"
        "scrolledwindow.cp-list > viewport,\n"
        "scrolledwindow.cp-list list,\n"
        "list.cp-list,\n"
        "list.cp-list row,\n"
        "list.cp-list row label {\n"
        "  background: #081018;\n"
        "  color: #e2faff;\n"
        "}\n"
        "\n"
        "list.cp-list row:selected,\n"
        "list.cp-list row:selected label {\n"
        "  background: #123145;\n"
        "  color: #75f7ff;\n"
        "}\n"
        "\n"
        "scale.cp-seek trough,\n"
        "scale.cp-volume trough {\n"
        "  background: #071019;\n"
        "  border: 1px solid #23394c;\n"
        "  min-height: 4px;\n"
        "  border-radius: 3px;\n"
        "}\n"
        "\n"
        "scale.cp-seek highlight,\n"
        "scale.cp-volume highlight {\n"
        "  background: #75f7ff;\n"
        "}\n"
        "\n"
        "scale.cp-seek slider,\n"
        "scale.cp-volume slider {\n"
        "  background: #ff5fd7;\n"
        "  border: 1px solid #ffe6fb;\n"
        "  min-width: 10px;\n"
        "  min-height: 10px;\n"
        "  border-radius: 8px;\n"
        "}\n"
    >>.

%%%===================================================================
%%% Listening surface
%%%===================================================================

change_layout(Layout, State = #state{layout = Old}) ->
    case (Layout =:= listening) =:= (Old =:= listening) of
        true ->
            _ = apply_layout(Layout),
            State#state{layout = Layout};
        false ->
            %% Widgets are owned by this process; rebuild only the view, never
            %% the MPV owner or the autonomous listening session.
            _ = best_effort(fun() -> gtkgs:destroy(mpv_window) end),
            self() ! build_ui,
            leave_listening(State#state{layout = Layout, window = undefined})
    end.

visual_scenes() -> {"Orbit","Aurora","Prism"}.

render_visual_scene(#state{layout=listening,visual_scene=Scene}) ->
    _ = ui_config(dj_now,[{orbit_scene,Scene}]),
    ui_config(dj_scene_name,[{text,element(Scene+1,visual_scenes())}]);
render_visual_scene(_) -> ok.

submit_dj_request(State) ->
    case ui_read(dj_request_entry, text) of
        {error, _} -> State;
        Value when is_binary(Value); is_list(Value) ->
            Text = unicode:characters_to_binary(string:trim(to_text(Value))),
            case Text of
                <<>> -> State;
                _ when byte_size(Text) =< 2000 -> dj_action(request, [Text], State);
                _ -> dj_action_error(request_too_long, State)
            end;
        _ -> State
    end.

dj_action(_, _, State) when State#state.show_requested =:= false;
                            State#state.window =:= undefined;
                            State#state.layout =/= listening ->
    State;
dj_action(Function, Args, State = #state{dj_action = Job, listening_view = View})
  when Job =/= undefined ->
    %% Keep one navigation action across a slow submission. A newer DJ command
    %% supersedes it. The pending action belongs to this visible view.
    case maps:get(pending_action, View, undefined) of
        undefined when Function =/= next, Function =/= previous -> State;
        {Function, Args} -> State;
        _ ->
            update_status("Waiting for the DJ to accept your command…"),
            State#state{listening_view = View#{pending_action => {Function, Args}}}
    end;
dj_action(Function, Args, State) ->
    %% An older status reply must not replace the new request's progress.
    stop_ui_worker(State#state.dj_poll),
    Parent = self(),
    Token = make_ref(),
    {Pid, Ref} = spawn_monitor(fun() ->
        Result = safe_apply_quiet(erm_dj_session, Function, Args),
        Parent ! {dj_action_done, Token, Result}
    end),
    case Function of
        request -> update_status("Finding your music…");
        listen -> update_status("Opening the microphone…");
        next -> update_status("Choosing the next song…");
        previous -> update_status("Returning to the previous song…");
        _ -> ok
    end,
    State#state{dj_action = {Pid, Ref, Token}, dj_poll = undefined, dj_notice = undefined}.

finish_dj_action(Result, State = #state{listening_view = View}) ->
    case maps:take(pending_action, View) of
        {{Function,Args}, Rest} ->
            dj_action(Function, Args, State#state{listening_view = Rest});
        error ->
            case Result of
                {error,Reason} -> dj_action_error(Reason, State);
                _ -> poll_listening(State)
            end
    end.

dj_action_error(Reason, State) ->
    Message = case Reason of
        not_a_user_session -> "Open the DJ in your desktop user session.";
        erm_not_started -> "Start the ERM user service to use the DJ.";
        busy -> "The DJ session is busy. Send the request again when it is ready.";
        request_too_long -> "Please keep your request under 2,000 bytes.";
        no_previous_track -> "No previous track in this listening session yet.";
        _ -> "Could not reach the DJ session. Check the ERM user service and try again."
    end,
    case State#state.layout of listening -> update_status(Message); _ -> ok end,
    State#state{dj_notice = Message}.

%% Poll independently. A slow catalog read must never delay a new request,
%% its session phase, or MPV's playback controls.
poll_listening(State = #state{layout = listening, window = Window, show_requested = true})
  when Window =/= undefined ->
    poll_catalog(poll_dj(State));
poll_listening(State) -> State.

poll_dj(State = #state{dj_action = undefined, dj_poll = undefined}) ->
    Parent = self(),
    Token = make_ref(),
    {Pid, Ref} = spawn_monitor(fun() ->
        Parent ! {dj_status, Token, safe_apply_quiet(erm_dj_session, status, [])}
    end),
    State#state{dj_poll = {Pid, Ref, Token}};
poll_dj(State) -> State.

poll_catalog(State = #state{catalog_poll = undefined}) ->
    Parent = self(),
    Token = make_ref(),
    {Pid, Ref} = spawn_monitor(fun() ->
        Parent ! {dj_catalog_status, Token, safe_apply_quiet(erm_dj_catalog, status, [])}
    end),
    State#state{catalog_poll = {Pid, Ref, Token}};
poll_catalog(State) -> State.

stop_ui_worker(undefined) -> ok;
stop_ui_worker({Pid, Ref, _Token}) ->
    demonitor_ref(Ref),
    exit(Pid, shutdown),
    ok.

refresh_dj_labels(_Status, #state{layout = Layout}) when Layout =/= listening -> ok;
refresh_dj_labels(_Status, #state{show_requested = false}) -> ok;
refresh_dj_labels(Status, State) ->
    Phase = maps:get(phase, Status, idle),
    Enabled = maps:get(enabled, Status, false) =:= true,
    Message = maps:get(message, Status, default_dj_message(Phase)),
    _ = case State#state.dj_notice of
        undefined ->
            Text = display_text(Message, default_dj_message(Phase)),
            case {Phase, maps:get(queue, Status, [])} of
                {P, [#{title := Title} = Track | _]} when P =:= playing; P =:= paused ->
                    Next = ["Up next · ", join_details(display_text(Title, "Untitled"),
                                                       display_text(maps:get(artist, Track, undefined), "")),
                            prefetch_detail(maps:get(prefetch, Status, undefined))],
                    case Text of
                        "Playing your mix." -> update_status(Next);
                        _ -> update_status([Text,"\n",Next])
                    end;
                {P, []} when P =:= playing; P =:= paused ->
                    case maps:get(prefetch, Status, undefined) of
                        #{state := unavailable} -> update_status([Text, " · Prefetch unavailable"]);
                        _ -> update_status(Text)
                    end;
                _ -> update_status(Text)
            end;
        Notice -> update_status(Notice)
    end,
    {AutoLabel, AutoHint, AutoClasses} = case Enabled of
        true -> {"Disable automatic DJ", "Automatic DJ is on. Stop choosing new tracks automatically.",
                 "dj-pill dj-icon-button dj-auto-on"};
        false -> {"Enable automatic DJ", "Automatic DJ is off. Let the DJ keep choosing music.",
                  "dj-pill dj-icon-button"}
    end,
    _ = ui_config(dj_auto_button, [{classes, AutoClasses} |
        icon_options("media-playlist-repeat-symbolic", 20, AutoLabel, AutoHint)]),
    CanPrevious = maps:get(can_previous, Status, false) =:= true,
    PreviousHint = case CanPrevious of
        true -> "Replay the previous track from this listening session.";
        false -> "No previous track in this listening session yet."
    end,
    _ = ui_config(previous_button, [{enable, CanPrevious},
        {tooltip, "Previous track — " ++ PreviousHint},
        {accessible_description, PreviousHint}]),
    %% MPV remains authoritative for play/pause. DJ phase only supplements its
    %% status while capturing or selecting; a failed request can leave music on.
    Fallback = case {State#state.playback_state, Phase} of
        {playing, _} -> "Playing";
        {paused, _} -> "Paused";
        {_, playing} -> "Playing";
        {_, paused} -> "Paused";
        _ -> case maps:is_key(connect, State#state.mpv_errors) of
                 true -> "Waiting for MPV";
                 false -> "Ready"
             end
    end,
    ui_config(playback_detail, [{text, listening_detail(Status, Fallback)}]).

prefetch_detail(#{limit := Limit, ready := Ready}) when is_integer(Limit), Limit > 0,
                                                        is_integer(Ready), Ready > 0 ->
    io_lib:format(" · ~B/~B ready", [Ready, Limit]);
prefetch_detail(#{limit := Limit, state := preparing}) when is_integer(Limit), Limit > 0 ->
    " · Preparing audio";
prefetch_detail(#{state := unavailable}) ->
    " · Prefetch unavailable";
prefetch_detail(_) ->
    [].

catalog_progress(#{state := disabled}) -> <<"Ektoplazm catalog disabled in DJ settings.">>;
catalog_progress(#{state := not_started}) -> <<"Ektoplazm catalog on standby.">>;
catalog_progress({error, catalog_disabled}) -> <<"Ektoplazm catalog is stopped.">>;
catalog_progress(#{indexed_tracks := Tracks} = Catalog) ->
    Pages = maps:get(pages_done, Catalog, 0),
    Crawl = case maps:get(crawl_state, Catalog, undefined) of
        indexing -> case maps:is_key(crawl, maps:get(last_error, Catalog, #{})) of
            true -> "Ektoplazm retry pending";
            false -> "Indexing Ektoplazm"
        end;
        paused -> "Ektoplazm indexing paused";
        _ -> "Ektoplazm"
    end,
    Summary = io_lib:format("~s · ~B tracks · ~B pages scanned", [Crawl, Tracks, Pages]),
    Starter = case maps:get(starter, Catalog, #{}) of
        #{state := loading, releases := N, total_releases := Total} ->
            io_lib:format("Reading IPFS starter · ~B of ~B releases", [N, Total]);
        #{state := loading} -> "Reading IPFS starter";
        #{state := pending} -> "Waiting for IPFS starter";
        #{state := retrying} -> "Retrying IPFS starter · check local Kubo";
        _ -> []
    end,
    Jobs = maps:get(jobs, Catalog, []),
    Audio = audio_progress(Jobs, maps:get(active_fetch, Catalog, undefined),
                           maps:get(fetch_queue, Catalog, 0)),
    Backup = case maps:get(car_export, Catalog, #{}) of
        #{state := exporting, bytes := Bytes} ->
            io_lib:format("Saving CAR · ~.1f MiB written", [Bytes / (1 bsl 20)]);
        _ -> []
    end,
    Cache = case Catalog of
        #{charged_bytes := Used, quota_bytes := Quota} when Used > 0 ->
            io_lib:format("Cache ~.1f / ~B MiB", [Used / (1 bsl 20), Quota div (1 bsl 20)]);
        _ -> []
    end,
    unicode:characters_to_binary(lists:join("  ·  ",
        [Part || Part <- [Summary, Starter, Audio, Backup, Cache], Part =/= []]));
catalog_progress({error, catalog_unavailable}) -> <<"Waiting for Ektoplazm catalog status…"/utf8>>;
catalog_progress(_) -> <<>>.

download_progress(#{kind := Kind, bytes := Bytes} = Fetch)
  when (Kind =:= archive orelse Kind =:= preview), is_integer(Bytes), Bytes >= 0 ->
    Label = case Kind of archive -> "Album download"; preview -> "Preview download" end,
    case maps:get(total_bytes, Fetch, undefined) of
        Total when is_integer(Total), Total > 0 ->
            io_lib:format("~s ~.1f / ~.1f MiB", [Label, Bytes / (1 bsl 20), Total / (1 bsl 20)]);
        _ -> io_lib:format("~s ~.1f MiB received", [Label, Bytes / (1 bsl 20)])
    end;
download_progress(_) -> "Fetching audio".

audio_progress(Jobs, Fetch, Waiting) ->
    Stage = case [S || {K,S} <- [{download,download_progress(Fetch)},{verify,"Checking cached audio"},
                                 {commit,"Saving audio to IPFS"},{clean,"Cleaning audio cache"}],
                        lists:member(K,Jobs)] of
        [First | _] -> First;
        [] -> []
    end,
    case {Stage, Waiting} of
        {[], 0} -> [];
        {[], 1} -> "1 audio fetch queued";
        {[], _} -> io_lib:format("~B audio fetches queued", [Waiting]);
        {_, 0} -> Stage;
        _ -> io_lib:format("~s · ~B queued", [Stage, Waiting])
    end.

default_dj_message(listening) -> "Listening… tell me what you want to hear.";
default_dj_message(transcribing) -> "Turning your words into a request…";
default_dj_message(thinking) -> "Finding your sound…";
default_dj_message(planning) -> "Finding the right direction…";
default_dj_message(matching) -> "Choosing music for you…";
default_dj_message(playing) -> "The next song is taken care of.";
default_dj_message(paused) -> "Take your time.";
default_dj_message(error) -> "I couldn't find a match. Try another artist, genre or tempo.";
default_dj_message(_) -> "Tell me what you want to hear.".

listening_detail(Status, Fallback) ->
    case maps:get(stage, Status, maps:get(phase, Status, idle)) of
        listening -> "Listening";
        transcribing -> "Transcribing";
        planning -> "Reading request";
        ecai -> "ECAI";
        ollama -> "Ollama";
        scanning -> "Scanning library";
        catalog -> "Reading catalog";
        matching -> "Ranking tracks";
        fetching -> "Fetching audio";
        loading_player -> "Starting playback";
        thinking -> "Finding music";
        _ -> Fallback
    end.

%% MPV owns the playback identity. A DJ request or another MPV client can
%% select the next file before the other service reports the change.
render_listening(S = #state{layout = listening, window = W, show_requested = true})
  when W =/= undefined ->
    Path = case S#state.playback_state of
        P when P =:= playing; P =:= paused; P =:= loaded -> S#state.loaded_track_path;
        _ -> undefined
    end,
    Track = listening_track(Path, S),
    View = S#state.listening_view,
    Key = {Track, Path},
    Next = case maps:get(track, View, undefined) of
        Key -> S;
        _ ->
            draw_listening_track(Track, Path),
            S#state{listening_view = View#{track => Key}}
    end,
    update_cover(Path, render_play(render_mic(Next)));
render_listening(S) -> S.

listening_track(undefined, #state{dj_status = DJ}) ->
    case {maps:get(current,DJ,undefined), maps:get(preparing,DJ,undefined), maps:get(phase,DJ,idle)} of
        {_, Preparing, _} when is_map(Preparing) -> Preparing;
        {Current, _, Phase} when is_map(Current), Phase =/= idle, Phase =/= stopped -> Current;
        _ -> #{}
    end;
listening_track(Path, #state{dj_status = DJ, listening_media = Media}) ->
    Current = maps:get(current,DJ,#{}),
    Indexed = case Current of
        #{path := TrackPath} ->
            case normalize_loaded_path(TrackPath, undefined) =:= Path of
                true -> Current;
                false -> playlist_metadata(Path)
            end;
        _ -> playlist_metadata(Path)
    end,
    maps:merge(Indexed, Media).

playlist_metadata(Path) ->
    case safe_playlist(current) of
        {ok, #track{path=P,title=Title,artist=Artist,album=Album,genre=Genre,bpm=Bpm}} ->
            case normalize_loaded_path(P,undefined) =:= Path of
                true -> #{title=>Title, artist=>Artist, album=>Album, genre=>Genre, bpm=>Bpm};
                false -> #{}
            end;
        _ -> #{}
    end.

draw_listening_track(T, Path) ->
    FallbackTitle = case Path of
        undefined -> "Choose music";
        _ -> case filename:pathtype(Path) of
            absolute -> display_text(filename:rootname(filename:basename(Path)), "Now playing");
            _ -> "Now playing"
        end
    end,
    Title = display_text(maps:get(title,T,undefined), FallbackTitle),
    Artist = display_text(maps:get(artist,T,undefined), ""),
    Album = join_details(display_text(maps:get(album,T,undefined), ""),
                         display_text(maps:get(year,T,undefined), "")),
    {Bpm, OrbitTempo} = case maps:get(bpm,T,undefined) of
        N when is_number(N), N > 0 -> {integer_to_list(round(N)) ++ " BPM", N};
        _ -> {"", 120}
    end,
    _ = ui_config(dj_now,[{orbit_bpm,OrbitTempo}]),
    License = case maps:get(license,T,undefined) of L when is_map(L) -> L; _ -> #{} end,
    LicenseId = display_text(maps:get(id,License,undefined), ""),
    Genre = case maps:get(tags,T,[]) of
        [_|_] -> track_genre(maps:remove(genre,T));
        _ -> track_genre(T)
    end,
    Detail = join_details(join_details(Genre,Bpm), LicenseId),
    Attribution = unicode:characters_to_binary(lists:join("\n", [Part || Part <-
        [join_details(Artist,Title), display_text(maps:get(source_url,T,undefined),""),
         join_details(LicenseId,display_text(maps:get(url,License,undefined),""))], Part =/= ""])),
    _ = ui_config(now_playing, [{text,Title}, {tooltip,Title}]),
    _ = ui_config(dj_artist, [{text,Artist}, {show,Artist =/= ""}, {tooltip,Attribution}]),
    _ = ui_config(dj_album, [{text,Album}, {show,Album =/= ""}, {tooltip,Album}]),
    _ = ui_config(dj_track_detail, [{text,Detail}, {show,Detail =/= ""}, {tooltip,Attribution}]),
    Format = signal_format(T),
    ui_config(dj_format, [{text,Format}, {show,Format =/= ""}]).

signal_format(T) ->
    Codec = string:uppercase(display_text(maps:get(codec,T,undefined),"")),
    Rate = case maps:get(sample_rate,T,undefined) of
        Hz when is_integer(Hz), Hz > 0, Hz rem 1000 =:= 0 ->
            integer_to_list(Hz div 1000) ++ " kHz";
        Hz when is_integer(Hz), Hz > 0 ->
            binary_to_list(float_to_binary(Hz / 1000,[{decimals,3},compact])) ++ " kHz";
        _ -> ""
    end,
    Channels = case display_text(maps:get(channels,T,undefined),"") of
        "stereo" -> "Stereo";
        "mono" -> "Mono";
        Other -> Other
    end,
    Bitrate = case maps:get(bitrate,T,undefined) of
        B when is_integer(B), B >= 1000 -> integer_to_list(round(B / 1000)) ++ " kb/s";
        _ -> ""
    end,
    join_details(join_details(join_details(Codec,Rate),Channels),Bitrate).

%% Change classes only at state boundaries to preserve native transitions.
render_mic(S = #state{dj_status = DJ, listening_view = View}) ->
    Level = maps:get(mic_level, DJ, 0.0),
    {Cancel, Classes} = case maps:get(phase,DJ,idle) of
        listening when is_number(Level), Level >= 0.65 -> {true,"dj-button dj-icon-button dj-mic dj-listening dj-level-high"};
        listening when is_number(Level), Level >= 0.25 -> {true,"dj-button dj-icon-button dj-mic dj-listening dj-level-mid"};
        listening -> {true,"dj-button dj-icon-button dj-mic dj-listening"};
        transcribing -> {true,"dj-button dj-icon-button dj-mic dj-processing"};
        _ -> {false,"dj-button dj-icon-button dj-mic"}
    end,
    case maps:get(mic,View,undefined) of
        Classes -> S;
        _ ->
            {Icon, Label, Hint} = case Cancel of
                true -> {"process-stop-symbolic", "Cancel music request",
                         "Cancel the current voice recording or transcription."};
                false -> {"audio-input-microphone-symbolic", "Talk",
                          "Record one music request. Activate again to cancel."}
            end,
            _ = ui_config(dj_mic_button,[{classes,Classes} | icon_options(Icon,22,Label,Hint)]),
            S#state{listening_view=View#{mic=>Classes}}
    end.

render_play(S = #state{playback_state = Playback, listening_view = View}) ->
    Playing = Playback =:= playing,
    case maps:get(playing,View,undefined) of
        Playing -> S;
        _ ->
            {Icon, Label, Hint, Classes} = case Playing of
                true -> {"media-playback-pause-symbolic", "Pause", "Pause music playback.",
                         "dj-button dj-icon-button dj-primary dj-playing"};
                false -> {"media-playback-start-symbolic", "Play", "Start or resume music playback.",
                          "dj-button dj-icon-button dj-primary"}
            end,
            _ = ui_config(play_button,[{classes,Classes} | icon_options(Icon,26,Label,Hint)]),
            _ = ui_config(dj_now,[{playing,Playing}]),
            S#state{listening_view=View#{playing=>Playing}}
    end.

icon_options(Icon, Size, Label, Hint) ->
    [{icon_name, Icon}, {icon_size, Size}, {accessible_label, Label},
     {accessible_description, Hint}, {tooltip, Label ++ " — " ++ Hint}].

resize_listening(S = #state{layout=listening,show_requested=true,window=W,listening_view=View})
  when W =/= undefined ->
    case ui_read(mpv_window,allocated_width) of
        Width when is_integer(Width), Width > 0 ->
            Layout = listening_size_class(Width),
            case maps:get(size_class,View,undefined) of
                Layout -> S;
                _ ->
                    {Hero,Record,Controls,Classes,Spacing} = Layout,
                    Split = Hero =:= horizontal,
                    _ = ui_config(player_root,[{classes,Classes}]),
                    _ = ui_config(dj_now,[{orient,Hero},{homogeneous,Split}]),
                    _ = ui_config(dj_record,[{orient,Record}]),
                    %% At phone widths the sleeve and the drawing share a row.
                    %% The viewport is also the native drawing's clipping region.
                    {ArtSize, RowAlign} = case Split of
                        true -> {192,center};
                        false -> {136,fill}
                    end,
                    _ = ui_config(dj_scene_viewport,[{show,not Split}]),
                    _ = ui_config(dj_sleeve_row,[{homogeneous,not Split},{align,RowAlign},{hexpand,not Split}]),
                    _ = ui_config(dj_cover,[{width,ArtSize},{height,ArtSize}]),
                    _ = ui_config(dj_orbit,[{width,ArtSize},{height,ArtSize}]),
                    _ = ui_config(dj_controls,[{orient,Controls},{spacing,Spacing}]),
                    S#state{listening_view=View#{size_class=>Layout}}
            end;
        _ -> S
    end;
resize_listening(S) -> S.

%% Keep half the landscape stage clear for geometry, including with long credits.
listening_size_class(W) when W >= 1160 -> {horizontal,horizontal,horizontal,"dj-root dj-wide dj-roomy",24};
listening_size_class(W) when W >= 960 -> {horizontal,horizontal,horizontal,"dj-root dj-wide",18};
listening_size_class(W) when W >= 660 -> {horizontal,vertical,vertical,"dj-root",10};
listening_size_class(_) -> {vertical,vertical,vertical,"dj-root",10}.

leave_listening(S) ->
    stop_ui_worker(S#state.cover_worker),
    stop_visual_beats(S#state{cover_worker=undefined,cover_path=unrendered,listening_view=#{}}).

update_cover(Path, S = #state{cover_path=Path}) -> S;
update_cover(Path, S) ->
    stop_ui_worker(S#state.cover_worker),
    _ = ui_config(dj_cover,[{file,<<>>},{show,false}]),
    _ = ui_config(dj_orbit,[{show,true}]),
    S1 = S#state{cover_worker=undefined,cover_path=Path},
    case Path =/= undefined andalso filename:pathtype(Path) =:= absolute of
        false -> S1;
        true ->
            Owner = self(), Token = make_ref(),
            {Pid,Monitor} = spawn_monitor(fun() ->
                Result = erm_dj_artwork:resolve(Path),
                Owner ! {dj_cover,Token,Result}
            end),
            S1#state{cover_worker={Pid,Monitor,Token}}
    end.

show_cover({ok,Jpeg}, S) ->
    Slot = 1 - S#state.cover_slot,
    case erm_dj_artwork:display_file(Jpeg,Slot) of
        {ok,File} ->
            _ = ui_config(dj_cover,[{file,File},{show,true}]),
            _ = ui_config(dj_orbit,[{show,false}]),
            S#state{cover_slot=Slot};
        _ -> S
    end;
show_cover(_, S) -> S.

track_genre(Map) ->
    case display_text(maps:get(genre, Map, undefined), "") of
        "" ->
            case maps:get(tags, Map, []) of
                Tags when is_list(Tags) ->
                    string:join([display_text(T, "") || T <- lists:sublist(Tags, 3)], " / ");
                _ -> ""
            end;
        Genre -> Genre
    end.

join_details("", B) -> B;
join_details(A, "") -> A;
join_details(A, B) -> A ++ " · " ++ B.

display_text(undefined, Default) -> Default;
display_text(null, Default) -> Default;
display_text(<<>>, Default) -> Default;
display_text([], Default) -> Default;
display_text(Value, Default) when is_binary(Value); is_list(Value) ->
    try lists:sublist(to_text(Value), 512) catch _:_ -> Default end;
display_text(_, Default) -> Default.

%%%===================================================================
%%% Media actions
%%%===================================================================
%% Reorder only the unplayed logical tail. If MPV currently has media loaded,
%% replace its future queue in-place with playlist-clear + loadlist append so
%% the current track, seek position and pause state are left untouched.
randomize_playlist(Mode, State0) ->
    case mpv_status(State0) of
        {ok, Status, StatusState} ->
            State1 = apply_playback_status(Status, StatusState),
            LivePlayback = status_has_loaded_media(Status),
            case randomize_logical_playlist(Mode) of
                ok ->
                    State2 =
                        case LivePlayback of
                            true ->
                                sync_randomized_mpv_tail(Mode, State1);
                            false ->
                                update_status(
                                    io_lib:format("Mixed playlist: ~ts", [
                                        randomize_mode_label(Mode)
                                    ])
                                ),
                                State1
                        end,
                    _ = refresh_playlist(State2),
                    State2;
                {error, Reason} ->
                    update_status(
                        io_lib:format("Could not randomize playlist (~ts): ~p", [
                            randomize_mode_label(Mode), Reason
                        ])
                    ),
                    State1
            end;
        {error, Reason, State1} ->
            %% Do not mutate the persistent logical queue when MPV state is
            %% uncertain; that could let live playback and playlist state drift.
            update_status(
                io_lib:format("Randomize deferred; MPV status unavailable: ~p", [Reason])
            ),
            State1
    end.

randomize_logical_playlist(track) ->
    normalize_playlist_mutation_reply(safe_playlist(shuffle));
randomize_logical_playlist(Mode) ->
    normalize_playlist_mutation_reply(safe_playlist(shuffle_by, [Mode])).

normalize_playlist_mutation_reply(ok) -> ok;
normalize_playlist_mutation_reply({ok, _Value}) -> ok;
normalize_playlist_mutation_reply({error, _Reason} = Error) -> Error;
normalize_playlist_mutation_reply(error) -> {error, playlist_error};
normalize_playlist_mutation_reply(Other) -> {error, {unexpected_playlist_reply, Other}}.

sync_randomized_mpv_tail(Mode, State) ->
    case safe_playlist(progression) of
        [_Current] ->
            case call_mpv(replace_playlist_tail, [], State) of
                {ok, _Reply, ReadyState} ->
                    update_status(
                        io_lib:format("Mixed future playlist: ~ts", [
                            randomize_mode_label(Mode)
                        ])
                    ),
                    ReadyState;
                {error, Reason, FailedState} ->
                    update_status(
                        io_lib:format("Could not clear MPV future queue: ~p", [Reason])
                    ),
                    FailedState
            end;
        [_Current | Tail] ->
            TailFile = randomized_tail_playlist_file(),
            case write_selection_playlist(TailFile, Tail) of
                ok ->
                    TailBin = unicode:characters_to_binary(TailFile),
                    case call_mpv(replace_playlist_tail, [TailBin], State) of
                        {ok, _Reply, ReadyState} ->
                            update_status(
                                io_lib:format("Mixed future playlist: ~ts", [
                                    randomize_mode_label(Mode)
                                ])
                            ),
                            ReadyState;
                        {error, Reason, FailedState} ->
                            update_status(
                                io_lib:format(
                                    "Playlist randomized, but MPV queue sync failed: ~p",
                                    [Reason]
                                )
                            ),
                            FailedState
                    end;
                {error, Reason} ->
                    update_status(
                        io_lib:format("Playlist randomized, but queue file failed: ~p", [Reason])
                    ),
                    State
            end;
        [] ->
            update_status("Playlist is empty"),
            State;
        {error, Reason} ->
            update_status(io_lib:format("Could not read randomized progression: ~p", [Reason])),
            State;
        Other ->
            update_status(io_lib:format("Unexpected randomized progression: ~p", [Other])),
            State
    end.

randomized_tail_playlist_file() ->
    Tmp = getenv_default("TMPDIR", "/tmp"),
    filename:join(Tmp, "erm-randomized-tail.m3u8").

randomize_mode_label(track) -> "all";
randomize_mode_label(album) -> "album";
randomize_mode_label(artist) -> "artist";
randomize_mode_label(genre) -> "genre";
randomize_mode_label(latest) -> "latest";
randomize_mode_label(directory) -> "directory";
randomize_mode_label(Mode) -> to_text(Mode).

add_folder_from_entry(State) ->
    case ui_read(folder_entry, text) of
        Path0 when is_binary(Path0); is_list(Path0) ->
            Path = string:trim(to_text(Path0)),
            case Path of
                [] ->
                    update_status("Enter a media folder path first");
                _ ->
                    Resolved =
                        case safe_playlist(resolve_path, [Path]) of
                            Value when is_list(Value); is_binary(Value) -> Value;
                            _ -> Path
                        end,
                    _ = ui_config(folder_entry, [{text, Resolved}]),
                    case safe_playlist(add_files, [Resolved, true]) of
                        {ok, 0} ->
                            update_status(io_lib:format("No media found under: ~ts", [Resolved]));
                        {ok, Count} when is_integer(Count) ->
                            _ = refresh_playlist(State),
                            update_status(
                                io_lib:format("Added ~B media files from ~ts", [Count, Resolved])
                            );
                        {error, Reason} ->
                            update_status(io_lib:format("Could not add folder: ~p", [Reason]));
                        Other ->
                            update_status(
                                io_lib:format("Unexpected add-folder result: ~p", [Other])
                            )
                    end
            end;
        Error ->
            update_status(io_lib:format("Could not read folder path: ~p", [Error]))
    end.

add_current_to_ipfs(State) ->
    case safe_playlist(current) of
        {ok, Track} ->
            update_status("Adding current track to IPFS…"),
            case safe_apply(ipfs_client, add_and_pin, [Track#track.path]) of
                {ok, Cid} ->
                    case safe_playlist(update_cid, [Track#track.id, Cid]) of
                        {error, UpdateReason} ->
                            update_status(
                                io_lib:format(
                                    "Pinned to IPFS, but playlist update failed: ~p",
                                    [UpdateReason]
                                )
                            );
                        _ ->
                            _ = refresh_playlist(State),
                            update_status(io_lib:format("Pinned to IPFS: ~ts", [to_text(Cid)]))
                    end;
                Error ->
                    update_status(io_lib:format("IPFS add failed: ~p", [Error]))
            end;
        _ ->
            update_status("Select a track first")
    end.

share_current(_State) ->
    case safe_playlist(current) of
        {ok, Track} when Track#track.cid =/= undefined ->
            Url = safe_apply(ipfs_client, gateway_url, [Track#track.cid]),
            case Url of
                {error, Reason} ->
                    update_status(io_lib:format("Share failed: ~p", [Reason]));
                _ ->
                    case copy_to_clipboard(Url) of
                        ok ->
                            update_status(io_lib:format("Copied: ~ts", [to_text(Url)]));
                        {error, ClipboardReason} ->
                            update_status(
                                io_lib:format(
                                    "Clipboard unavailable: ~p", [ClipboardReason]
                                )
                            )
                    end
            end;
        {ok, _Track} ->
            update_status("Add the current track to IPFS first");
        _ ->
            update_status("Select a track first")
    end.

refresh_playlist(#state{window = undefined}) ->
    ok;
refresh_playlist(#state{layout = listening}) -> ok;
refresh_playlist(_State) ->
    Tracks =
        case safe_playlist(all) of
            Value when is_list(Value) -> Value;
            _ -> []
        end,
    CurrentId = current_track_id(),
    Items = [
        unicode:characters_to_binary(playlist_item(Index, Track, Track#track.id =:= CurrentId))
     || {Index, Track} <- Tracks
    ],
    SelectedIndex = current_track_index(Tracks, CurrentId),
    %% Keep row contents and playback position separate. selected_index changes
    %% the GtkListBox highlight under native event suppression, so automatic MPV
    %% progression or a programmatic refresh cannot recurse into a select event.
    _ = update_playlist_items(Items, SelectedIndex),
    update_current_labels(),
    ok.

current_track_id() ->
    case safe_playlist(current) of
        {ok, #track{id = Id}} -> Id;
        _ -> undefined
    end.

current_track_index(_Tracks, undefined) ->
    -1;
current_track_index(Tracks, CurrentId) ->
    case [Index || {Index, #track{id = Id}} <- Tracks, Id =:= CurrentId] of
        [Index | _] -> Index;
        [] -> -1
    end.

update_playlist_items(Items, SelectedIndex) ->
    case ui_read(playlist_list, items) of
        Items ->
            sync_playlist_selection(SelectedIndex);
        _Other ->
            %% One native config transaction rebuilds the rows and restores the
            %% desired highlight while gtknode4 suppresses row-selected events.
            ui_config(playlist_list, [
                {items, Items},
                {selected_index, SelectedIndex}
            ])
    end.

sync_playlist_selection(SelectedIndex) ->
    case ui_read(playlist_list, selected_index) of
        SelectedIndex ->
            ok;
        _Other ->
            ui_config(playlist_list, [{selected_index, SelectedIndex}])
    end.

playlist_item(Index, Track, _IsCurrent) ->
    Liked =
        case Track#track.liked of
            true -> "★";
            _ -> " "
        end,
    Cid =
        case Track#track.cid of
            undefined -> "local";
            Value -> short_cid(Value)
        end,
    io_lib:format("~ts  ~3B  ~ts   ·   ~ts", [
        Liked, Index + 1, display_title(Track), Cid
    ]).

update_current_labels() ->
    case safe_playlist(current) of
        {ok, Track} ->
            _ = ui_config(now_playing, [{text, display_title(Track)}]),
            LikeLabel =
                case Track#track.liked of
                    true -> "★  Liked";
                    _ -> "☆  Like"
                end,
            _ = ui_config(like_button, [{label, LikeLabel}]),
            ok;
        _ ->
            _ = ui_config(now_playing, [{text, "Nothing playing"}]),
            _ = ui_config(like_button, [{label, "☆  Like"}]),
            ok
    end.

play_selected({ok, Track}, State) ->
    play_track(Track, State);
play_selected({error, Reason}, State) ->
    update_status(io_lib:format("Could not change track: ~p", [Reason])),
    State;
play_selected(Other, State) ->
    update_status(io_lib:format("Unexpected playlist reply: ~p", [Other])),
    State.

play_playlist_index(Index, State) ->
    case safe_playlist(get_by_index, [Index]) of
        {ok, Track} when
            Track#track.id =:= State#state.loaded_track_id
        ->
            ?LOG_DEBUG(
                "Ignoring duplicate playlist selection index=~p id=~p",
                [Index, Track#track.id]
            ),
            State;
        {ok, Track} ->
            ?LOG_DEBUG(
                "Playlist selection index=~p id=~p path=~ts",
                [Index, Track#track.id, Track#track.path]
            ),
            play_track(Track, State);
        {error, Reason} ->
            update_status(
                io_lib:format(
                    "Could not select track ~p: ~p",
                    [Index, Reason]
                )
            ),
            State;
        Other ->
            update_status(
                io_lib:format(
                    "Unexpected playlist reply for ~p: ~p",
                    [Index, Other]
                )
            ),
            State
    end.

play_track(Track, State) ->
    case normalize_mpv_path(Track#track.path) of
        {ok, Path} ->
            %% Preserve queue semantics when the user jumps around. Build an
            %% M3U beginning at the selected logical track and let MPV continue
            %% through the remaining playlist naturally. load_file/replace made
            %% the MPV playlist a singleton and was the cause of progression
            %% being lost after a selection.
            case playlist_tail_from_track(Track) of
                {ok, TailTracks} ->
                    play_track_progression(Track, Path, TailTracks, State);
                {error, _Reason} ->
                    %% A track supplied from outside playlist state can still be
                    %% played, but normal UI playlist navigation should always
                    %% use the progression-preserving path above.
                    play_single_track(Track, Path, State)
            end;
        {error, Reason} ->
            update_status(io_lib:format("Cannot play track: ~p", [Reason])),
            State
    end.

playlist_tail_from_track(#track{id = Id}) ->
    case safe_playlist(all) of
        Tracks when is_list(Tracks) ->
            case
                lists:dropwhile(
                    fun({_Index, #track{id = TrackId}}) -> TrackId =/= Id end,
                    Tracks
                )
            of
                [] -> {error, track_not_in_playlist};
                Tail -> {ok, [Track || {_Index, Track} <- Tail]}
            end;
        Other ->
            {error, {playlist_unavailable, Other}}
    end.

play_track_progression(Track, Path, TailTracks, State) ->
    PlaylistFile = selection_playlist_file(),
    case write_selection_playlist(PlaylistFile, TailTracks) of
        ok ->
            PlaylistBin = unicode:characters_to_binary(PlaylistFile),
            case call_mpv(load_list, [PlaylistBin], State) of
                {ok, _Reply, ReadyState} ->
                    commit_playing_track(Track, Path, ReadyState);
                {error, Reason, FailedState} ->
                    update_status(
                        io_lib:format("Could not load selected playlist position: ~p", [Reason])
                    ),
                    FailedState
            end;
        {error, Reason} ->
            update_status(
                io_lib:format("Could not build selected playlist progression: ~p", [Reason])
            ),
            State
    end.

play_single_track(Track, Path, State) ->
    case call_mpv(load_file, [Path], State) of
        {ok, _Reply, ReadyState} ->
            commit_playing_track(Track, Path, ReadyState);
        {error, _Reason, FailedState} ->
            FailedState
    end.

commit_playing_track(Track, Path, ReadyState) ->
    _ = ui_config(now_playing, [{text, display_title(Track)}]),
    case safe_playlist(set_current, [Track#track.id]) of
        {error, PlaylistReason} ->
            update_status(
                io_lib:format(
                    "Playing, but playlist state could not be updated: ~p",
                    [PlaylistReason]
                )
            );
        _ ->
            update_status("Playing")
    end,
    %% Refresh the marker without rebuilding rows unless their content changed.
    _ = refresh_playlist(ReadyState),
    ReadyState#state{
        playback_state = playing,
        loaded_track_id = Track#track.id,
        loaded_track_path = Path
    }.

selection_playlist_file() ->
    Tmp = getenv_default("TMPDIR", "/tmp"),
    filename:join(Tmp, "erm-selected-progression.m3u8").

write_selection_playlist(Path, Tracks) ->
    Body = ["#EXTM3U\n" | [[Track#track.path, "\n"] || Track <- Tracks]],
    file:write_file(Path, unicode:characters_to_binary(Body)).

normalize_mpv_path(Path0) ->
    Path = to_text(Path0),
    case Path of
        [] ->
            {error, empty_media_path};
        _ ->
            case media_ref_exists(Path) of
                true -> {ok, unicode:characters_to_binary(Path)};
                false -> {error, {media_path_not_found, Path}}
            end
    end.

media_ref_exists(Path) ->
    has_uri_scheme(Path) orelse filelib:is_regular(Path).

has_uri_scheme(Path) ->
    case string:find(Path, "://") of
        nomatch -> false;
        _ -> true
    end.

play_or_recover(State) ->
    case mpv_status(State) of
        {ok, Status, StatusState} ->
            case status_has_loaded_media(Status) of
                true ->
                    mpv_action(toggle_pause, [], apply_playback_status(Status, StatusState));
                false ->
                    recover_playback(StatusState)
            end;
        {error, StatusReason, StatusState} ->
            %% If MPV is alive but idle/stopped, some properties can be
            %% unavailable. Recover by loading a track rather than only
            %% toggling pause on an empty backend.
            log_mpv_error(status, StatusReason),
            recover_playback(StatusState)
    end.

recover_playback(State) ->
    case first_playable_track() of
        {ok, Track} ->
            play_track(Track, State);
        {error, RecoverReason} ->
            update_status(io_lib:format("Nothing to play: ~p", [RecoverReason])),
            State#state{
                playback_state = idle, loaded_track_id = undefined, loaded_track_path = undefined
            }
    end.

first_playable_track() ->
    case safe_playlist(current) of
        {ok, Track} ->
            {ok, Track};
        _ ->
            case safe_playlist(get_by_index, [0]) of
                {ok, Track} -> {ok, Track};
                _ -> {error, no_playlist_track}
            end
    end.

stop_playback(State = #state{listening_view = View}) ->
    case call_mpv(stop, [], State#state{listening_view = maps:remove(pending_action, View)}) of
        {ok, _Reply, State1} ->
            _ = ui_config(playback_detail, [{text, "Stopped"}]),
            update_status("Stopped"),
            {ok, stop_visual_beats(State1#state{
                playback_state = stopped, loaded_track_id = undefined, loaded_track_path = undefined
            })};
        {error, StopReason, State1} ->
            {{error, StopReason}, State1}
    end.

restart_backend(State = #state{listening_view = View}) ->
    Reply = safe_apply_quiet(erm_mpv_proc, restart, []),
    State1 = drop_mpv_connection(State#state{
        listening_view = maps:remove(pending_action, View),
        playback_state = idle,
        loaded_track_id = undefined,
        loaded_track_path = undefined
    }),
    case Reply of
        ok ->
            update_status("MPV backend restarted"),
            {ok, State1};
        {error, RestartReason} ->
            update_status(io_lib:format("MPV backend restart failed: ~p", [RestartReason])),
            {{error, RestartReason}, State1};
        Other ->
            update_status(io_lib:format("MPV backend restart returned: ~p", [Other])),
            {Other, State1}
    end.

mpv_status(State) ->
    case call_mpv(status, [], State) of
        {ok, {ok, Status}, State1} when is_map(Status) -> {ok, Status, State1};
        {ok, Status, State1} when is_map(Status) -> {ok, Status, State1};
        {ok, Other, State1} -> {error, {bad_status_reply, Other}, State1};
        {error, StatusReason, State1} -> {error, StatusReason, State1}
    end.

refresh_mpv_status(State = #state{ipc = undefined}) ->
    State;
refresh_mpv_status(State) ->
    case mpv_status(State) of
        {ok, Status, State1} -> apply_playback_status(Status, State1);
        {error, _StatusReason, State1} -> State1
    end.

apply_playback_status(Status, State) when is_map(Status) ->
    update_playback_status(Status, State),
    Path0 = map_value(
        [path, "path", <<"path">>, filename, "filename", <<"filename">>],
        Status,
        undefined
    ),
    Idle = map_value([idle_active, "idle-active", <<"idle-active">>], Status, undefined),
    Paused = map_value([pause, "pause", <<"pause">>], Status, undefined),
    PlaybackState = playback_state(Idle, Paused, Path0),
    LoadedPath = normalize_loaded_path(Path0, State#state.loaded_track_path),
    State1 = State#state{
        playback_state = PlaybackState,
        loaded_track_path = LoadedPath,
        listening_media = case status_has_loaded_media(Status) of
            true -> maps:get(listening_media, Status, #{});
            false -> #{}
        end
    },
    %% MPV is authoritative for automatic end-of-track progression. Whenever
    %% its path advances, mirror that into the persistent playlist manager.
    %% This is metadata/state synchronisation only: it sends no playback
    %% command and therefore cannot interrupt the surviving MPV session.
    Synced = sync_visual_beats(maps:get(visual_clock,Status,undefined),State1),
    render_listening(sync_playlist_position(Path0, Synced)).

sync_visual_beats(#{position_ms:=Pos,speed:=Rate,sampled_ms:=Stamp,stream_index:=Index},
                  S=#state{layout=listening,window=W,show_requested=true,playback_state=playing,
                           loaded_track_path=Path,pending_seek=undefined})
  when W =/= undefined, is_list(Path), is_integer(Index), Index >= 0, is_integer(Pos), Pos >= 0,
       is_integer(Stamp), is_number(Rate), Rate > 0 ->
    case filename:pathtype(Path) of
        absolute -> anchor_visual_beats({Path,Index},Pos,Rate,Stamp,S);
        _ -> stop_visual_beats(S)
    end;
sync_visual_beats(_,S) -> stop_visual_beats(S).

anchor_visual_beats(_,_,_,Stamp,S=#state{beat_sync={_,_,_,_,OldStamp}}) when Stamp < OldStamp ->
    S;
anchor_visual_beats(Media,Pos,Rate,Stamp,S) ->
    Pid = case S#state.beat_sync of
        undefined ->
            {ok,Clock}=erm_dj_beat_clock:start_link(self()),
            Clock;
        {Clock,_,_,_,_} -> Clock
    end,
    ok=erm_dj_beat_clock:sync(Pid,Media,Pos,Rate,Stamp),
    S#state{beat_sync={Pid,Media,Pos,Rate,Stamp}}.

stop_visual_beats(S=#state{beat_sync=undefined}) -> S;
stop_visual_beats(S=#state{beat_sync={Pid,_,_,_,_}}) ->
    erm_dj_beat_clock:stop(Pid),
    case {S#state.window,S#state.layout} of
        {W,listening} when W =/= undefined -> _ = ui_config(dj_now,[{orbit_pulse,0}]);
        _ -> ok
    end,
    S#state{beat_sync=undefined}.

sync_playlist_position(Path0, State) ->
    case has_loaded_path(Path0) of
        false ->
            State;
        true ->
            Path = normalize_loaded_path(Path0, State#state.loaded_track_path),
            case safe_playlist(sync_current_path, [Path]) of
                {ok, Track = #track{}} ->
                    State#state{
                        loaded_track_id = Track#track.id,
                        loaded_track_path = Path
                    };
                _ ->
                    State
            end
    end.

status_has_loaded_media(Status) ->
    Path = map_value(
        [path, "path", <<"path">>, filename, "filename", <<"filename">>], Status, undefined
    ),
    Idle = map_value([idle_active, "idle-active", <<"idle-active">>], Status, undefined),
    has_loaded_path(Path) andalso Idle =/= true.

playback_state(true, _Paused, _Path) ->
    idle;
playback_state(_Idle, true, Path) ->
    case has_loaded_path(Path) of
        true -> paused;
        false -> idle
    end;
playback_state(_Idle, false, Path) ->
    case has_loaded_path(Path) of
        true -> playing;
        false -> idle
    end;
playback_state(_Idle, _Paused, Path) ->
    case has_loaded_path(Path) of
        true -> loaded;
        false -> idle
    end.

has_loaded_path(undefined) -> false;
has_loaded_path(null) -> false;
has_loaded_path(<<>>) -> false;
has_loaded_path([]) -> false;
has_loaded_path({error, _Reason}) -> false;
has_loaded_path(_Path) -> true.

normalize_loaded_path(Path, Previous) when
    Path =:= undefined; Path =:= null; Path =:= <<>>; Path =:= []
->
    Previous;
normalize_loaded_path({error, _Reason}, Previous) ->
    Previous;
normalize_loaded_path(Path, _Previous) when is_binary(Path) ->
    unicode:characters_to_list(Path);
normalize_loaded_path(Path, _Previous) when is_list(Path) ->
    Path;
normalize_loaded_path(Path, _Previous) ->
    to_text(Path).

update_playback_status(Status, State) ->
    Percent = map_value(["percent-pos", <<"percent-pos">>, percent_pos], Status, undefined),
    Position = map_value(["time-pos", <<"time-pos">>, time_pos], Status, undefined),
    Duration = map_value([duration, "duration", <<"duration">>], Status, undefined),
    Paused = map_value([pause, "pause", <<"pause">>], Status, undefined),
    Idle = map_value([idle_active, "idle-active", <<"idle-active">>], Status, undefined),
    case Percent of
        Value when is_number(Value) ->
            _ = ui_config(seek_scale, [{value, clamp(Value * 10, 0, 1000)}]);
        _ ->
            ok
    end,
    _ = ui_config(elapsed_label, [{text, duration_text(Position)}]),
    _ = ui_config(duration_label, [{text, duration_text(Duration)}]),
    Detail =
        case {Idle, Paused} of
            {true, _} -> "Idle";
            {_, true} -> "Paused";
            {_, false} -> "Playing";
            _ -> "Connected"
        end,
    PlaybackDetail = case State#state.layout of
        listening -> listening_detail(State#state.dj_status, Detail);
        _ -> Detail
    end,
    _ = ui_config(playback_detail, [{text, PlaybackDetail}]),
    PlayLabel = case {Idle, Paused} of
        {true, _} -> "Play";
        {_, false} -> "Pause";
        _ -> "Play"
    end,
    _ = case State#state.layout of
        listening -> ok; %% render_play updates the icon and accessibility together.
        _ -> ui_config(play_button, [{label, PlayLabel}, {tooltip, PlayLabel}])
    end,
    Volume = map_value([volume, "volume", <<"volume">>], Status, undefined),
    case Volume of
        V when is_number(V) ->
            _ = ui_config(volume_scale, [{value, clamp(V, 0, 100)}]),
            _ = ui_config(volume_value, [{text, volume_text(round(V))}]);
        _ -> ok
    end,
    ok.

%%%===================================================================
%%% Safe integration helpers
%%%===================================================================

call_or_start(Request) ->
    case whereis(?SERVER) of
        undefined ->
            case start(#{}) of
                {ok, _Pid} -> safe_server_call(Request);
                {error, {already_started, _Pid}} -> safe_server_call(Request);
                Error -> Error
            end;
        _Pid ->
            safe_server_call(Request)
    end.

safe_server_call(Request) ->
    try gen_server:call(?SERVER, Request) of
        Reply -> Reply
    catch
        exit:Reason -> {error, {erm_mpv_unavailable, Reason}}
    end.

safe_mpv_connect(Path) ->
    %% Do not call mpv_ipc:connect/1 directly from the UI process. The process
    %% owner is responsible for starting MPV, validating the socket, and bounding
    %% all IPC calls so a wedged socket cannot freeze media controls.
    case safe_apply_quiet(erm_mpv_proc, ensure_started, [Path]) of
        ok ->
            case whereis(erm_mpv_proc) of
                Pid when is_pid(Pid) -> {ok, Pid};
                undefined -> {error, mpv_proc_not_started}
            end;
        {error, Reason} ->
            {error, Reason};
        Other ->
            {error, {unexpected_ensure_started_reply, Other}}
    end.

safe_mpv(Function, Args) ->
    %% Route every command through the MPV process owner. erm_mpv_proc bounds
    %% the IPC call, ensures the socket exists first, and restarts managed MPV
    %% if a command wedges.
    safe_apply_quiet(erm_mpv_proc, command, [Function, Args, ?MPV_CMD_TIMEOUT_MS]).

mpv_action(Function, Args, State) ->
    case call_mpv(Function, Args, State) of
        {ok, _Reply, NextState} -> NextState;
        {error, _Reason, NextState} -> NextState
    end.

call_mpv(Function, Args, State = #state{ipc = undefined}) ->
    case safe_mpv_connect(ipc_path()) of
        {ok, Ipc} ->
            ConnectedState = State#state{
                ipc = Ipc,
                ipc_monitor = monitor_ipc(Ipc),
                mpv_timer = undefined,
                mpv_retry_ms = ?MPV_RETRY_MS,
                mpv_errors = maps:remove(connect, State#state.mpv_errors)
            },
            call_mpv(Function, Args, ConnectedState);
        {error, Reason} ->
            WaitingState = ensure_mpv_connect(State),
            FailedState = report_mpv_error(Function, Reason, WaitingState),
            {error, Reason, FailedState}
    end;
call_mpv(Function, Args, State) ->
    case safe_mpv(Function, Args) of
        {error, Reason} ->
            FaultState = maybe_drop_mpv_connection(Reason, State),
            FailedState = report_mpv_error(Function, Reason, FaultState),
            {error, Reason, FailedState};
        Reply ->
            {ok, Reply, clear_mpv_error(Function, State)}
    end.

ensure_mpv_connect(State = #state{mpv_timer = undefined}) ->
    Timer = erlang:send_after(0, self(), connect_mpv),
    State#state{mpv_timer = Timer};
ensure_mpv_connect(State) ->
    State.

maybe_drop_mpv_connection(Reason, State) ->
    case mpv_connection_fault(Reason) of
        true -> drop_mpv_connection(State);
        false -> State
    end.

mpv_connection_fault(not_connected) -> true;
mpv_connection_fault({mpv_unavailable, _Reason}) -> true;
mpv_connection_fault({mpv_command_timeout, _Function, _Timeout}) -> true;
mpv_connection_fault({mpv_ipc_connect_failed, _Path, _Reason}) -> true;
mpv_connection_fault({disconnected, _Reason}) -> true;
mpv_connection_fault({exception, _Class, _Reason, _Stacktrace}) -> true;
mpv_connection_fault({erm_mpv_proc_unavailable, _Reason}) -> true;
mpv_connection_fault(mpv_proc_not_started) -> true;
mpv_connection_fault(_) -> false.

drop_mpv_connection(State) ->
    demonitor_ipc(State#state.ipc_monitor),
    ensure_mpv_connect(clear_listening_signal(State#state{
        ipc = undefined,
        ipc_monitor = undefined,
        mpv_retry_ms = ?MPV_RETRY_MS
    })).

mark_mpv_disconnected(Reason, State) ->
    demonitor_ipc(State#state.ipc_monitor),
    Timer = replace_timer(State#state.mpv_timer, 0, connect_mpv),
    DisconnectedState = State#state{
        ipc = undefined,
        ipc_monitor = undefined,
        mpv_timer = Timer,
        mpv_retry_ms = ?MPV_RETRY_MS
    },
    report_mpv_error(disconnected, Reason, clear_listening_signal(DisconnectedState)).

clear_listening_signal(State = #state{layout=listening}) ->
    render_listening(stop_visual_beats(State#state{playback_state=idle,listening_media=#{}}));
clear_listening_signal(State) -> State.

report_mpv_error(Function, Reason, State = #state{mpv_errors = Errors}) ->
    Summary = mpv_error_summary(Reason),
    case maps:get(Function, Errors, undefined) of
        Summary ->
            ok;
        _Previous ->
            log_mpv_error(Function, Reason)
    end,
    case {State#state.layout, Function} of
        {listening, connect} ->
            _ = ui_config(playback_detail, [{text, listening_detail(State#state.dj_status, "Waiting for MPV")}]);
        _ -> update_status(io_lib:format("MPV ~p failed: ~p", [Function, Summary]))
    end,
    State#state{mpv_errors = maps:put(Function, Summary, Errors)}.

clear_mpv_error(Function, State = #state{mpv_errors = Errors}) ->
    State#state{mpv_errors = maps:remove(Function, Errors)}.

mpv_error_summary({exception, Class, Reason, _Stacktrace}) ->
    {Class, Reason};
mpv_error_summary(Reason) ->
    Reason.

log_mpv_error(Function, {exception, Class, Reason, Stacktrace}) ->
    ?LOG_WARNING("MPV command ~p failed: ~p:~p~n~p", [
        Function, Class, Reason, Stacktrace
    ]);
log_mpv_error(Function, Reason) ->
    ?LOG_WARNING("MPV command ~p failed: ~p", [Function, Reason]).

safe_apply_quiet(Module, Function, Args) ->
    _ = code:ensure_loaded(Module),
    case erlang:function_exported(Module, Function, length(Args)) of
        false ->
            {error, {not_exported, Module, Function, length(Args)}};
        true ->
            try apply(Module, Function, Args) of
                Reply -> Reply
            catch
                Class:Reason:Stacktrace ->
                    {error, {exception, Class, Reason, Stacktrace}}
            end
    end.

safe_playlist(Function) ->
    safe_playlist(Function, []).

safe_playlist(Function, Args) ->
    safe_apply_quiet(playlist, Function, Args).

safe_apply(Module, Function, Args) ->
    _ = code:ensure_loaded(Module),
    case erlang:function_exported(Module, Function, length(Args)) of
        false ->
            {error, {not_exported, Module, Function, length(Args)}};
        true ->
            try apply(Module, Function, Args) of
                Reply -> Reply
            catch
                Class:Reason:Stacktrace ->
                    ?LOG_DEBUG("~p:~p/~B failed: ~p:~p~n~p", [
                        Module, Function, length(Args), Class, Reason, Stacktrace
                    ]),
                    {error, {Class, Reason}}
            end
    end.

ui_config(Name, Options) ->
    try
        gtkgs:config(Name, Options)
    catch
        _:_ -> {error, ui_not_ready}
    end.

ui_read(Name, Key) ->
    try
        gtkgs:read(Name, Key)
    catch
        _:_ -> {error, ui_not_ready}
    end.

safe_gtknode4_ready() ->
    try gtknode4:await_ready(0) of
        ok -> ok;
        {error, _Reason} = Error -> Error;
        Other -> {error, {unexpected_gtknode4_status, Other}}
    catch
        exit:{noproc, _} -> {error, gtknode4_not_started};
        Class:Reason:Stacktrace -> {error, {gtknode4_status_failed, Class, Reason, Stacktrace}}
    end.

update_status(Text) ->
    ui_config(status_label, [{text, unicode:characters_to_binary(Text)}]).

best_effort(Fun) ->
    try Fun() of
        _ -> ok
    catch
        _:_ -> ok
    end.

copy_to_clipboard(Value) ->
    case os:find_executable("xclip") of
        false ->
            {error, xclip_not_found};
        Xclip ->
            try
                open_port({spawn_executable, Xclip}, [
                    binary, exit_status, {args, ["-selection", "clipboard"]}
                ])
            of
                Port ->
                    write_clipboard_port(
                        Port,
                        unicode:characters_to_binary(to_text(Value))
                    )
            catch
                Class:Reason -> {error, {clipboard_failed, Class, Reason}}
            end
    end.

write_clipboard_port(Port, Data) ->
    try port_command(Port, Data) of
        true -> ok;
        false -> {error, clipboard_port_closed}
    catch
        Class:Reason -> {error, {clipboard_write_failed, Class, Reason}}
    after
        safe_port_close(Port)
    end.

safe_port_close(Port) when is_port(Port) ->
    try erlang:port_close(Port) of
        _ -> ok
    catch
        error:badarg -> ok
    end;
safe_port_close(_Port) ->
    ok.

monitor_ipc(Ipc) when is_pid(Ipc) ->
    erlang:monitor(process, Ipc);
monitor_ipc(Ipc) when is_port(Ipc) ->
    erlang:monitor(port, Ipc);
monitor_ipc(_Ipc) ->
    undefined.

demonitor_ipc(undefined) ->
    ok;
demonitor_ipc(MonitorRef) when is_reference(MonitorRef) ->
    _ = erlang:demonitor(MonitorRef, [flush]),
    ok.

monitor_registered_process(Name) ->
    case whereis(Name) of
        Pid when is_pid(Pid) -> erlang:monitor(process, Pid);
        undefined -> undefined
    end.

demonitor_ref(undefined) ->
    ok;
demonitor_ref(MonitorRef) when is_reference(MonitorRef) ->
    _ = erlang:demonitor(MonitorRef, [flush]),
    ok.

%%%===================================================================
%%% Formatting and utility helpers
%%%===================================================================

display_title(Track) ->
    filename:basename(Track#track.path).

short_cid(Value) ->
    Text = to_text(Value),
    case length(Text) > 16 of
        true -> lists:sublist(Text, 8) ++ "…" ++ lists:nthtail(length(Text) - 6, Text);
        false -> Text
    end.

volume_text(Volume) ->
    io_lib:format("~B%", [Volume]).

duration_text(Value) when is_number(Value), Value >= 0 ->
    Total = trunc(Value),
    Hours = Total div 3600,
    Minutes = (Total rem 3600) div 60,
    Seconds = Total rem 60,
    case Hours of
        0 -> io_lib:format("~B:~2..0B", [Minutes, Seconds]);
        _ -> io_lib:format("~B:~2..0B:~2..0B", [Hours, Minutes, Seconds])
    end;
duration_text(_) ->
    "0:00".

map_value([], _Map, Default) ->
    Default;
map_value([Key | Rest], Map, Default) ->
    case maps:find(Key, Map) of
        {ok, Value} -> Value;
        error -> map_value(Rest, Map, Default)
    end.

clamp(Value, Min, _Max) when Value < Min -> Min;
clamp(Value, _Min, Max) when Value > Max -> Max;
clamp(Value, _Min, _Max) -> Value.

ipc_path() ->
    getenv_default("MPV_IPC", "/tmp/mpv.sock").

getenv_default(Name, Default) ->
    case os:getenv(Name) of
        false -> Default;
        "" -> Default;
        Value -> Value
    end.

to_text(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
to_text(Value) when is_atom(Value) -> atom_to_list(Value);
to_text(Value) when is_list(Value) -> lists:flatten(Value);
to_text(Value) -> lists:flatten(io_lib:format("~p", [Value])).

replace_timer(undefined, Delay, Message) ->
    erlang:send_after(Delay, self(), Message);
replace_timer(Timer, Delay, Message) ->
    cancel_timer(Timer),
    erlang:send_after(Delay, self(), Message).

replace_tagged_timer(Timer, Delay, Tag) ->
    cancel_timer(Timer),
    Token = make_ref(),
    TimerRef = erlang:send_after(Delay, self(), {Tag, Token}),
    {TimerRef, Token}.

cancel_timer(undefined) ->
    ok;
cancel_timer({TimerRef, _Token}) when is_reference(TimerRef) ->
    _ = erlang:cancel_timer(TimerRef),
    ok;
cancel_timer(Timer) ->
    _ = erlang:cancel_timer(Timer),
    ok.

options_map(Map) when is_map(Map) -> Map;
options_map(List) when is_list(List) -> maps:from_list(List);
options_map(undefined) -> #{}.
