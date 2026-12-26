%% Native ERM Chat for a single Workbench export. The session owns Codex,
%% the thread and persistence. This process owns only its GTKGS window.
-module(erm_chat_codex).
-behaviour(gen_server).
-export([start/2, start/3, start_link/2, start_link/3, draft/3, draft/4]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

start(Repo, Item) -> start(Repo, Item, erm_codex_models:default()).

start(Repo, Item, Choice) ->
    case whereis(erm_sup) of
        undefined -> gen_server:start(?MODULE, {Repo, Item, Choice}, []);
        Sup -> supervisor:start_child(Sup, #{id => {?MODULE, make_ref()}, restart => temporary,
                    start => {?MODULE, start_link, [Repo, Item, Choice]}})
    end.

start_link(Repo, Item) -> start_link(Repo, Item, erm_codex_models:default()).
start_link(Repo, Item, Choice) -> gen_server:start_link(?MODULE, {Repo, Item, Choice}, []).

%% The Workbench worker waits for this specific chat to validate the draft.
%% Neither GTK owner waits on disk or session startup.
draft(Pid, Row, Text) -> draft(Pid, Row, Text, fun() -> false end).

draft(Pid, Row, Text, Stopped) when is_map(Row), is_function(Stopped, 0),
                                  is_binary(Text), byte_size(Text) > 0, byte_size(Text) =< 65536 ->
    Keys = [<<"repository">>, <<"id">>, <<"token">>, <<"base">>, <<"candidate">>, <<"state">>, <<"updated">>],
    Selected = maps:with(Keys, Row),
    try
        Text = unicode:characters_to_binary(Text),
        gen_server:call(Pid, {draft, Selected, Text, Stopped}, infinity)
    catch _:_ -> {error, <<"Cannot open the report. Reopen this work item.">>} end;
draft(_, _, _, _) -> {error, <<"Expected a verification report up to 64 KiB.">>}.

init({Repo, Id, Choice}) ->
    process_flag(sensitive, true),
    Style = <<"erm_codex_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    try
        ok = erm_chat:install_stylesheet(Style),
        Monitor = monitor(process, gtkgs:server()),
        Window = build(),
        S = #{repo => Repo, id => Id, window => Window, style => Style, gtk => Monitor,
              selection => Choice, bound => false,
              session => undefined, opening => idle, monitor => undefined, early => [],
              state => undefined, busy => false, stopping => false, sending => undefined,
              turn => undefined, steering => undefined, unsent_update => false,
              stream => undefined, draft => <<>>, timer => undefined, intent => undefined,
              changes => false, rows => [], report => none, pending => none,
              restore => <<>>, cancel => undefined, workspace_recovery => false},
        {ok, attach(S)}
    catch _:_ ->
        safe(fun() -> gtkgs:remove_stylesheet(Style) end),
        {stop, codex_ui_unavailable}
    end.

format_status(Status) ->
    maps:map(fun(log, _) -> []; (_, _) -> redacted end, Status).

%% Never race an edited report, an unsent follow-up or a manual submission.
handle_call(feedback_idle, _, S) ->
    Idle = case S of
        #{busy := false, pending := none, report := none, opening := idle,
          stopping := false, sending := undefined, steering := undefined,
          workspace_recovery := false, session := Pid} when is_pid(Pid) ->
            gtkgs:read(cd_composer,text) =:= <<>>;
        _ -> false
    end,
    {reply,Idle,S};
