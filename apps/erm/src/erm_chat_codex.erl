%% Native ERM Chat for a single Workbench export. The session owns Codex,
%% the thread and persistence. This process owns only its GTKGS window.
-module(erm_chat_codex).
-behaviour(gen_server).
-export([start/2, start_link/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

start(Repo, Item) ->
    case whereis(erm_sup) of
        undefined -> gen_server:start(?MODULE, {Repo, Item}, []);
        Sup -> supervisor:start_child(Sup, #{id => {?MODULE, make_ref()}, restart => temporary,
                    start => {?MODULE, start_link, [Repo, Item]}})
    end.

start_link(Repo, Item) -> gen_server:start_link(?MODULE, {Repo, Item}, []).

init({Repo, Id}) ->
    process_flag(sensitive, true),
    Style = <<"erm_codex_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    try
        ok = erm_chat:install_stylesheet(Style),
        Monitor = monitor(process, gtkgs:server()),
        Window = build(),
        S = #{repo => Repo, id => Id, window => Window, style => Style, gtk => Monitor,
              session => undefined, opening => idle, monitor => undefined, early => [],
              state => undefined, busy => false, stopping => false, sending => undefined,
              turn => undefined, steering => undefined, unsent_update => false,
              stream => undefined, draft => <<>>, timer => undefined, intent => undefined,
              changes => false, rows => []},
        {ok, attach(S)}
    catch _:_ ->
        safe(fun() -> gtkgs:remove_stylesheet(Style) end),
        {stop, codex_ui_unavailable}
    end.

format_status(Status) ->
    maps:map(fun(log, _) -> []; (_, _) -> redacted end, Status).

