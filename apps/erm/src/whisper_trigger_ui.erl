%%%-------------------------------------------------------------------
%%% @doc
%%% ERM voice backend settings and live listener controls.
%%%
%%% erm_voice_settings owns the saved configuration. Each capture service
%%% owns its own live status. A narrow-window
%%% breakpoint converts horizontal action rows to vertical rows for touch and
%%% phone-sized displays.
%%%-------------------------------------------------------------------
-module(whisper_trigger_ui).
-behaviour(gen_server).

-export([
    start/0,
    start_link/0,
    start_link/1,
    child_spec/1,
    show/0,
    show_settings/0,
    stop/0,
    refresh/0,
    status/0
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
-define(DEFAULT_REFRESH_MS, 500).
-define(COMPACT_WIDTH, 520).
-define(ACTION_TIMEOUT_MS, 10000).

-record(state, {
    window = undefined,
    refresh_ms = ?DEFAULT_REFRESH_MS,
    refresh_timer = undefined,
    compact = false,
    page = dashboard,
    pending = undefined,
    input_sources = [],
    selected_source = undefined,
    last_status = #{},
    form_initialized = false,
    settings = undefined,
    draft_backend = undefined,
    draft_enabled = false
}).

%%%===================================================================
%%% Public API
%%%===================================================================

start() ->
    case whereis(?SERVER) of
        undefined ->
            try gtkgs:start() of
                _GtkServer -> gen_server:start({local, ?SERVER}, ?MODULE, #{}, [])
            catch
                Class:Reason -> {error, {gtkgs_start_failed, Class, Reason}}
            end;
        Pid ->
            {ok, Pid}
    end.

start_link() ->
    start_link(#{}).

start_link(Opts) when is_map(Opts) ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, Opts, []).

child_spec(Opts) when is_map(Opts) ->
    #{
        id => ?MODULE,
        start => {?MODULE, start_link, [Opts]},
        restart => transient,
        shutdown => 5000,
        type => worker,
        modules => [?MODULE]
    }.

show() ->
    case whereis(?SERVER) of
        undefined -> start();
        _Pid -> call_if_started(show)
    end.

%% Both the DJ and the voice widget open the same owner-local GTK window.
show_settings() ->
    case start() of
        {ok, _} -> gen_server:call(?SERVER, show_settings, 10000);
        {error, {already_started, _}} -> gen_server:call(?SERVER, show_settings, 10000);
        Error -> Error
    end.

stop() ->
    case whereis(?SERVER) of
        undefined -> ok;
        _Pid -> gen_server:stop(?SERVER)
    end.

refresh() ->
    call_if_started(refresh).

status() ->
    call_if_started(status).

call_if_started(Request) ->
    case whereis(?SERVER) of
        undefined -> {error, not_started};
        _Pid -> gen_server:call(?SERVER, Request, 2000)
    end.

%%%===================================================================
%%% gen_server callbacks
%%%===================================================================

init(Opts) ->
    process_flag(trap_exit, true),
    RefreshMs = refresh_interval(maps:get(refresh_ms, Opts, ?DEFAULT_REFRESH_MS)),
    case whereis(gtkgs) of
        undefined ->
            {stop, gtkgs_not_started};
        GtkServer ->
            try build_ui(GtkServer) of
                Window ->
                    State0 = #state{window = Window, refresh_ms = RefreshMs},
                    State1 = refresh_status(load_settings(State0)),
                    {ok, schedule_refresh(State1)}
            catch
                Class:Reason:Stacktrace ->
                    _ = safe_destroy(main_window),
                    {stop, {ui_build_failed, Class, Reason, Stacktrace}}
            end
    end.

handle_call(refresh, _From, State0) ->
    State1 = refresh_status(State0),
    {reply, ok, State1};
handle_call(show_settings, _From, State) ->
    safe_config(main_window, [{show, true}]),
    {reply, ok, switch_page(settings, State)};
handle_call(show, _From, State) ->
    safe_config(main_window, [{show, true}, {present, true}]),
    {reply, ok, State};
handle_call(status, _From, State) ->
    {reply,
        #{
            window => State#state.window,
            compact => State#state.compact,
            page => State#state.page,
            pending => pending_action(State#state.pending),
            selected_source => State#state.selected_source,
            backend => State#state.last_status
        },
        State};
handle_call(_Request, _From, State) ->
    {reply, {error, unsupported_call}, State}.

handle_cast(_Message, State) ->
    {noreply, State}.

handle_info(refresh_status, State0) ->
    State1 = refresh_status(State0#state{refresh_timer = undefined}),
    {noreply, schedule_refresh(State1)};
handle_info(
    {backend_action_result, Ref, Action, Result},
    State0 = #state{pending = #{ref := Ref}}
) ->
    State1 = clear_pending(State0),
    set_feedback(action_feedback(Action, Result), result_kind(Result)),
    Next = case {Action, Result} of
        {voice_settings, {ok, Settings}} when is_map(Settings) -> fill_settings(Settings, State1);
        _ -> State1
    end,
    {noreply, refresh_status(Next)};
handle_info(
    {backend_action_timeout, Ref},
    State0 = #state{pending = #{ref := Ref, worker := Worker, action := Action}}
) ->
    exit(Worker, kill),
    State1 = clear_pending(State0),
    set_feedback([action_name(Action), " timed out."], error),
    {noreply, refresh_status(State1)};
handle_info({backend_action_result, _Ref, _Action, _Result}, State) ->
    {noreply, State};
handle_info({backend_action_timeout, _Ref}, State) ->
    {noreply, State};
handle_info({gtkgs, main_window, destroy, _Data, _Args}, State) ->
    {stop, normal, State};
handle_info({gtkgs, main_window, configure, _Data, Args}, State0) ->
    {noreply, apply_responsive_layout(event_width(Args), State0)};
handle_info({gtkgs, dashboard_button, click, _Data, _Args}, State) ->
    {noreply, switch_page(dashboard, State)};
handle_info({gtkgs, inputs_button, click, _Data, _Args}, State) ->
    {noreply, switch_page(inputs, State)};
handle_info({gtkgs, settings_button, click, _Data, _Args}, State) ->
    {noreply, switch_page(settings, State)};
handle_info({gtkgs, start_button, click, _Data, _Args}, State) ->
    {noreply, run_action(start, fun whisper_trigger_srv:start_listening/0, State)};
handle_info({gtkgs, stop_button, click, _Data, _Args}, State) ->
    {noreply, run_action(stop, fun whisper_trigger_srv:stop_listening/0, State)};
handle_info({gtkgs, restart_button, click, _Data, _Args}, State) ->
    {noreply, run_action(restart, fun whisper_trigger_srv:restart_listening/0, State)};
handle_info({gtkgs, cleanup_button, click, _Data, _Args}, State) ->
    {noreply, run_action(cleanup, fun whisper_trigger_srv:cleanup_existing/0, State)};
handle_info({gtkgs, refresh_button, click, _Data, _Args}, State0) ->
    set_feedback(<<"Status refreshed">>, info),
    {noreply, refresh_status(State0)};
handle_info({gtkgs, input_list, select, _Data, Args}, State0) ->
    case selected_source(Args, State0#state.input_sources) of
        {ok, Source} ->
            safe_config(selected_input_label, [
                {text, ["Selected: ", source_name(Source)]}
            ]),
            {noreply, State0#state{selected_source = Source}};
        error ->
            {noreply, State0}
    end;
handle_info({gtkgs, apply_source_button, click, _Data, _Args}, State) ->
    {noreply, apply_selected_source(State)};
handle_info({gtkgs, backend_picker, select, _, [Index, _, true]},
            State = #state{pending = undefined}) when is_integer(Index), Index >= 0, Index < 3 ->
    Backend = lists:nth(Index + 1, backend_names()),
    %% GTK can report the selection just restored after a successful save.
    %% Only a change of selection represents a new draft.
    case Backend =:= State#state.draft_backend of
        true -> {noreply, State};
        false ->
            set_backend_fields(Backend),
            set_feedback(["Selected ", backend_label(Backend), ". Save to apply."], info),
            safe_config(whisper_paths, [{show, false}]),
            safe_config(stream_options, [{show, Backend =:= whisper_cpp andalso
                is_pid(whereis(whisper_trigger_srv))}]),
            {noreply, State#state{draft_backend = Backend}}
    end;
handle_info({gtkgs, wake_toggle, click, _, _}, State = #state{pending = undefined}) ->
    Enabled = not State#state.draft_enabled,
    set_wake_toggle(Enabled),
    set_feedback("Save to apply the wake-listening change.", info),
    {noreply, State#state{draft_enabled = Enabled}};
handle_info({gtkgs, open_voice_training, click, _, _}, State) ->
    {noreply, run_action(open_training, fun erm_voice_widget:start/0, State)};
handle_info({gtkgs, apply_voice_settings, click, _Data, _Args}, State) ->
    {noreply, save_settings(State)};
handle_info({gtkgs, Entry, keypress, _Data, ['Return' | _]}, State)
        when Entry =:= trigger_entry; Entry =:= stream_entry; Entry =:= cli_entry; Entry =:= model_entry ->
    {noreply, save_settings(State)};
handle_info({gtkgs, apply_timing_button, click, _Data, _Args}, State) ->
    {noreply, apply_timing(State)};
handle_info({gtkgs, echo_button, click, _Data, _Args}, State) ->
    {noreply, toggle_configuration(echo_output, echo, State)};
handle_info({gtkgs, auto_cleanup_button, click, _Data, _Args}, State) ->
    {noreply, toggle_configuration(cleanup_existing, auto_cleanup, State)};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    cancel_refresh(State#state.refresh_timer),
    cancel_pending(State#state.pending),
    _ = safe_destroy(State#state.window),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%%===================================================================
%%% UI construction
%%%===================================================================

build_ui(GtkServer) ->
    Window = widget(window, main_window, GtkServer, [
        {title, "ERM Voice"},
        {width, 560},
        {height, 720},
        {min_width, 0},
        {min_height, 0},
        {show, false}
    ]),
    Scroll = widget(scrolled, voice_scroll, Window, [
        {orient, vertical}, {expand, true}, {hscroll, never}, {vscroll, automatic}
    ]),
    _Root = widget(frame, root, Scroll, box_opts(vertical, 12, 12)),

    _Header = widget(frame, header, root, box_opts(vertical, 4, 0)),
    _Title = widget(label, title_label, header, [
        {text, "ERM Voice"}, {align, start}, {css_class, title}
    ]),
    _StatusCard = widget(frame, status_card, root, card_opts()),
    _StatusHeading = widget(label, status_heading, status_card, [
        {text, "STATUS"}, {align, start}, {css_class, section_heading}
    ]),
    _StatusLabel = widget(label, status_label, status_card, [
        {text, "● Checking service…"},
        {align, start},
        {wrap, true},
        {css_class, status_pending}
    ]),
    _StatusDetail = widget(label, status_detail, status_card, [
        {text, "Waiting for runtime status"},
        {align, start},
        {wrap, true},
        {selectable, true}
    ]),
    _ActivityHeading = widget(label, activity_heading, status_card, [
        {text, "Latest activity"}, {align, start}, {css_class, dim_label}
    ]),
    _Activity = widget(label, activity_label, status_card, [
        {text, "No speech activity yet"},
        {align, start},
        {wrap, true},
        {selectable, true},
        {lines, 3},
        {ellipsize, 'end'}
    ]),
    _Metrics = widget(label, metrics_label, status_card, [
        {text, "Transcripts 0  ·  Triggers 0"},
        {align, start},
        {wrap, true},
        {css_class, dim_label}
    ]),

    _Navigation = widget(frame, navigation, root, box_opts(horizontal, 8, 0)),
    _DashboardButton = touch_button(
        dashboard_button, navigation, "Dashboard", suggested_action
    ),
    _InputsButton = touch_button(inputs_button, navigation, "Inputs", flat),
    _SettingsButton = touch_button(settings_button, navigation, "Settings", flat),

    _Pages = widget(frame, pages, root, box_opts(vertical, 0, 0)),
    _DashboardPage = widget(
        frame, dashboard_page, pages, [{show, true} | box_opts(vertical, 12, 0)]
    ),
    _InputPage = widget(
        frame, input_page, pages, [{show, false} | box_opts(vertical, 12, 0)]
    ),
    _SettingsPage = widget(
        frame, settings_page, pages, [{show, false} | box_opts(vertical, 12, 0)]
    ),

    _Primary = widget(
        frame, primary_actions, dashboard_page, box_opts(horizontal, 10, 0)
    ),
    _Start = touch_button(start_button, primary_actions, "Start listening", suggested_action),
    _Stop = touch_button(stop_button, primary_actions, "Stop", destructive_action),
    _Secondary = widget(
        frame, secondary_actions, dashboard_page, box_opts(horizontal, 10, 0)
    ),
    _Restart = touch_button(restart_button, secondary_actions, "Restart", normal),
    _Cleanup = touch_button(cleanup_button, secondary_actions, "Clean stale", normal),
    _Refresh = touch_button(refresh_button, secondary_actions, "Refresh", flat),

    _InputCard = widget(frame, input_card, input_page, card_opts()),
    _InputHeading = widget(label, input_heading, input_card, [
        {text, "INPUT SOURCE"}, {align, start}, {css_class, section_heading}
    ]),
    _InputHelp = widget(label, input_help, input_card, [
        {text, "Select a microphone, then apply. Changing input restarts listening safely."},
        {align, start},
        {wrap, true},
        {css_class, dim_label}
    ]),
    _InputList = widget(listbox, input_list, input_card, [
        {items, ["System default"]},
        {height_request, 120},
        {hexpand, true},
        {vexpand, false},
        {single_selection, true}
    ]),
    _SelectedInput = widget(label, selected_input_label, input_card, [
        {text, "Selected: System default"}, {align, start}, {wrap, true}
    ]),
    _ApplySource = touch_button(
        apply_source_button, input_card, "Use selected input", suggested_action
    ),

    _ConfigCard = widget(frame, config_card, settings_page, card_opts()),
    build_settings_form(),
    _Legacy = widget(frame, stream_options, config_card, box_opts(vertical, 8, 0)),

    _TimingRow = widget(frame, timing_row, stream_options, box_opts(horizontal, 10, 0)),
    _DedupeGroup = widget(frame, dedupe_group, timing_row, box_opts(vertical, 4, 0)),
    _DedupeLabel = widget(label, dedupe_label, dedupe_group, [
        {text, "Repeat filter (ms)"}, {align, start}
    ]),
    _DedupeEntry = widget(entry, dedupe_entry, dedupe_group, [
        {text, "3000"}, {input_purpose, digits}, {hexpand, true}
    ]),
    _DebounceGroup = widget(frame, debounce_group, timing_row, box_opts(vertical, 4, 0)),
    _DebounceLabel = widget(label, debounce_label, debounce_group, [
        {text, "Trigger cooldown (ms)"}, {align, start}
    ]),
    _DebounceEntry = widget(entry, debounce_entry, debounce_group, [
        {text, "3000"}, {input_purpose, digits}, {hexpand, true}
    ]),
    _ApplyTiming = touch_button(apply_timing_button, stream_options, "Apply timing", normal),

    _ToggleRow = widget(frame, toggle_row, stream_options, box_opts(horizontal, 10, 0)),
    _Echo = touch_button(echo_button, toggle_row, "Output logs: On", normal),
    _AutoCleanup = touch_button(
        auto_cleanup_button, toggle_row, "Auto-clean stale: On", normal
    ),

    _VoiceCard = widget(frame, voice_card, dashboard_page, card_opts()),
    _VoiceHeading = widget(label, voice_heading, voice_card, [
        {text, "VOICE COMMAND"}, {align, start}, {css_class, section_heading}
    ]),
    _VoiceCommand = widget(label, voice_command_label, voice_card, [
        {text, "Say your wake phrase, then a command."},
        {align, start},
        {wrap, true},
        {selectable, true}
    ]),
    _VoiceResult = widget(label, voice_result_label, voice_card, [
        {text, "Ready"}, {align, start}, {wrap, true}, {selectable, true}
    ]),

    _RuntimeCard = widget(frame, runtime_card, dashboard_page, card_opts()),
    _RuntimeHeading = widget(label, runtime_heading, runtime_card, [
        {text, "RUNTIME"}, {align, start}, {css_class, section_heading}
    ]),
    _RuntimeDetail = widget(label, runtime_detail, runtime_card, [
        {text, "Runtime information unavailable"},
        {align, start},
        {wrap, true},
        {selectable, true},
        {css_class, monospace}
    ]),

    _Feedback = widget(label, feedback_label, root, [
        {text, "Ready"},
        {align, start},
        {wrap, true},
        {css_class, dim_label},
        {accessible_role, status}
    ]),
    ok = expect_ok(gtkgs:sync()),
    ok = expect_ok(gtkgs:config(Window, [{show, true}])),
    ok = expect_ok(gtkgs:sync()),
    Window.

build_settings_form() ->
    field_label(backend_label, config_card, "Wake-word backend"),
    widget(listbox, backend_picker, config_card, [
        {items, [backend_label(B) || B <- backend_names()]},
        {selection, single}, {hexpand, true}, {height, 146}
    ]),
    settings_note(backend_help, config_card, ""),
    settings_note(listener_status, config_card, ""),
    touch_button(open_voice_training, config_card, "Open voice training", normal),
    touch_button(wake_toggle, config_card, "Wake listening off", normal),
    widget(frame, wake_fields, config_card, box_opts(vertical, 4, 0)),
    field_label(trigger_label, wake_fields, "Wake phrases (comma-separated)"),
    widget(entry, trigger_entry, wake_fields, [
        {placeholder, "computer, hey computer"}, {hexpand, true}, {accessible_label, "Wake phrases"}
    ]),
    widget(frame, stream_fields, config_card, box_opts(vertical, 4, 0)),
    path_field(stream_label, stream_entry, stream_fields, "Whisper stream executable"),
    path_field(cli_label, cli_entry, config_card, "Whisper CLI for DJ Talk"),
    path_field(model_label, model_entry, config_card, "Whisper model"),
    settings_note(whisper_paths, config_card, ""),
    touch_button(apply_voice_settings, config_card, "Save voice settings", suggested_action).

field_label(Name, Parent, Text) ->
    widget(label, Name, Parent, [{text, Text}, {align, start}, {wrap, true}]).

settings_note(Name, Parent, Text) ->
    widget(label, Name, Parent, [{text, Text}, {align, start}, {wrap, true}, {class, "dim-label"}]).

path_field(Label, Entry, Parent, Title) ->
    field_label(Label, Parent, Title),
    widget(entry, Entry, Parent, [{placeholder, "Automatic"}, {hexpand, true}, {accessible_label, Title}]).

backend_names() -> [whisper_cpp, native, phrases].
backend_label(whisper_cpp) -> "Whisper";
backend_label(native) -> "Whisper with speaker verification";
backend_label(phrases) -> "Trained phrases (experimental)".

widget(Type, Name, Parent, Options) ->
    case gtkgs:create(Type, Name, Parent, Options) of
        {gtkgs_ref, _, _} = Ref -> Ref;
        {error, Reason} -> error({widget_create_failed, Name, Reason})
    end.

touch_button(Name, Parent, Label, CssClass) ->
    widget(button, Name, Parent, [
        {label, Label},
        {min_height, 48},
        {hexpand, true},
        {class, button_class(CssClass)},
        {focusable, true}
    ]).

button_class(suggested_action) -> "suggested-action";
button_class(destructive_action) -> "destructive-action";
button_class(flat) -> "flat";
button_class(normal) -> "text-button".

box_opts(Orientation, Spacing, Margin) ->
    [
        {orient, Orientation},
        {spacing, Spacing},
        {margin, Margin},
        {hexpand, true}
    ].

card_opts() ->
    [
        {orient, vertical},
        {spacing, 8},
        {margin, 12},
        {hexpand, true},
        {css_class, card}
    ].

expect_ok(ok) -> ok;
expect_ok({ok, _}) -> ok;
expect_ok({error, Reason}) -> error({gtk_sync_failed, Reason}).

%%%===================================================================
%%% Backend status and actions
%%%===================================================================

refresh_status(State0) ->
    case State0#state.settings of
        #{backend := Backend, enabled := Enabled} ->
            case backend_status(Backend) of
                {ok, Status} when Backend =:= whisper_cpp -> update_available_status(Status, State0);
                {ok, Status} -> update_other_backend(Backend, Status, State0);
                {error, Reason} -> update_unavailable_status(Reason, Enabled, State0)
            end;
        undefined -> update_unavailable_status(settings_unavailable, false, State0)
    end.

backend_status(Backend) ->
    Service = case Backend of
        whisper_cpp -> whisper_trigger_srv;
        native -> erm_native_voice;
        phrases -> erm_phrase_voice
    end,
    try gen_server:call(Service, status, 1000) of
        Status when is_map(Status) -> {ok, Status#{voice => voice_status()}};
        Other -> {error, {unexpected_status, Other}}
    catch exit:{noproc, _} -> {error, not_started};
          exit:Reason -> {error, Reason}
    end.

update_other_backend(Backend, Status, State) ->
    Ready = maps:get(ready, Status, false),
    Text = case {Backend, Ready, Status} of
        {_, false, #{error := Error}} when Error =/= undefined -> "Listener needs attention";
        {_, false, _} -> "Waiting for backend";
        {native, true, #{enrolled := false, speaker_settings := #{require_speaker := true}}} ->
            "Speaker enrolment required";
        {phrases, true, #{observe_only := true}} -> "Observing audio only";
        {native, true, #{muted := true}} -> "Microphone muted";
        {phrases, true, #{listening := true}} -> "Listening for a trained phrase";
        {phrases, true, _} -> "Phrase listener on standby";
        _ -> "Voice backend ready"
    end,
    safe_config(listener_status, [{text, [backend_label(Backend), " · ", Text]}]),
    safe_config(status_label, [{text, Text}]),
    safe_config(status_detail, [{text, [backend_label(Backend), error_detail(maps:get(error, Status, undefined))]}]),
    update_voice_status(maps:get(voice, Status, #{})),
    show_stream_controls(false, State),
    State#state{last_status = Status}.

show_stream_controls(Show, State) ->
    safe_config(stream_options, [{show, Show andalso State#state.draft_backend =:= whisper_cpp}]),
    lists:foreach(fun(Name) -> safe_config(Name, [{show, Show}]) end,
        [activity_heading, activity_label, metrics_label, runtime_card, primary_actions,
         secondary_actions, inputs_button]).

update_available_status(Status, State0) ->
    show_stream_controls(true, State0),
    Listening = maps:get(listening, Status, false),
    LastError = maps:get(last_error, Status, undefined),
    safe_config(listener_status, [{text, ["Whisper · ", status_title(Listening, LastError)]}]),
    safe_config(status_label, [
        {text, status_title(Listening, LastError)},
        {css_class, status_class(Listening, LastError)}
    ]),
    safe_config(status_detail, [{text, status_detail(Status)}]),
    safe_config(activity_label, [{text, activity_text(Status)}]),
    safe_config(metrics_label, [{text, metrics_text(Status)}]),
    safe_config(runtime_detail, [{text, runtime_text(Status)}]),
    update_voice_status(maps:get(voice, Status, #{})),
    update_action_sensitivity(Listening, State0#state.pending),
    update_toggle_labels(Status),
    Sources = maps:get(input_sources, Status, []),
    State1 = update_source_list(Sources, State0),
    State2 = initialize_form(Status, State1),
    State2#state{last_status = Status}.

update_unavailable_status(Reason, Enabled, State0) ->
    {Title, Detail} = case {Enabled, Reason} of
        {false, not_started} -> {"Wake listening off", "Use Talk for push-to-talk requests."};
        {_, not_started} -> {"Wake listener stopped", "Check the selected backend in Settings."};
        {_, settings_unavailable} -> {"Voice settings unavailable", "Reopen Settings to retry."};
        _ -> {"Wake listener unavailable", format_term(Reason)}
    end,
    safe_config(listener_status, [{text, Title}]),
    safe_config(status_label, [{text, Title}]),
    safe_config(status_detail, [{text, Detail}]),
    update_voice_status(#{}),
    show_stream_controls(false, State0),
    State0#state{last_status = #{error => Reason}}.

voice_status() ->
    try gen_server:call(erm_voice, status, 100) of
        V when is_map(V) -> V;
        _ -> #{}
    catch
        exit:_ -> #{}
    end.

update_voice_status(Voice) ->
    Command = maps:get(last_command, Voice, undefined),
    safe_config(voice_command_label, [
        {text,
            case Command of
                undefined -> "Say your wake phrase, then a command.";
                _ -> Command
            end}
    ]),
    Text =
        case Voice of
            #{busy := true} -> "Working…";
            #{phase := capturing} -> "Listening for your command…";
            #{last_result := Result} -> voice_result_text(Result);
            _ -> "Voice actions are unavailable or disabled."
        end,
    safe_config(voice_result_label, [{text, Text}]).
voice_result_text(undefined) ->
    "Ready";
voice_result_text(ok) ->
    "Done";
voice_result_text({ok, #{action := answer, text := Text}}) ->
    Text;
voice_result_text({ok, #{playing := Title}}) ->
    ["Playing: ", Title];
voice_result_text({ok, #{title := Title, artist := Artist}}) ->
    [Title, " — ", Artist];
voice_result_text({ok, _}) ->
    "Done";
voice_result_text({error, song_not_found}) ->
    "No matching song in the playlist.";
voice_result_text({error, {ambiguous_song, _}}) ->
    "Several songs match. Repeat with the artist name.";
voice_result_text({error, busy}) ->
    "A command is already running. Please try again.";
voice_result_text({error, cancelled}) ->
    "Cancelled";
voice_result_text({error, negated_command}) ->
    "No action taken.";
voice_result_text({error, no_action}) ->
    "Please say one clear command.";
voice_result_text({error, no_ecai_sources}) ->
    "No matching knowledge sources were found.";
voice_result_text({error, ecai_base_dir_not_configured}) ->
    "Set the ECAI index directory to use knowledge questions.";
voice_result_text({error, {action, timeout}}) ->
    "The action timed out; its outcome is uncertain. Check the player before repeating.";
voice_result_text({error, _}) ->
    "The command could not be completed. Details are in the log.";
voice_result_text(_) ->
    "Command completed.".

status_title(true, _LastError) -> "● Listening";
status_title(false, undefined) -> "○ Ready · listening stopped";
status_title(false, _LastError) -> "● Listener needs attention".

status_class(true, _LastError) -> status_ok;
status_class(false, undefined) -> status_idle;
status_class(false, _LastError) -> status_error.

status_detail(Status) ->
    Source = maps:get(input_source, Status, #{}),
    [
        "Input: ",
        source_name(Source),
        "  ·  PID: ",
        value_text(maps:get(os_pid, Status, undefined)),
        "  ·  Uptime: ",
        duration_text(maps:get(uptime_ms, Status, undefined)),
        error_detail(maps:get(last_error, Status, undefined))
    ].

error_detail(undefined) -> [];
error_detail(Reason) -> ["\nLast error: ", format_term(Reason)].

activity_text(Status) ->
    case maps:get(last_transcript, Status, undefined) of
        undefined ->
            case maps:get(last_output, Status, undefined) of
                undefined ->
                    "Waiting for speech…";
                Output ->
                    [
                        Output, "\n", age_text(maps:get(last_output_at_ms, Status, undefined))
                    ]
            end;
        Transcript ->
            [
                Transcript,
                "\n",
                age_text(maps:get(last_transcript_at_ms, Status, undefined))
            ]
    end.

metrics_text(Status) ->
    [
        "Transcripts ",
        value_text(maps:get(transcript_count, Status, 0)),
        "  ·  Triggers ",
        value_text(maps:get(trigger_count, Status, 0)),
        "  ·  Last trigger ",
        age_text(maps:get(last_trigger_at_ms, Status, undefined))
    ].

runtime_text(Status) ->
    [
        "Model: ",
        filename:basename(to_list(maps:get(model, Status, <<"unknown">>))),
        "\n",
        "Executable: ",
        to_list(maps:get(bin, Status, <<"unknown">>)),
        "\n",
        "Host trigger: ",
        to_list(maps:get(hostname, Status, <<"unknown">>))
    ].

update_toggle_labels(Status) ->
    Config = maps:get(configuration, Status, Status),
    safe_config(echo_button, [
        {label,
            toggle_label(
                "Output logs", maps:get(echo_output, Config, true)
            )}
    ]),
    safe_config(auto_cleanup_button, [
        {label,
            toggle_label(
                "Auto-clean stale", maps:get(cleanup_existing, Config, true)
            )}
    ]).

toggle_label(Label, true) -> [Label, ": On"];
toggle_label(Label, false) -> [Label, ": Off"].

update_source_list(Sources, State = #state{input_sources = Sources}) ->
    State;
update_source_list(Sources, State) ->
    Items = [source_list_text(Source) || Source <- Sources],
    safe_config(input_list, [{items, Items}]),
    Current = current_source(Sources),
    safe_config(selected_input_label, [{text, ["Current: ", source_name(Current)]}]),
    State#state{
        input_sources = Sources,
        selected_source = Current
    }.

initialize_form(_Status, State = #state{form_initialized = true}) ->
    State;
initialize_form(Status, State) ->
    Config = maps:get(configuration, Status, Status),
    safe_config(dedupe_entry, [
        {text,
            value_text(
                maps:get(output_dedupe_ms, Config, 3000)
            )}
    ]),
    safe_config(debounce_entry, [
        {text,
            value_text(
                maps:get(debounce_ms, Config, 3000)
            )}
    ]),
    State#state{form_initialized = true}.

run_action(_Action, _Fun, State = #state{pending = Pending}) when Pending =/= undefined ->
    set_feedback("Please wait for the current action to finish.", warning),
    State;
run_action(Action, Fun, State0) ->
    Parent = self(),
    Ref = make_ref(),
    Worker = spawn(fun() ->
        Result =
            try Fun() of
                Value -> Value
            catch
                Class:Reason:Stacktrace -> {error, {Class, Reason, Stacktrace}}
            end,
        Parent ! {backend_action_result, Ref, Action, Result}
    end),
    Timer = case Action of
        %% A settings transaction owns its bounded runtime switch and rollback.
        voice_settings -> undefined;
        _ -> erlang:send_after(?ACTION_TIMEOUT_MS, self(), {backend_action_timeout, Ref})
    end,
    Pending = #{action => Action, ref => Ref, worker => Worker, timer => Timer},
    set_feedback(action_pending_text(Action), info),
    set_pending(Pending, State0).

clear_pending(State = #state{pending = Pending}) ->
    cancel_pending(Pending),
    safe_config(config_card, [{enable, true}]),
    update_action_sensitivity(
        maps:get(listening, State#state.last_status, false), undefined
    ),
    State#state{pending = undefined}.

set_pending(Pending, State) ->
    safe_config(config_card, [{enable, false}]),
    update_action_sensitivity(
        maps:get(listening, State#state.last_status, false), Pending
    ),
    State#state{pending = Pending}.

pending_action(undefined) -> undefined;
pending_action(#{action := Action}) -> Action.

cancel_pending(undefined) ->
    ok;
cancel_pending(#{timer := undefined}) -> ok;
cancel_pending(#{timer := Timer}) ->
    _ = erlang:cancel_timer(Timer),
    ok.

update_action_sensitivity(_Listening, Pending) when Pending =/= undefined ->
    set_enabled(
        [
            start_button,
            stop_button,
            restart_button,
            cleanup_button,
            apply_source_button,
            apply_timing_button,
            echo_button,
            auto_cleanup_button
        ],
        false
    );
update_action_sensitivity(Listening, undefined) ->
    safe_config(start_button, [{enable, not Listening}]),
    safe_config(stop_button, [{enable, Listening}]),
    set_enabled(
        [
            restart_button,
            cleanup_button,
            apply_source_button,
            apply_timing_button,
            echo_button,
            auto_cleanup_button,
            refresh_button
        ],
        true
    ).

set_enabled(Names, Enabled) ->
    lists:foreach(fun(Name) -> safe_config(Name, [{enable, Enabled}]) end, Names).

apply_selected_source(State = #state{selected_source = undefined}) ->
    set_feedback("Select an input source first.", warning),
    State;
apply_selected_source(State = #state{selected_source = Source}) ->
    Id = maps:get(id, Source, -1),
    run_action(input_source, fun() -> whisper_trigger_srv:select_input_source(Id) end, State).

load_settings(State) ->
    case erm_voice_settings:get() of
        {ok, Settings} -> fill_settings(Settings, State);
        {error, Why} ->
            set_feedback(["Could not read voice settings: ", format_term(Why)], error),
            safe_config(apply_voice_settings, [{enable, false}]),
            State#state{settings = undefined}
    end.

fill_settings(Settings = #{backend := Backend, enabled := Enabled}, State) ->
    Index = length(lists:takewhile(fun(B) -> B =/= Backend end, backend_names())),
    safe_config(backend_picker, [{selected_index, Index}]),
    safe_config(trigger_entry, [{text, join_binary(maps:get(trigger_phrases, Settings), <<", ">>)}]),
    lists:foreach(fun({Key, Entry}) ->
        Value = maps:get(Key, Settings),
        safe_config(Entry, [{text, case Value of auto -> ""; _ -> Value end}])
    end, path_entries()),
    set_wake_toggle(Enabled),
    set_backend_fields(Backend),
    safe_config(whisper_paths, [{text, path_status(Settings)}, {show, true}]),
    safe_config(apply_voice_settings, [{enable, true}]),
    State#state{settings = Settings, draft_backend = Backend, draft_enabled = Enabled}.

set_backend_fields(Backend) ->
    Help = case Backend of
        whisper_cpp -> "Whisper listens for the wake phrases below.";
        native -> "Native Whisper can verify the speaker before accepting a command.";
        phrases -> "Set the enrolled wake phrase and record command examples in Voice Training. DJ Talk uses Whisper for free-form requests."
    end,
    safe_config(backend_help, [{text, Help}]),
    safe_config(open_voice_training, [{show, Backend =:= phrases}]),
    safe_config(wake_fields, [{show, Backend =/= phrases}]),
    safe_config(stream_fields, [{show, Backend =:= whisper_cpp}]).

set_wake_toggle(Enabled) ->
    Text = case Enabled of true -> "Wake listening on"; false -> "Wake listening off" end,
    safe_config(wake_toggle, [{label, Text}, {tooltip, "Toggle automatic microphone listening"}]).

path_entries() -> [{whisper_cli, cli_entry}, {whisper_stream, stream_entry}, {whisper_model, model_entry}].

path_status(Settings) ->
    Cli = erm_voice_settings:resolve_cli(Settings),
    Model = erm_voice_settings:resolve_model(Settings),
    Talk = case {Cli, Model} of
        {{ok, _}, {ok, _}} -> "DJ Talk: Whisper CLI and model found.";
        {{error, _}, {ok, _}} -> "DJ Talk: Whisper CLI missing. Set its executable above.";
        {{ok, _}, {error, _}} -> "DJ Talk: Whisper model missing. Set a local model file above.";
        _ -> "DJ Talk: Set a local Whisper CLI and model file."
    end,
    case maps:get(backend, Settings) of
        whisper_cpp ->
            %% Ambient and DJ may inherit different models from legacy config.
            case erm_voice_settings:trigger_options() of
                {ok, #{bin := Bin, model := WakeModel}} ->
                    WakeSettings = Settings#{whisper_stream => Bin, whisper_model => WakeModel},
                    Stream = erm_voice_settings:resolve_stream(WakeSettings),
                    Files = case {Stream, erm_voice_settings:resolve_model(WakeSettings)} of
                        {{ok, _}, {ok, _}} -> "whisper-stream and model found.";
                        {{error, _}, {ok, _}} -> "whisper-stream executable missing.";
                        {{ok, _}, {error, _}} -> "Whisper model missing.";
                        _ -> "whisper-stream and model missing."
                    end,
                    [Talk, "\nWake listening: ", Files];
                {error, _} -> [Talk, "\nWake settings unavailable."]
            end;
        _ -> Talk
    end.

save_settings(State = #state{pending = Pending}) when Pending =/= undefined -> State;
save_settings(State = #state{settings = undefined}) -> State;
save_settings(State = #state{settings = Saved, draft_backend = Backend, draft_enabled = Enabled}) ->
    try
        Values = maps:from_list([{Key, read_path(Entry)} || {Key, Entry} <- path_entries()]),
        Fields = case Backend of
            phrases -> Values;
            _ -> Values#{trigger_phrases => read_phrases()}
        end,
        Draft = Fields#{backend => Backend, enabled => Enabled},
        Changed = maps:filter(fun(K, V) -> V =/= maps:get(K, Saved) end, Draft),
        run_action(voice_settings, fun() -> erm_voice_settings:save(Changed) end, State)
    catch
        throw:empty_phrases -> set_feedback("Enter a wake phrase.", warning), State;
        throw:{field_read_failed, Why} ->
            set_feedback(["Could not read the voice form: ", format_term(Why)], error), State
    end.

read_path(Entry) ->
    case string:trim(field_text(Entry)) of
        <<>> -> auto;
        Text -> unicode:characters_to_list(Text)
    end.

read_phrases() ->
    case parse_phrases(field_text(trigger_entry)) of
        [] -> throw(empty_phrases);
        Phrases -> Phrases
    end.

field_text(Name) ->
    case read_text(Name) of
        {ok, Text} -> Text;
        {error, Why} -> throw({field_read_failed, Why})
    end.

apply_timing(State) ->
    case {read_non_negative(dedupe_entry), read_non_negative(debounce_entry)} of
        {{ok, DedupeMs}, {ok, DebounceMs}} ->
            Patch = #{output_dedupe_ms => DedupeMs, debounce_ms => DebounceMs},
            run_action(timing, fun() -> whisper_trigger_srv:configure(Patch) end, State);
        _ ->
            set_feedback("Timing values must be non-negative whole milliseconds.", warning),
            State
    end.

toggle_configuration(Key, Action, State) ->
    Config = maps:get(configuration, State#state.last_status, State#state.last_status),
    Current = maps:get(Key, Config, true),
    run_action(Action, fun() -> whisper_trigger_srv:configure(#{Key => not Current}) end, State).

%%%===================================================================
%%% Responsive layout and events
%%%===================================================================

switch_page(Page, State) when
    Page =:= dashboard;
    Page =:= inputs;
    Page =:= settings
->
    safe_config(dashboard_page, [{show, Page =:= dashboard}]),
    safe_config(input_page, [{show, Page =:= inputs}]),
    safe_config(settings_page, [{show, Page =:= settings}]),
    safe_config(dashboard_button, [{classes, button_class(navigation_class(Page, dashboard))}]),
    safe_config(inputs_button, [{classes, button_class(navigation_class(Page, inputs))}]),
    safe_config(settings_button, [{classes, button_class(navigation_class(Page, settings))}]),
    safe_config(status_card, [{show, Page =:= dashboard}]),
    case {Page, State#state.settings} of
        {settings, undefined} -> load_settings(State#state{page = Page});
        _ -> State#state{page = Page}
    end.

navigation_class(Page, Page) -> suggested_action;
navigation_class(_Current, _Button) -> flat.

apply_responsive_layout(undefined, State) ->
    State;
apply_responsive_layout(Width, State = #state{compact = Compact0}) ->
    Compact = Width < ?COMPACT_WIDTH,
    case Compact =:= Compact0 of
        true ->
            State;
        false ->
            Orientation =
                case Compact of
                    true -> vertical;
                    false -> horizontal
                end,
            lists:foreach(
                fun(Name) -> safe_config(Name, [{orient, Orientation}]) end,
                [primary_actions, secondary_actions, timing_row, toggle_row]
            ),
            State#state{compact = Compact}
    end.

event_width([Width, _Height | _]) when is_integer(Width), Width > 0 -> Width;
event_width([#{width := Width} | _]) when is_integer(Width), Width > 0 -> Width;
event_width(_) -> undefined.

selected_source([Index, Text, Selected | _], Sources) when
    is_integer(Index), Selected =/= false
->
    case source_by_text(Text, Sources) of
        {ok, _Source} = Found -> Found;
        error -> source_by_index(Index, Sources)
    end;
selected_source([Index | _], Sources) when is_integer(Index) ->
    source_by_index(Index, Sources);
selected_source(_, _Sources) ->
    error.

source_by_index(Index, Sources) when Index >= 0, Index < length(Sources) ->
    {ok, lists:nth(Index + 1, Sources)};
source_by_index(_Index, _Sources) ->
    error.

source_by_text(Text, Sources) ->
    TextBin = to_binary(Text),
    case [Source || Source <- Sources, to_binary(source_list_text(Source)) =:= TextBin] of
        [Source | _] -> {ok, Source};
        [] -> error
    end.

%%%===================================================================
%%% Formatting and safe GTK helpers
%%%===================================================================

schedule_refresh(State = #state{refresh_timer = undefined, refresh_ms = RefreshMs}) ->
    State#state{refresh_timer = erlang:send_after(RefreshMs, self(), refresh_status)};
schedule_refresh(State) ->
    State.

cancel_refresh(undefined) ->
    ok;
cancel_refresh(Timer) ->
    _ = erlang:cancel_timer(Timer),
    ok.

refresh_interval(Value) when is_integer(Value), Value >= 250 -> Value;
refresh_interval(Value) -> error({invalid_refresh_ms, Value}).

safe_config(Name, Options) ->
    try gtkgs:config(Name, Options) of
        _ -> ok
    catch
        _:_ -> ok
    end.

safe_destroy(undefined) ->
    ok;
safe_destroy(Object) ->
    try gtkgs:destroy(Object) of
        _ -> ok
    catch
        _:_ -> ok
    end.

set_feedback(Text, Kind) ->
    safe_config(feedback_label, [{label, Text}, {css_class, feedback_class(Kind)}]).

feedback_class(info) -> dim_label;
feedback_class(ok) -> status_ok;
feedback_class(warning) -> status_warning;
feedback_class(error) -> status_error.

read_text(Name) ->
    try gtkgs:read(Name, text) of
        {ok, Value} -> {ok, to_binary(Value)};
        {error, _} = Error -> Error;
        Value -> {ok, to_binary(Value)}
    catch
        Class:Reason -> {error, {Class, Reason}}
    end.

read_non_negative(Name) ->
    case read_text(Name) of
        {ok, Text0} ->
            Text = string:trim(Text0),
            try binary_to_integer(Text) of
                Value when Value >= 0 -> {ok, Value};
                _ -> {error, negative}
            catch
                error:badarg -> {error, not_an_integer}
            end;
        Error ->
            Error
    end.

parse_phrases(Text) ->
    [
        Phrase
     || Part <- re:split(Text, "[,\\n]+", [{return, binary}]),
        Phrase <- [string:trim(Part)],
        Phrase =/= <<>>
    ].

current_source(Sources) ->
    case [Source || Source <- Sources, maps:get(selected, Source, false)] of
        [Source | _] -> Source;
        [] -> #{id => -1, name => <<"System default">>, default => true}
    end.

source_list_text(Source) ->
    Prefix =
        case maps:get(selected, Source, false) of
            true -> "✓ ";
            false -> "  "
        end,
    [Prefix, source_name(Source)].

source_name(Source) when is_map(Source) ->
    case maps:get(name, Source, undefined) of
        undefined -> ["Input #", value_text(maps:get(id, Source, "?"))];
        Name -> Name
    end;
source_name(_) ->
    "Unknown input".

age_text(undefined) ->
    "never";
age_text(TimestampMs) when is_integer(TimestampMs) ->
    AgeMs = max(0, erlang:system_time(millisecond) - TimestampMs),
    [duration_text(AgeMs), " ago"];
age_text(_) ->
    "unknown".

duration_text(undefined) ->
    "—";
duration_text(Milliseconds) when is_integer(Milliseconds), Milliseconds < 1000 ->
    [integer_to_list(Milliseconds), " ms"];
duration_text(Milliseconds) when is_integer(Milliseconds) ->
    Seconds = Milliseconds div 1000,
    case Seconds of
        Value when Value < 60 -> [integer_to_list(Value), " s"];
        Value when Value < 3600 ->
            [integer_to_list(Value div 60), "m ", integer_to_list(Value rem 60), "s"];
        Value ->
            [integer_to_list(Value div 3600), "h ", integer_to_list((Value rem 3600) div 60), "m"]
    end;
duration_text(_) ->
    "—".

action_pending_text(start) -> "Starting listener…";
action_pending_text(stop) -> "Stopping listener…";
action_pending_text(restart) -> "Restarting listener…";
action_pending_text(cleanup) -> "Cleaning stale processes…";
action_pending_text(input_source) -> "Changing input source…";
action_pending_text(open_training) -> "Opening voice training…";
action_pending_text(voice_settings) -> "Saving voice settings…";
action_pending_text(timing) -> "Updating timing…";
action_pending_text(echo) -> "Changing output logging…";
action_pending_text(auto_cleanup) -> "Changing automatic cleanup…".

action_feedback(voice_settings, {ok, _}) -> "Voice settings saved.";
action_feedback(voice_settings, {error, {whisper_stream_not_found, _}}) ->
    "Wake listening needs whisper-stream. Set its executable or turn off wake listening to use DJ Talk.";
action_feedback(voice_settings, {error, {whisper_model_not_found, _}}) ->
    "Wake listening needs a readable Whisper model. Check its path or turn off wake listening.";
action_feedback(voice_settings, {error, wake_microphone_busy}) ->
    "Finish or cancel Talk, then save voice settings.";
action_feedback(voice_settings, {error, invalid_wake_phrase}) ->
    "Enter one or more wake phrases containing letters or numbers.";
action_feedback(cleanup, {ok, []}) ->
    "No stale whisper-stream processes found.";
action_feedback(cleanup, {ok, Pids}) when is_list(Pids) ->
    ["Cleaned stale processes: ", format_term(Pids)];
action_feedback(Action, Result) ->
    case result_kind(Result) of
        ok -> [action_name(Action), " complete."];
        error -> [action_name(Action), " failed: ", format_term(Result)]
    end.

action_name(start) -> "Start";
action_name(stop) -> "Stop";
action_name(restart) -> "Restart";
action_name(cleanup) -> "Cleanup";
action_name(input_source) -> "Input change";
action_name(open_training) -> "Voice training";
action_name(voice_settings) -> "Voice settings";
action_name(timing) -> "Timing update";
action_name(echo) -> "Output logging update";
action_name(auto_cleanup) -> "Cleanup policy update".

result_kind(ok) -> ok;
result_kind({ok, _}) -> ok;
result_kind(_) -> error.

join_binary([], _Separator) ->
    <<>>;
join_binary(Values, Separator) ->
    iolist_to_binary(lists:join(Separator, [to_binary(Value) || Value <- Values])).

value_text(undefined) -> "—";
value_text(Value) when is_binary(Value) -> Value;
value_text(Value) when is_list(Value) -> Value;
value_text(Value) when is_integer(Value) -> integer_to_list(Value);
value_text(Value) when is_atom(Value) -> atom_to_list(Value);
value_text(Value) -> format_term(Value).

format_term(Value) ->
    io_lib:format("~tp", [Value]).

to_binary(Value) when is_binary(Value) -> Value;
to_binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value);
to_binary(Value) when is_atom(Value) -> atom_to_binary(Value, utf8);
to_binary(Value) when is_integer(Value) -> integer_to_binary(Value);
to_binary(Value) -> iolist_to_binary(format_term(Value)).

to_list(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
to_list(Value) when is_list(Value) -> Value;
to_list(Value) when is_atom(Value) -> atom_to_list(Value);
to_list(Value) -> lists:flatten(format_term(Value)).