handle_call(status, _, S) ->
    {reply, (maps:with([id, state, busy], S))#{mode => codex}, S};
handle_call({draft, _, _, _}, _, #{report := Report} = S) when Report =/= none ->
    set(cd_window, [{show, true}, {focus, true}]),
    {reply, {error, <<"A report is already open. Send or discard it first.">>}, S};
handle_call({draft, #{<<"repository">> := Repo, <<"id">> := Id, <<"state">> := State} = Row,
             Text, Stopped}, From,
            #{repo := Repo, id := Id, busy := false, stopping := false, steering := undefined,
              pending := none, opening := Opening, session := Session, workspace_recovery := false} = S)
        when Opening =/= idle; is_pid(Session) ->
    case not Stopped() andalso allowed(report, State) of
        true ->
            Ref = make_ref(),
            erlang:send_after(120, self(), {poll_draft, Ref, erlang:monotonic_time(millisecond) + 30000}),
            Next = S#{pending := {Ref, From, Row, Text, Stopped}},
            {noreply, check_draft(controls(note(<<"Preparing report…"/utf8>>, Next)))};
        false -> {reply, {error, <<"Report handoff interrupted. Nothing sent.">>}, S}
    end;
handle_call({draft, _, _, _}, _, S) ->
    {reply, {error, <<"The chat is busy or changed. Refresh Workbench and try again.">>}, S};
handle_call({send, Text}, _, S) when is_binary(Text) ->
    {Reply, Next} = submit(send, Text, S),
    {reply, Reply, Next};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast(show, S) ->
    set(cd_window, [{show, true}, {focus, true}]),
    case maps:get(session, S) of P when is_pid(P) -> erm_codex_session:refresh(P); _ -> ok end,
    {noreply, S};
handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, cd_window, hidden, _, _}, S) -> {stop, normal, S};
handle_info({gtkgs, cd_window, destroy, _, _}, S) -> {stop, normal, S#{window := undefined}};
handle_info({'DOWN', M, process, _, _}, #{gtk := M} = S) -> {stop, normal, S#{window := undefined}};
handle_info({gtkgs, cd_composer, keypress, _, ['Return', Text]},
            #{unsent_update := false, report := none, state := State} = S) ->
    Action = case allowed(revise, State) of true -> revise; false -> send end,
    case State =:= <<"review">> andalso is_binary(maps:get(recovery, S, null)) of
        true -> {noreply, S};
        false ->
            {_, Next} = submit(Action, Text, S), {noreply, Next}
    end;
handle_info({gtkgs, _, click, {copy, Ref}, _}, S) ->
    case gtkgs:read(Ref, text) of
        Text when is_binary(Text) -> set(cd_window, {clipboard_text, Text});
        _ -> ok
    end,
    {noreply, S};
handle_info({gtkgs, Name, click, _, _},
            #{busy := false, opening := idle, pending := none, steering := undefined,
              workspace_recovery := false, selection := Choice, bound := Bound} = S)
        when Name =:= cd_model; Name =:= cd_provider, not Bound ->
    Field = case Name of cd_provider -> provider; cd_model -> model end,
    {noreply, controls(S#{selection := erm_codex_models:next(Field, Choice)})};
handle_info({gtkgs, cd_changes, click, _, _}, #{changes := On} = S) ->
    {noreply, view(not On, S)};
handle_info({gtkgs, cd_retry, click, _, _}, #{session := undefined, opening := idle, workspace_recovery := false} = S) ->
    {noreply, attach(S)};
handle_info({gtkgs, cd_recover, click, _, _},
            #{workspace_recovery := offer, opening := idle, busy := false} = S) ->
    {noreply, controls(note(<<"Recover from the trusted export? Unsubmitted edits will be quarantined. Chat history stays.">>,
                            S#{workspace_recovery := confirm}))};
handle_info({gtkgs, cd_recover, click, _, _},
            #{workspace_recovery := confirm, opening := idle, busy := false} = S) ->
    {noreply, attach(S,recover)};
handle_info({gtkgs, cd_cancel_recovery, click, _, _}, #{workspace_recovery := confirm, opening := idle} = S) ->
    {noreply, controls(note(<<"Recovery cancelled. Nothing changed.">>,S#{workspace_recovery := offer}))};
handle_info({gtkgs, cd_discard_report, click, _, _}, #{busy := false, report := {_, Old}} = S) ->
    set(cd_composer, {text, Old}),
    {noreply, controls(note(<<"Report discarded. Nothing sent.">>, S#{report := none}))};
handle_info({gtkgs, cd_send_report, click, _, _}, #{report := {_, _}} = S) ->
    {_, Next} = submit(report, gtkgs:read(cd_composer, text), S),
    {noreply, Next};
handle_info({gtkgs, cd_stop, click, _, _}, #{opening := {_,_}} = S) ->
    Next = cancel_draft(S),
    {noreply, controls(note(<<"Stopping while the snapshot opens…"/utf8>>, Next#{stopping := true}))};
handle_info({gtkgs, cd_stop, click, _, _}, #{pending := Pending} = S) when Pending =/= none ->
    {noreply, cancel_draft(S)};
handle_info({gtkgs, cd_stop, click, _, _}, #{busy := true, stopping := false, session := Pid} = S) ->
    erm_codex_session:interrupt(Pid, maps:get(cancel, S)),
    {noreply, controls(note(<<"Stopping Codex…"/utf8>>, S#{stopping := true}))};
handle_info({gtkgs, cd_steer, click, _, _},
            #{busy := true, stopping := false, steering := undefined, turn := Turn, report := none,
              session := Pid} = S) when is_binary(Turn), is_pid(Pid) ->
    {noreply, steer(Pid, Turn, gtkgs:read(cd_composer, text), S)};
handle_info({steered, Ref, Result}, #{steering := {Ref, Text}} = S) ->
    %% Preserve a newer draft or a rejected update, including a race with Stop.
    Next = S#{steering := undefined},
    case Result of
        ok ->
            Cleared = case gtkgs:read(cd_composer, text) of
                Text -> set(cd_composer, {text, <<>>}), Next#{unsent_update := false};
                _ -> Next
            end,
            {noreply, controls(Cleared)};
        {error, Why} ->
            {noreply, controls(note(Why, Next))}
    end;
handle_info({gtkgs, _, click, Action, _}, S)
        when Action =:= send; Action =:= revise; Action =:= diagnostics ->
    {_, Next} = submit(Action, gtkgs:read(cd_composer, text), S),
    {noreply, Next};
handle_info({checked, Ref, Result}, #{pending := {Ref, _, _, _, _}} = S) ->
    {noreply, finish_draft(Result, S)};
handle_info({poll_draft, Ref, End} = Poll, #{pending := {Ref, {Caller,_}, _, _, Stopped}} = S) ->
    case Stopped() orelse not is_process_alive(Caller) orelse erlang:monotonic_time(millisecond) >= End of
        true -> {noreply, cancel_draft(S)};
        false -> erlang:send_after(120, self(), Poll), {noreply, S}
    end;
handle_info({attached, Worker, {ok, Pid}}, #{opening := {Worker, Ref}, stopping := true} = S) ->
    demonitor(Ref, [flush]),
    erm_codex_session:detach(Pid),
    {noreply, disconnected(<<"Opening stopped. Reconnect when ready.">>, S)};
handle_info({attached, Worker, {ok, Pid}}, #{opening := {Worker, Ref}, early := Early} = S) ->
    demonitor(Ref, [flush]),
    case maps:get(monitor,S) of undefined -> ok; OldMonitor -> demonitor(OldMonitor,[flush]) end,
    S1 = S#{session := Pid, monitor := monitor(process, Pid), early := [], opening := idle,
            workspace_recovery := false},
    Next = lists:foldl(fun({Sender, E}, A) when Sender =:= Pid -> event(E, A);
                          (_, A) -> A end, S1, lists:reverse(Early)),
    Ready = case maps:get(workspace_recovery,S) of
        confirm -> note(<<"Workspace recovered. Chat history retained. No prompt sent.">>,Next);
        _ -> Next
    end,
    {noreply, check_draft(Ready)};
handle_info({attached, Worker, {error, Why}}, #{opening := {Worker, Ref}} = S) ->
    demonitor(Ref, [flush]), {noreply, disconnected(Why, S)};
handle_info({'DOWN', M, process, _, _}, #{opening := {_, M}} = S) ->
    {noreply, disconnected(<<"Unable to load this work item. Check Workbench and retry.">>, S)};
handle_info({'DOWN', M, process, Pid, _}, #{monitor := M, session := Pid} = S) ->
    {noreply, disconnected(<<"Session closed. Reconnect to check saved history before retrying.">>, S)};
handle_info({sent, Ref, {error, Why}}, #{sending := Ref} = S) ->
    {noreply, finish(Why, S)};
handle_info({sent, Ref, ok}, #{sending := Ref} = S) ->
    {noreply, S#{sending := undefined}};
%% An immediate ready notification can outrun the opening worker's reply.
handle_info({erm_codex, Pid, Event}, #{opening := {_,_}, early := Early} = S) ->
    {noreply, S#{early := [{Pid,Event}|Early]}};
handle_info({erm_codex, Pid, Event}, #{session := Pid} = S) when is_pid(Pid) ->
    {noreply, event(Event, S)};
handle_info(flush_deltas, S) ->
    flush_deltas(S),
    {noreply, S#{timer := undefined}};
handle_info(_, S) -> {noreply, S}.

terminate(_, #{session := Session, window := W, style := Style}) ->
    case is_pid(Session) of
        true -> safe(fun() -> erm_codex_session:detach(Session) end);
        false -> ok
    end,
    case W of
        undefined -> ok;
        _ -> safe(fun() -> gtkgs:destroy(W) end)
    end,
    safe(fun() -> gtkgs:remove_stylesheet(Style) end),
    ok.

safe(Fun) -> try Fun() catch _:_ -> ok end.

attach(S) -> attach(S,reconnect).

attach(#{repo := Repo, id := Id} = S, Mode) ->
    Owner = self(),
    Pair = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Result = case Mode of
            reconnect -> erm_codex_session:open(Repo,Id,Owner);
            recover -> erm_codex_session:recover(Repo,Id,Owner)
        end,
        Owner ! {attached, self(), Result}
    end),
    set(cd_retry, {show, false}),
    Text = case Mode of
        reconnect -> <<"Opening local snapshot…"/utf8>>;
        recover -> <<"Recovering workspace from trusted Git snapshot…"/utf8>>
    end,
    controls(note(Text, S#{opening := Pair})).

disconnected(Why, S) ->
    case maps:get(session,S) of P when is_pid(P) -> erm_codex_session:detach(P); _ -> ok end,
    case maps:get(monitor,S) of undefined -> ok; M -> demonitor(M,[flush]) end,
    Next = cancel_draft(S),
    finish(Why, Next#{session := undefined, monitor := undefined, opening := idle, early := [], state := undefined,
                      workspace_recovery := workspace_error(Why)}).

workspace_error(<<"Codex workspace identity changed">>) -> offer;
workspace_error(_) -> false.

%% A late reply after Stop, disconnect or a new request cannot replace the
%% composer. Only a successful reply for the same request may change it.
check_draft(#{pending := {Ref, _, Row, _, _}, session := Pid} = S) when is_pid(Pid) ->
    Owner = self(),
    spawn(fun() -> Owner ! {checked, Ref, erm_codex_session:check_report(Pid, Row)} end),
    S;
check_draft(S) -> S.

cancel_draft(#{pending := none} = S) -> S;
cancel_draft(S) -> finish_draft({error, <<"Report handoff interrupted. Nothing sent.">>}, S).

finish_draft(Result, #{pending := {_, {Caller, _} = From, Row, Text, Stopped}} = S) ->
    Next = S#{pending := none},
    case Result of
        ok ->
            Old = gtkgs:read(cd_composer, text),
            case is_binary(Old) andalso not Stopped() andalso not maps:get(busy, S)
                 andalso is_process_alive(Caller) andalso is_process_alive(maps:get(session, S)) of
                true ->
                    set(cd_window, [{show, true}, {focus, true}]),
                    set(cd_composer, [{text, Text}, {focus, true}, {submit_on_enter, false}]),
                    Draft = view(false, Next#{report := {Row, Old}, state := maps:get(<<"state">>, Row)}),
                    Ready = controls(note(<<"Review the report for private data. Nothing sent yet.">>, Draft)),
                    gen_server:reply(From, ok),
                    Ready;
                false -> cancel_draft(S)
            end;
        {error, Why} ->
            gen_server:reply(From, Result),
            controls(note(Why, Next))
    end.

steer(Pid, Turn, Text, S) when is_binary(Text) ->
    case string:trim(Text) of
        <<>> -> note(<<"Write an update first.">>, S);
        _ ->
            Owner = self(), Ref = make_ref(),
            spawn(fun() ->
                process_flag(sensitive, true),
                Reply = try erm_codex_session:steer(Pid, Turn, Text)
                        catch _:_ -> {error, <<"Update interrupted. Check history before retrying.">>} end,
                Owner ! {steered, Ref, Reply}
            end),
            controls(note(<<"Sending update…"/utf8>>, S#{steering := {Ref, Text}}))
    end;
steer(_, _, _, S) -> note(<<"Cannot read the update.">>, S).

%% A report can only leave this window via its own explicit button. Enter,
%% Revise and programmatic sends cannot accidentally submit a draft.
submit(Action, _, #{report := Report} = S) when Action =/= report, Report =/= none ->
    {{error, unavailable}, S};
submit(Action, Text, #{session := Pid, busy := false, steering := undefined, pending := none,
                       state := State, intent := Initial, workspace_recovery := false, opening := idle} = S)
        when is_pid(Pid), is_binary(Text) ->
    case {Action =:= report orelse allowed(Action, State), string:trim(Text)} of
        {false, _} -> {{error, unavailable}, S};
        {_, <<>>} when Action =/= diagnostics -> {{error, empty}, note(<<"Write a message first.">>, S)};
        {true, _} ->
            Prompt = case Action =/= report andalso Text =:= Initial of true -> <<>>; false -> Text end,
            {Provider, Model} = maps:get(selection, S),
            Opts = case Action of
                send -> #{};
                revise -> #{revise => true};
                report ->
                    {Row, _} = maps:get(report, S),
                    #{revise => maps:get(<<"state">>, Row) =/= <<"exported">>, report => Row};
                diagnostics -> #{revise => true, diagnostics => true}
            end,
            Owner = self(), Ref = make_ref(), Cancel = atomics:new(1, []),
            spawn(fun() ->
                process_flag(sensitive, true),
                Reply = try erm_codex_session:send(Pid, Prompt, Opts#{cancel => Cancel,
                                                provider => Provider, model => Model})
                        catch _:_ -> {error, <<"Send interrupted. Check history before retrying.">>} end,
                Owner ! {sent, Ref, Reply}
            end),
            Next = S#{busy := true, sending := Ref, cancel := Cancel},
            {ok, controls(note(<<"Contacting Codex…"/utf8>>, view(false, Next)))}
    end;
submit(_, _, S) -> {{error, unavailable}, S}.

allowed(send, <<"exported">>) -> true;
allowed(revise, State) -> lists:member(State, [<<"review">>, <<"checked">>, <<"verified">>]);
allowed(diagnostics, <<"review">>) -> true;
allowed(report, State) -> allowed(send, State) orelse allowed(revise, State);
allowed(_, _) -> false.

bind_selection(#{<<"provider">> := P, <<"model">> := M}, S) ->
    S#{selection := {P, M}, bound := true};
bind_selection(_, S) -> S.

event(#{<<"type">> := <<"ready">>} = E, Previous) ->
    S = case maps:get(<<"thread_id">>, E, null) of
        null -> Previous;
        _ -> bind_selection(E, Previous)
    end,
    Title = display(maps:get(<<"title">>, E, <<>>), 128),
    Scope = maps:get(<<"scope">>, E, <<>>),
    Id = maps:get(id, S),
    Short = binary:part(Id, 0, min(8, byte_size(Id))),
    set(cd_title, {label, Title}),
    set(cd_window, {title, <<"ERM Chat · "/utf8, Title/binary, " · "/utf8, Short/binary>>}),
    set(cd_scope, {label, <<Scope/binary, "  ·  "/utf8, Short/binary>>}),
    History = maps:get(<<"history">>, E, []),
    Busy = maps:get(<<"busy">>, E, false),
    State = maps:get(<<"state">>, E, <<"exported">>),
    [gtkgs:destroy(R) || R <- maps:get(rows, S)],
    set(cd_changes, {show, false}), set(cd_diff, {text, <<>>}),
    S0 = view(false, S#{rows := [], busy := Busy, state := State, intent := undefined,
                        turn := maps:get(<<"turn_id">>, E, undefined)}),
    Recent = lists:nthtail(max(0, length(History) - 96), History),
    S1 = lists:foldl(fun replay/2, S0, Recent),
    Login = maps:get(<<"login_required">>, E, false),
    Prefill = History =:= [] orelse (Login andalso maps:get(<<"thread_id">>, E, null) =:= null
        andalso not lists:any(fun(Row) -> maps:get(<<"type">>, Row) =:= <<"user">> end, History)),
    S2 = case {Prefill, Busy, State, gtkgs:read(cd_composer, text)} of
        {true, false, <<"exported">>, <<>>} ->
            Intent = maps:get(<<"intent">>, E, <<>>),
            set(cd_composer, {text, Intent}),
            S1#{intent := Intent};
        _ -> S1
    end,
    set(cd_transcript, {scroll_end, true}),
    set(cd_composer, {focus, true}),
    Recovery = maps:get(<<"recovery">>, E, null),
    Status = case {Busy, Recovery} of
        {true, _} -> <<"Codex is working…"/utf8>>;
        {false, _} when Login -> maps:get(<<"text">>, lists:last(History));
        {false, Advice} when is_binary(Advice) -> Advice;
        _ -> <<"Ready">>
    end,
    controls(note(Status, S2#{recovery => Recovery}));
event(#{<<"type">> := <<"user">>, <<"text">> := Text}, S) ->
    %% The aggregated diff belongs to one turn. Clear a previous preview
    %% even if this turn ultimately fails or makes no new changes.
    set(cd_diff, {text, <<>>}),
    set(cd_changes, {show, false}),
    controls(message(user, Text, view(false, S#{busy := true})));
event(#{<<"type">> := <<"steer">>, <<"text">> := Text}, S) ->
    note(<<"Update sent.">>, message(steer, Text, S));
event(#{<<"type">> := <<"delta">>, <<"text">> := Chunk}, S) ->
    delta(Chunk, S);
event(#{<<"type">> := <<"assistant">>, <<"text">> := Text}, S) ->
    case maps:get(stream, S) of
        undefined -> message(assistant, Text, S);
        Label ->
            set(Label, {label, display(Text, 65536)}),
            S#{stream := undefined, draft := <<>>}
    end;
event(#{<<"type">> := <<"diff">>, <<"text">> := Text}, S) ->
    set(cd_diff, {text, display(Text, 262144)}),
    set(cd_changes, {show, Text =/= <<>>}),
    case Text of <<>> -> view(false, S); _ -> S end;
%% A Workbench repair joins the existing chat. Keep composer text intact,
%% including a draft typed while the session was acquiring its lease.
event(#{<<"type">> := <<"status">>, <<"feedback">> := true, <<"text">> := Text} = E, S) ->
    Turn = maps:get(<<"turn_id">>,E,maps:get(turn,S)),
    controls(note(Text,S#{busy := true,turn := Turn,cancel := undefined,sending := undefined}));
event(#{<<"type">> := <<"status">>, <<"turn_id">> := Turn, <<"text">> := Text} = E, Previous) ->
    S = bind_selection(E, Previous),
    %% Only clear this window's draft once turn/start was accepted.
    S1 = case {maps:get(cancel, S), maps:get(report, S)} of
        {undefined, _} -> S;
        {_, none} -> set(cd_composer, {text, <<>>}), S;
        {_, {_, Old}} ->
            set(cd_composer, {text, <<>>}),
            Saved = case Old =:= maps:get(intent, S) of true -> <<>>; false -> Old end,
            S#{report := none, restore := Saved}
    end,
    controls(note(Text, S1#{turn := Turn, intent := undefined, unsent_update := false}));
event(#{<<"type">> := <<"status">>, <<"text">> := Text}, S) -> note(Text, S);
event(#{<<"type">> := <<"state">>, <<"state">> := State} = E, S) ->
    controls(note(maps:get(<<"text">>, E, State),
                  S#{state := State, recovery => maps:get(<<"recovery">>, E, null)}));
event(#{<<"type">> := Kind, <<"text">> := Text} = E, S)
        when Kind =:= <<"result">>; Kind =:= <<"error">> ->
    finish(Text, S#{state := maps:get(<<"state">>, E, maps:get(state, S)),
                    recovery => maps:get(<<"recovery">>, E, null),
                    workspace_recovery := case Kind of
                        <<"error">> -> workspace_error(Text);
                        _ -> false
                    end});
event(_, S) -> S.

%% Replaying history is display-only. It never resends a prompt or opens a command.
replay(#{<<"type">> := <<"user">>, <<"text">> := Text}, S) -> message(user, Text, S);
replay(#{<<"type">> := <<"steer">>, <<"text">> := Text}, S) -> message(steer, Text, S);
replay(#{<<"type">> := <<"assistant">>, <<"text">> := Text}, S) -> message(assistant, Text, S);
replay(#{<<"type">> := <<"diff">>} = E, S) -> event(E, S);
replay(#{<<"type">> := K, <<"text">> := T}, S) when K =:= <<"error">>; K =:= <<"result">> ->
    message(outcome, T, S);
replay(_, S) -> S.

finish(Text, S) ->
    flush_deltas(S),
    %% Keep the user's unsent message separate from the outgoing report and
    %% from any steering update typed after submission.
    Restore = maps:get(restore, S),
    case Restore of
        <<>> -> ok;
        _ -> set(cd_composer, {text, case gtkgs:read(cd_composer, text) of
            <<>> -> Restore;
            Update -> <<Restore/binary, "\n", Update/binary>>
        end})
    end,
    %% Enter in an unfinished update must never launch a new turn.
    Draft = Restore =/= <<>> orelse maps:get(unsent_update, S) orelse
            (is_binary(maps:get(turn, S)) andalso gtkgs:read(cd_composer, text) =/= <<>>),
    Ready = S#{busy := false, stopping := false, sending := undefined, turn := undefined,
               unsent_update := Draft, restore := <<>>, cancel := undefined,
               stream := undefined, draft := <<>>},
    controls(note(Text, message(outcome, Text, Ready))).

controls(#{busy := Busy, stopping := Stopping, state := State} = S) ->
    Report = maps:get(report, S) =/= none,
    Pending = maps:get(pending, S) =/= none,
    Send = not Report andalso allowed(send, State), Revise = not Report andalso allowed(revise, State),
    Workspace = maps:get(workspace_recovery,S),
    Opening = maps:get(opening,S),
    Idle = not Busy andalso not Pending andalso maps:get(steering, S) =:= undefined
           andalso Opening =:= idle andalso Workspace =:= false,
    Choice = maps:get(selection, S),
    {Provider, Model} = erm_codex_models:labels(Choice),
    {Providers, Models} = erm_codex_models:choices(Choice),
    set(cd_provider, [{label, Provider}, {enable, Idle andalso not maps:get(bound, S)
                                                 andalso length(Providers) > 1}]),
    set(cd_model, [{label, Model}, {enable, Idle andalso Models =/= [] andalso
                          (length(Models) > 1 orelse not lists:member(element(2, Choice), Models))}]),
    CanRecover = not Busy andalso not Pending andalso Opening =:= idle andalso Workspace =/= false,
    set(cd_retry,{show,Opening =:= idle andalso maps:get(session,S) =:= undefined andalso Workspace =:= false}),
    set(cd_recover,[{show,CanRecover},{label,case Workspace of
        confirm -> "Confirm recovery"; _ -> "Recover workspace" end}]),
    set(cd_cancel_recovery,{show,CanRecover andalso Workspace =:= confirm}),
    Update = not Report andalso Busy andalso is_binary(maps:get(turn, S)),
    CanUpdate = Update andalso not Stopping andalso maps:get(steering, S) =:= undefined,
    CanWrite = CanUpdate orelse (Idle andalso (Send orelse Revise orelse Report)),
    Recovering = State =:= <<"review">> andalso is_binary(maps:get(recovery, S, null)),
    Enter = Idle andalso (Send orelse Revise) andalso not Recovering andalso not maps:get(unsent_update, S),
    set(cd_composer, [{editable, CanWrite}, {submit_on_enter, Enter}]),
    set(cd_send, {show, Send andalso Idle}),
    set(cd_revise, {show, Revise andalso Idle}),
    set(cd_diagnostics, {show, not Report andalso allowed(diagnostics, State) andalso Idle andalso not Recovering}),
    set(cd_send_report, {show, Report andalso Idle andalso is_pid(maps:get(session, S))}),
    set(cd_discard_report, {show, Report andalso Idle}),
    set(cd_steer, [{show, Update}, {enable, CanUpdate}]),
    set(cd_stop, [{show, Busy orelse Pending orelse maps:get(opening, S) =/= idle}, {enable, not Stopping}]),
    set(cd_state, {label, case State of
        undefined -> <<>>;
        _ -> binary:replace(State, <<"_">>, <<" ">>, [global])
    end}),
    set(cd_hint, {label, case {Busy, Send, Revise} of
        _ when Opening =/= idle, Workspace =/= false -> <<"Rebuilding the trusted local snapshot. No prompt is sent.">>;
        _ when Workspace =:= confirm -> <<"Unsubmitted edits will be quarantined. Confirm to preserve the chat and rebuild the workspace.">>;
        _ when Workspace =:= offer -> <<"Workspace identity changed. Recover the local snapshot before sending.">>;
        _ when Pending -> <<"Checking this report against the current candidate.">>;
        {true, _, _} when Update -> <<"Send an update to this turn or stop it.">>;
        {true, _, _} -> <<"Closing the last window stops this turn.">>;
        _ when Report -> <<"Review and edit the excerpt before sending.">>;
        {_, true, _} when Enter -> <<"Enter to send · Shift+Enter for a new line"/utf8>>;
        {_, true, _} -> <<"Click Send to Codex to start a new turn.">>;
        {_, _, true} when Recovering -> maps:get(recovery, S);
        {_, _, true} when Enter -> <<"Enter to revise and queue a replacement · Shift+Enter for a new line"/utf8>>;
        {_, _, true} -> <<"Revision queues a replacement candidate for verification.">>;
        _ when State =:= <<"verification_queued">> -> <<"Queued for verification. Check the worker in Workbench.">>;
        _ when State =:= <<"auto_verifying">> -> <<"Checking this candidate before the next edit.">>;
        _ -> <<"Waiting for the work item.">>
    end}),
    S.

view(Changes, S) ->
    set(cd_transcript, {show, not Changes}),
    set(cd_patch, {show, Changes}),
    set(cd_changes, {label, case Changes of true -> "Conversation"; false -> "Preview diff" end}),
    S#{changes := Changes}.

note(Text, S) -> set(cd_status, {label, display(Text, 280)}), S.

%% Batch token updates so the GUI owner only repaints about 15 times a second.
delta(Chunk, #{stream := undefined} = S) ->
    {Label, Next} = bubble(assistant, <<>>, S),
    delta(Chunk, Next#{stream := Label});
delta(Chunk, #{draft := Previous, timer := Timer} = S) ->
    Draft = case byte_size(Previous) < 65536 of
        true -> <<Previous/binary, Chunk/binary>>;
        false -> Previous
    end,
    T = case Timer of undefined -> erlang:send_after(65, self(), flush_deltas); _ -> Timer end,
    S#{draft := Draft, timer := T}.

flush_deltas(#{stream := undefined}) -> ok;
flush_deltas(#{stream := Label, draft := Text}) -> set(Label, {label, display(Text, 65536)}).

message(Kind, Text, S) -> element(2, bubble(Kind, Text, S)).

bubble(Kind, Text, #{rows := Rows} = S) ->
    {Role, Class} = case Kind of
        user -> {"You", "chat-message user"};
        steer -> {"Your update", "chat-message user"};
        assistant -> {"Codex", "chat-message assistant"};
        outcome -> {"Workbench", "chat-message"}
    end,
    Box = frame(cd_transcript, vertical, Class),
    Head = frame(Box, horizontal, "chat-actions"),
    label(Head, undefined, Role, "chat-role"),
    Label = label(Box, undefined, display(Text, 65536),
                  case Kind of outcome -> "chat-muted"; _ -> "chat-prose" end),
    button(Head, undefined, "Copy", "chat-copy", [{data, {copy, Label}}]),
    New = case length(Rows) < 96 of
        true -> [Box|Rows];
        false -> gtkgs:destroy(lists:last(Rows)), [Box|lists:sublist(Rows,95)]
    end,
    {Label, S#{rows := New}}.

display(Bin, Max) when is_binary(Bin) ->
    Limited = case byte_size(Bin) > Max of
        false -> Bin;
        true ->
            Prefix = case unicode:characters_to_binary(binary:part(Bin,0,Max)) of
                Part when is_binary(Part) -> Part;
                {_, Part, _} -> Part
            end,
            <<Prefix/binary, "\n… [preview truncated]"/utf8>>
    end,
    re:replace(Limited, <<"[\\x00-\\x08\\x0b-\\x1f\\x7f]">>, <<" ">>, [global, {return, binary}]);
display(_, _) -> <<"Unavailable">>.

build() ->
    W = create(window, cd_window, gtkgs:server(),
        [{title, "ERM Chat · Codex"}, {width, 950}, {height, 760}, {min_width, 600},
         {min_height, 500}, {class, "erm-chat"}, {wm_class, "erm_chat"},
         {wm_instance, "erm_chat"}, {window_role, "chat"}]),
    Root = create(frame, undefined, W, [{orient, vertical}, {expand, true}, {class, "chat-main"}]),
    Header = frame(Root, horizontal, "chat-header"),
    label(Header, undefined, "Codex", "chat-personality"),
    label(Header, cd_title, "Opening work item…", "chat-panel-title"),
    label(Header, cd_scope, "", "chat-quiet"),
    button(Header, cd_changes, "Preview diff", "chat-new", [{show, false},
        {tooltip, "Live preview from Codex. Review the actual candidate in Workbench."}]),
    create(scrolled, cd_transcript, Root, [{expand, true}, {hscroll, never}, {vscroll, automatic},
         {follow_bottom, true}, {class, "chat-transcript"}]),
    Patch = create(scrolled, cd_patch, Root, [{expand, true}, {show, false},
         {hscroll, automatic}, {vscroll, automatic}, {class, "chat-transcript"}]),
    create(editor, cd_diff, Patch, [{editable, false}, {wrap, false}, {class, "chat-code-text"},
                                    {expand, true}, {accessible_label, "Latest Codex diff"}]),
    Footer = frame(Root, vertical, "chat-composer-wrap"),
    Top = frame(Footer, horizontal, "chat-actions"),
    label(Top, cd_state, "", "chat-role"),
    label(Top, undefined, "Sending shares your prompt and relevant code with the selected provider.", "chat-quiet"),
    Choices = frame(Footer, horizontal, "chat-actions"),
    button(Choices, cd_provider, "", "chat-new",
           [{show, true}, {tooltip, "Cycle configured providers before the first turn. Saved threads keep their provider"}]),
    button(Choices, cd_model, "", "chat-new",
           [{show, true}, {tooltip, "Cycle models for the next turn in this chat"}]),
    Card = frame(Footer, vertical, "chat-composer-card"),
    Input = create(scrolled, cd_input, Card, [{height, 92}, {hexpand, true},
                                         {hscroll, never}, {vscroll, automatic}]),
    create(editor, cd_composer, Input, [{wrap, true}, {editable, false}, {hexpand, true},
        {class, "chat-composer"}, {accessible_label, "Message Codex"}]),
    Bar = frame(Card, horizontal, "chat-composer-controls"),
    label(Bar, cd_hint, "", "chat-hint"),
    button(Bar, cd_retry, "Reconnect", "chat-new", [{show, false}]),
    button(Bar, cd_recover, "Recover workspace", "chat-primary", [{show,false},
        {tooltip,"Quarantine the changed workspace and rebuild it from trusted Git data; keep conversation history"}]),
    button(Bar, cd_cancel_recovery, "Cancel recovery", "chat-quiet", [{show,false}]),
    button(Bar, cd_stop, "Stop", "chat-quiet", [{show, false}]),
    button(Bar, cd_discard_report, "Discard report", "chat-quiet", [{show, false},
        {tooltip, "Restore your previous message without sending anything"}]),
    button(Bar, cd_send_report, "Send report to Codex", "chat-send", [{show, false},
        {tooltip, "Send this edited report to the current thread and request a revised candidate"}]),
    button(Bar, cd_steer, "Send update", "chat-send", [{show, false}]),
    button(Bar, cd_diagnostics, "Revise with failure", "chat-new", [{show, false},
        {data, diagnostics}, {tooltip, "Include the last short verification error. Logs stay local."}]),
    button(Bar, cd_revise, "Revise", "chat-primary", [{show, false}, {data, revise}]),
    button(Bar, cd_send, "Send to Codex", "chat-send", [{show, false}, {data, send}]),
    label(Footer, cd_status, "", "chat-status"),
    set(W, {show, true}),
    W.

frame(Parent, Orientation, Class) ->
    create(frame, undefined, Parent, [{orient, Orientation}, {spacing, 8}, {class, Class}, {hexpand, true}]).

label(Parent, Name, Text, Class) ->
    create(label, Name, Parent, [{label, Text}, {class, Class}, {align, start}, {selectable, true},
                                {wrap, true}, {max_width_chars, 88}, {hexpand, true}]).

button(Parent, Name, Text, Class, Options) ->
    create(button, Name, Parent, [{label, Text}, {class, Class} | Options]).

create(Type, Name, Parent, Options) ->
    {gtkgs_ref, _, _} = gtkgs:create(Type, Name, Parent, Options).

set(Name, Options) -> ok = gtkgs:config(Name, Options).