handle_call(status, _, S) ->
    {reply, (maps:with([id, state, busy], S))#{mode => codex}, S};
handle_call({send, Text}, _, S) when is_binary(Text) ->
    {Reply, Next} = submit(send, Text, S),
    {reply, Reply, Next};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast(show, S) ->
    set(cd_window, [{show, true}, {focus, true}]),
    {noreply, S};
handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, cd_window, hidden, _, _}, S) -> {stop, normal, S};
handle_info({gtkgs, cd_window, destroy, _, _}, S) -> {stop, normal, S#{window := undefined}};
handle_info({'DOWN', M, process, _, _}, #{gtk := M} = S) -> {stop, normal, S#{window := undefined}};
handle_info({gtkgs, cd_composer, keypress, _, ['Return', Text]}, #{unsent_update := false} = S) ->
    {_, Next} = submit(send, Text, S), {noreply, Next};
handle_info({gtkgs, _, click, {copy, Ref}, _}, S) ->
    case gtkgs:read(Ref, text) of
        Text when is_binary(Text) -> set(cd_window, {clipboard_text, Text});
        _ -> ok
    end,
    {noreply, S};
handle_info({gtkgs, cd_changes, click, _, _}, #{changes := On} = S) ->
    {noreply, view(not On, S)};
handle_info({gtkgs, cd_retry, click, _, _}, #{session := undefined, opening := idle} = S) ->
    {noreply, attach(S)};
handle_info({gtkgs, cd_stop, click, _, _}, #{busy := true, stopping := false, session := Pid} = S) ->
    erm_codex_session:interrupt(Pid),
    {noreply, controls(note(<<"Stopping Codex…"/utf8>>, S#{stopping := true}))};
handle_info({gtkgs, cd_steer, click, _, _},
            #{busy := true, stopping := false, steering := undefined, turn := Turn,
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
handle_info({attached, Worker, {ok, Pid}}, #{opening := {Worker, Ref}, early := Early} = S) ->
    demonitor(Ref, [flush]),
    S1 = S#{session := Pid, monitor := monitor(process, Pid), early := [], opening := idle},
    {noreply, lists:foldl(fun({Sender, E}, A) when Sender =:= Pid -> event(E, A);
                            (_, A) -> A end, S1, lists:reverse(Early))};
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

attach(#{repo := Repo, id := Id} = S) ->
    Owner = self(),
    Pair = spawn_monitor(fun() ->
        process_flag(sensitive, true),
        Owner ! {attached, self(), erm_codex_session:open(Repo, Id, Owner)}
    end),
    set(cd_retry, {show, false}),
    controls(note(<<"Opening local snapshot…"/utf8>>, S#{opening := Pair})).

disconnected(Why, S) ->
    set(cd_retry, {show, true}),
    finish(Why, S#{session := undefined, monitor := undefined, opening := idle, early := [], state := undefined}).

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

submit(Action, Text, #{session := Pid, busy := false, steering := undefined,
                       state := State, intent := Initial} = S)
        when is_pid(Pid), is_binary(Text) ->
    case {allowed(Action, State), string:trim(Text)} of
        {false, _} -> {{error, unavailable}, S};
        {_, <<>>} when Action =/= diagnostics -> {{error, empty}, note(<<"Write a message first.">>, S)};
        {true, _} ->
            Prompt = case Text =:= Initial of true -> <<>>; false -> Text end,
            Opts = case Action of
                send -> #{};
                revise -> #{revise => true};
                diagnostics -> #{revise => true, diagnostics => true}
            end,
            Owner = self(), Ref = make_ref(),
            spawn(fun() ->
                process_flag(sensitive, true),
                Reply = try erm_codex_session:send(Pid, Prompt, Opts)
                        catch _:_ -> {error, <<"Send interrupted. Check history before retrying.">>} end,
                Owner ! {sent, Ref, Reply}
            end),
            Next = S#{busy := true, sending := Ref},
            {ok, controls(note(<<"Contacting Codex…"/utf8>>, view(false, Next)))}
    end;
submit(_, _, S) -> {{error, unavailable}, S}.

allowed(send, <<"exported">>) -> true;
allowed(revise, State) -> lists:member(State, [<<"review">>, <<"checked">>, <<"verified">>]);
allowed(diagnostics, <<"review">>) -> true;
allowed(_, _) -> false.

event(#{<<"type">> := <<"ready">>} = E, S) ->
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
    S2 = case {History, Busy, State, gtkgs:read(cd_composer, text)} of
        {[], false, <<"exported">>, <<>>} ->
            Intent = maps:get(<<"intent">>, E, <<>>),
            set(cd_composer, {text, Intent}),
            S1#{intent := Intent};
        _ -> S1
    end,
    set(cd_transcript, {scroll_end, true}),
    set(cd_composer, {focus, true}),
    controls(note(case Busy of true -> <<"Codex is working…"/utf8>>; false -> <<"Ready">> end, S2));
event(#{<<"type">> := <<"user">>, <<"text">> := Text}, S) ->
    case maps:get(busy, S) of true -> set(cd_composer, {text, <<>>}); false -> ok end,
    %% The aggregated diff belongs to one turn. Clear a previous preview
    %% even if this turn ultimately fails or makes no new changes.
    set(cd_diff, {text, <<>>}),
    set(cd_changes, {show, false}),
    controls(message(user, Text, view(false, S#{busy := true, intent := undefined,
                                              unsent_update := false})));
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
event(#{<<"type">> := <<"status">>, <<"turn_id">> := Turn, <<"text">> := Text}, S) ->
    controls(note(Text, S#{turn := Turn}));
event(#{<<"type">> := <<"status">>, <<"text">> := Text}, S) -> note(Text, S);
event(#{<<"type">> := <<"state">>, <<"state">> := State} = E, S) ->
    controls(note(maps:get(<<"text">>, E, State), S#{state := State}));
event(#{<<"type">> := Kind, <<"text">> := Text} = E, S)
        when Kind =:= <<"result">>; Kind =:= <<"error">> ->
    finish(Text, S#{state := maps:get(<<"state">>, E, maps:get(state, S))});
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
    %% Enter in an unfinished update must never launch a new turn.
    Draft = maps:get(unsent_update, S) orelse
            (is_binary(maps:get(turn, S)) andalso gtkgs:read(cd_composer, text) =/= <<>>),
    Ready = S#{busy := false, stopping := false, sending := undefined, turn := undefined,
               unsent_update := Draft,
               stream := undefined, draft := <<>>},
    controls(note(Text, message(outcome, Text, Ready))).

controls(#{busy := Busy, stopping := Stopping, state := State} = S) ->
    Send = allowed(send, State), Revise = allowed(revise, State),
    Idle = not Busy andalso maps:get(steering, S) =:= undefined,
    Update = Busy andalso is_binary(maps:get(turn, S)),
    CanUpdate = Update andalso not Stopping andalso maps:get(steering, S) =:= undefined,
    CanWrite = CanUpdate orelse (Idle andalso (Send orelse Revise)),
    Enter = Idle andalso Send andalso not maps:get(unsent_update, S),
    set(cd_composer, [{editable, CanWrite}, {submit_on_enter, Enter}]),
    set(cd_send, {show, Send andalso Idle}),
    set(cd_revise, {show, Revise andalso Idle}),
    set(cd_diagnostics, {show, allowed(diagnostics, State) andalso Idle}),
    set(cd_steer, [{show, Update}, {enable, CanUpdate}]),
    set(cd_stop, [{show, Busy}, {enable, not Stopping}]),
    set(cd_state, {label, case State of
        undefined -> <<>>;
        _ -> binary:replace(State, <<"_">>, <<" ">>, [global])
    end}),
    set(cd_hint, {label, case {Busy, Send, Revise} of
        {true, _, _} when Update -> <<"Send an update to this turn or stop it.">>;
        {true, _, _} -> <<"Closing the last window stops this turn.">>;
        {_, true, _} when Enter -> <<"Enter to send · Shift+Enter for a new line"/utf8>>;
        {_, true, _} -> <<"Click Send to Codex to start a new turn.">>;
        {_, _, true} -> <<"Revision queues a replacement candidate for verification.">>;
        _ when State =:= <<"verification_queued">> -> <<"Enable matching in Workbench or run erm work watch.">>;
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
    label(Top, undefined, "Sending shares your prompt and relevant code with OpenAI.", "chat-quiet"),
    Card = frame(Footer, vertical, "chat-composer-card"),
    Input = create(scrolled, cd_input, Card, [{height, 92}, {hexpand, true},
                                         {hscroll, never}, {vscroll, automatic}]),
    create(editor, cd_composer, Input, [{wrap, true}, {editable, false}, {hexpand, true},
        {class, "chat-composer"}, {accessible_label, "Message Codex"}]),
    Bar = frame(Card, horizontal, "chat-composer-controls"),
    label(Bar, cd_hint, "", "chat-hint"),
    button(Bar, cd_retry, "Reconnect", "chat-new", [{show, false}]),
    button(Bar, cd_stop, "Stop", "chat-quiet", [{show, false}]),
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
