-module(erm_dialer).
-behaviour(gen_server).
-export([show/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(s, {gtk, number = "", status = {error, "Finding modem…"},
            poll, action, timer, visible = true}).

show() ->
    case gen_server:start({local, ?MODULE}, ?MODULE, [], []) of
        {ok, _} -> ok;
        {error, {already_started, Pid}} -> gen_server:cast(Pid, show);
        Error -> Error
    end.

init([]) ->
    Server = whereis(gtkgs),
    ok = gtkgs:set_themed_stylesheet(?MODULE, css()),
    {ok, [_]} = gtkgs:create_tree(Server, tree()),
    S = render(#s{gtk = monitor(process, Server)}),
    ok = gtkgs:config(dial_window, {show, true}),
    {ok, poll(S)}.

handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast(show, S) ->
    ok = gtkgs:config(dial_window, {show, true}),
    {noreply, poll(S#s{visible = true})};
handle_cast(_, S) -> {noreply, S}.

handle_info({'DOWN', Ref, process, _, _}, #s{gtk = Ref} = S) ->
    {stop, normal, S};
handle_info({gtkgs, dial_window, hidden, _, _}, S) ->
    {noreply, hide(S)};
handle_info({gtkgs, dial_window, keypress, _, [escape | _]}, S) ->
    ok = gtkgs:config(dial_window, {show, false}),
    {noreply, hide(S)};
handle_info({gtkgs, _, click, Key, _}, #s{visible = true, action = undefined} = S) ->
    {noreply, click(Key, S)};
handle_info({timeout, Ref, refresh}, #s{timer = Ref} = S) ->
    {noreply, poll(S#s{timer = undefined})};
handle_info({'DOWN', Ref, process, _, Result}, #s{poll = Ref} = S) ->
    Status = result(Result),
    Delay = case Status of {call, _, _, _} -> 1200; _ -> 3500 end,
    Next = S#s{poll = undefined, status = Status, timer = timer(Delay)},
    {noreply, case Status =:= S#s.status of true -> Next; false -> render(Next) end};
handle_info({'DOWN', Ref, process, _, Result}, #s{action = Ref} = S) ->
    Next = S#s{action = undefined},
    case result(Result) of
        ok -> {noreply, poll(render(Next#s{status = refreshing, number = ""}))};
        {error, Message} ->
            Failed = render(Next#s{status = {error, Message}}),
            T = case S#s.visible of true -> timer(2500); false -> undefined end,
            {noreply, Failed#s{timer = T}}
    end;
handle_info(_, S) -> {noreply, S}.

terminate(_, _) ->
    try gtkgs:destroy(dial_window) catch _:_ -> ok end,
    try gtkgs:remove_stylesheet(?MODULE) catch _:_ -> ok end,
    ok.

hide(S) ->
    render(cancel(S#s{visible = false, number = "", status = {error, "Finding modem…"}})).

timer(Ms) -> erlang:start_timer(Ms, self(), refresh).

%% Invalidate a pending snapshot before any user action. A late result must
%% never replace a newer call or re-enable a second dial request.
cancel(#s{timer = T} = S) ->
    case T of undefined -> ok; _ -> erlang:cancel_timer(T) end,
    S#s{timer = undefined, poll = undefined}.

poll(#s{visible = true, action = undefined, poll = undefined, timer = undefined} = S) ->
    S#s{poll = worker(poll)};
poll(S) -> S.

worker(Request) ->
    {_, Ref} = spawn_monitor(fun() -> exit({completed, erm_modem:run(Request)}) end),
    Ref.

result({completed, Value}) -> Value;
result(_) -> {error, "Modem unavailable"}.

request(Request, Message, S) ->
    ok = gtkgs:config(dial_content, {enable, false}),
    text(dial_status, Message),
    (cancel(S))#s{action = worker(Request)}.

click(dial, #s{number = N, status = {ready, M}} = S) ->
    case erm_modem:valid(N) of
        true -> request({dial, M, N}, "Calling…", S);
        false -> S
    end;
click(answer, #s{status = {call, C, "ringing-in", _}} = S) ->
    request({answer, C}, "Answering…", S);
click(hangup, #s{status = {call, C, _, _}} = S) ->
    request({hangup, C}, "Ending call…", S);
click(_, #s{status = {call, _, _, _}} = S) -> S;
click(Key, #s{number = N} = S) ->
    render(S#s{number = edit(Key, N)}).

edit(Key, N) ->
    case Key of
        clear -> "";
        erase when N =/= "" -> lists:droplast(N);
        $+ when N =:= "" -> "+";
        D when is_integer(D), D >= $0, D =< $9 ->
            Candidate = N ++ [D],
            case erm_modem:valid(Candidate) of true -> Candidate; false -> N end;
        _ -> N
    end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

edit_test() ->
    ?assertEqual("+123", lists:foldl(fun edit/2, "", "++12+3")),
    ?assertEqual("", edit(erase, "")),
    ?assertEqual("+1", edit(erase, "+12")),
    ?assertEqual("", edit(clear, "123")),
    Full = "+123456789012345",
    ?assertEqual(Full, edit($6, Full)).

stale_result_test() ->
    Ref = make_ref(),
    S = cancel(#s{poll = Ref}),
    ?assertEqual({noreply, S}, handle_info({'DOWN', Ref, process, self(),
        {completed, {ready, "old modem"}}}, S)).
-endif.

render(#s{status = {call, _, State, Number}} = S) ->
    ok = gtkgs:config(dial_content, {enable, true}),
    Incoming = State =:= "ringing-in",
    visible(dial_pad, false),
    visible(dial_live, true),
    visible(dial_answer, Incoming),
    text(dial_end, case Incoming of true -> "Decline"; false -> "End call" end),
    text(dial_number, Number),
    text(dial_status, caption(State)),
    S;
render(#s{number = N, status = Status} = S) ->
    ok = gtkgs:config(dial_content, {enable, S#s.action =:= undefined}),
    visible(dial_live, false),
    visible(dial_pad, true),
    text(dial_number, case N of "" -> "Enter number"; _ -> N end),
    text(dial_status, case Status of
        {ready, _} -> "Ready to call";
        {error, Message} -> Message;
        refreshing -> "Checking call…"
    end),
    ok = gtkgs:config(dial_start, {enable, is_tuple(Status) andalso
        element(1, Status) =:= ready andalso erm_modem:valid(N)}),
    ok = gtkgs:config(dial_clear, {enable, N =/= ""}),
    S.

caption("ringing-in") -> "Incoming call";
caption("dialing") -> "Calling…";
caption("ringing-out") -> "Ringing…";
caption("active") -> "Connected";
caption("held") -> "On hold";
caption(_) -> "Call in progress".

visible(Id, Value) -> ok = gtkgs:config(Id, {show, Value}).
text(Id, Value) -> ok = gtkgs:config(Id, {label, Value}).

tree() ->
    [{window, dial_window, [{title, "Phone"}, {wm_class, "erm_dialer"}, {class, "erm_dialer"},
        {width, 360}, {height, 640}, {min_width, 280}, {min_height, 200},
        {chat_shortcuts, true}, {show, false}], [
        {scrolled, dial_scroll, [{expand, true}, {hscroll, never}, {vscroll, automatic}], [
            {frame, dial_content, [{orient, vertical}, {spacing, 12}, {margin, 16},
                {hexpand, true}, {vexpand, true}, {valign, center}], [
                {label, [{text, "P H O N E"}, {class, "brand"}, {align, center}]},
                {label, dial_number, [{class, "number"}, {align, center}]},
                {label, dial_status, [{wrap, true}, {max_width_chars, 28}, {class, "status"},
                                      {align, center}]},
                {frame, dial_pad, [{orient, vertical}, {spacing, 8}], [
                    row("123"), row("456"), row("789"), row([$+, $0, erase]),
                    {button, dial_start, button(dial, "Call", "primary")},
                    {button, dial_clear, button(clear, "Clear number", "quiet")}
                ]},
                {frame, dial_live, [{orient, vertical}, {spacing, 12}], [
                    {button, dial_answer, button(answer, "Answer", "primary")},
                    {button, dial_end, button(hangup, "End call", "danger")}
                ]}
            ]}
        ]}
    ]}].

row(Keys) ->
    {frame, [{orient, horizontal}, {spacing, 8}], [key(K) || K <- Keys]}.

key(erase) -> {button, [{accessible_label, "Delete last digit"} | button(erase, "⌫", "key")]};
key(K) -> {button, button(K, [K], "key")}.

button(Action, Label, Class) ->
    [{data, Action}, {label, Label}, {class, Class}, {min_height, 50},
     {min_width, 56}, {hexpand, true}].

css() -> <<
".erm_dialer {background:{{bg}};color:{{text}};font-family:{{font}};}
.erm_dialer scrolledwindow,.erm_dialer viewport {background:transparent;}
.erm_dialer .brand {color:{{accent_text}};font-size:{{13px}};font-weight:800;}
.erm_dialer .number {font-size:{{22px}};font-weight:700;font-feature-settings:'tnum';}
.erm_dialer .status {color:{{muted}};font-size:{{15px}};margin-bottom:6px;}
.erm_dialer button {background:{{card}};color:{{text}};border:1px solid {{border}};
 border-radius:24px;font-size:{{17px}};font-weight:700;box-shadow:none;text-shadow:none;padding:2px;}
.erm_dialer button label {color:inherit;}
.erm_dialer button.key {font-size:{{23px}};font-weight:600;}
.erm_dialer button.primary {background:{{accent}};color:{{on_accent}};border-color:{{accent}};margin-top:6px;}
.erm_dialer button.danger {background:{{danger_tint}};color:{{danger}};border-color:{{danger}};}
.erm_dialer button.quiet {background:transparent;color:{{muted}};border-color:transparent;font-size:{{14px}};}
.erm_dialer button:active {background:{{active}};color:{{text}};}
.erm_dialer button:disabled {opacity:0.45;}
.erm_dialer button:focus-visible {outline:2px solid {{focus}};outline-offset:1px;}
">>.
