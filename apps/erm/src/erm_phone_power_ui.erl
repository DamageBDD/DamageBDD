%% One GTKGS window per phone VM. The greeter never creates session controls.
-module(erm_phone_power_ui).
-behaviour(gen_server).

-export([show/2, close/0]).
-export([init/1, handle_continue/2, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {role, gtk, page = hidden, values = #{}, timer, job = idle}).

show(settings, greeter) -> {error, forbidden};
show(Page, Role) when (Page =:= menu orelse Page =:= settings),
                      (Role =:= session orelse Role =:= greeter);
                      Role =:= greeter, (Page =:= {confirm, reboot} orelse Page =:= {confirm, poweroff}) ->
    %% The key handler can request a menu. Never call back synchronously into
    %% its settings API while it is waiting for this request to complete.
    case gen_server:start({local, ?MODULE}, ?MODULE, Role, []) of
        {ok, Pid} -> gen_server:cast(Pid, {show, Page, Role});
        {error, {already_started, Pid}} -> gen_server:cast(Pid, {show, Page, Role});
        _ -> {error, unavailable}
    end.

close() -> gen_server:cast(?MODULE, close).

init(Role) ->
    case whereis(gtkgs) of
        undefined -> {stop, no_renderer};
        Server ->
            {ok, #state{role = Role, gtk = monitor(process, Server)}, {continue, {build, Server}}}
    end.

handle_continue({build, Server}, #state{role = Role} = S) ->
    ok = gtkgs:set_themed_stylesheet(erm_phone_power, css()),
    {ok, [_]} = gtkgs:create_tree(Server, tree(Role)),
    {noreply, S}.

handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast({show, Page, Role}, #state{role = Role, job = idle} = S) ->
    {noreply, present(Page, S)};
handle_cast(close, S) -> {noreply, hide(S)};
handle_cast(_, S) -> {noreply, S}.

handle_info({'DOWN', Ref, process, _, _}, #state{gtk = Ref} = S) ->
    {stop, normal, S};
handle_info({gtkgs, power_window, hidden, _, _}, S) ->
    {noreply, hide(S)};
handle_info({gtkgs, power_window, keypress, _, [escape | _]}, S) ->
    {noreply, hide(S)};
handle_info({gtkgs, _, click, Action, _}, #state{job = idle} = S) ->
    {noreply, click(Action, S)};
handle_info({arm, Ref}, #state{page = {confirm, Action}, timer = Ref} = S) ->
    ok = gtkgs:config(power_accept, {enable, true}),
    {noreply, S#state{page = {armed, Action}}};
handle_info({timeout, Ref, dismiss}, #state{timer = Ref} = S) ->
    {noreply, hide(S)};
handle_info({'DOWN', Ref, process, _, Result}, #state{job = Ref} = S) ->
    ok = gtkgs:config(power_content, {enable, true}),
    {noreply, finished(Result, S#state{job = idle})};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) ->
    cancel(S),
    try gtkgs:destroy(power_window) catch _:_ -> ok end,
    try gtkgs:remove_stylesheet(erm_phone_power) catch _:_ -> ok end.

click(cancel, S) -> hide(S);
click(settings, #state{page = menu, role = session} = S) -> present(settings, S);
click({step, Key, Dir}, #state{page = settings, values = Values} = S) ->
    Choices = choices(Key),
    {Before, _} = lists:splitwith(fun(V) -> V =/= maps:get(Key, Values) end, Choices),
    N = length(Choices),
    Value = lists:nth(1 + (N + length(Before) + Dir) rem N, Choices),
    display(Key, Value),
    S#state{values = Values#{Key := Value}};
click(save, #state{page = settings, role = session, values = Values} = S) ->
    request(fun() -> erm_phone_power:save(Values) end, S);
click(screen_off, #state{page = menu} = S) ->
    request(fun() -> erm_phone_power:action(screen_off) end, S);
click(logout, #state{page = menu, role = session} = S) -> present({confirm, logout}, S);
click(poweroff, #state{page = menu} = S) -> present({confirm, poweroff}, S);
click(confirm, #state{page = {armed, Action}} = S) ->
    request(fun() -> erm_phone_power:action(Action) end, S);
click(_, S) -> S.

request(Fun, S) ->
    ok = gtkgs:config(power_content, {enable, false}),
    cancel(S),
    {_, Ref} = spawn_monitor(fun() -> exit({completed, Fun()}) end),
    S#state{job = Ref, timer = undefined}.

finished(_, #state{page = hidden} = S) -> S;
finished({completed, ok}, S) -> hide(S);
finished(_, #state{page = settings} = S) ->
    text(power_note, "Could not save. Check your settings and try again."), S;
finished(_, S) ->
    Next = present(menu, S),
    text(power_note, "Power action unavailable. Check your permissions."), Next.

hide(S) ->
    cancel(S),
    ok = gtkgs:config(power_window, {show, false}),
    S#state{page = hidden, values = #{}, timer = undefined}.

cancel(#state{timer = undefined}) -> ok;
cancel(#state{timer = Ref}) -> erlang:cancel_timer(Ref).

present(Page, #state{role = Role} = S) ->
    cancel(S),
    visible(power_menu, Page =:= menu),
    visible(power_confirm, is_tuple(Page)),
    case Role of
        session -> visible(power_editor, Page =:= settings);
        greeter -> ok
    end,
    {Title, Note, Values, Timer} = case Page of
        menu ->
            {"Power", "Turning off the screen does not lock it.", #{}, dismiss(30000)};
        settings ->
            Current = case S#state.page of
                settings -> S#state.values;
                _ -> erm_phone_power:settings()
            end,
            [display(K, maps:get(K, Current)) || {K, _} <- fields()],
            {"Power & screen", "These settings apply while you are signed in.", Current, undefined};
        {confirm, Action} ->
            {Question, Label, Warning} = case Action of
                logout -> {"Log out?", "Log out", "Your apps will close. Save your work first."};
                reboot -> {"Restart?", "Restart", "This restarts the phone for everyone."};
                poweroff -> {"Shut down?", "Shut down", "This turns off the phone for everyone. Save your work first."}
            end,
            %% Ignore the second tap of a double tap. Replacing or dismissing
            %% this dialog invalidates both timers via its unique reference.
            ok = gtkgs:config(power_accept, [{label, Label}, {enable, false}]),
            Ref = dismiss(10000),
            erlang:send_after(350, self(), {arm, Ref}),
            {Question, Warning, #{}, Ref}
    end,
    text(power_title, Title),
    text(power_note, Note),
    ok = gtkgs:config(power_view, {scroll_y, 0}),
    ok = gtkgs:config(power_cancel, {setfocus, true}),
    visible(power_window, true),
    S#state{page = Page, values = Values, timer = Timer}.

dismiss(Ms) -> erlang:start_timer(Ms, self(), dismiss).
visible(Id, Bool) -> ok = gtkgs:config(Id, {show, Bool}).
text(Id, Value) -> ok = gtkgs:config(Id, {label, Value}).

fields() -> [{short_press, "Single press"}, {long_press, "Long press"},
             {hold_ms, "Hold duration"}, {timeout, "Screen timeout"}].
choices(hold_ms) -> [500, 800, 1200, 1500];
choices(timeout) -> [0, 15, 30, 60, 120, 300, 600];
choices(_) -> [screen_off, menu, ignore].

display(Key, Value) -> text(Key, label(Key, Value)).
label(_, screen_off) -> "Screen off";
label(_, menu) -> "Power menu";
label(_, ignore) -> "Do nothing";
label(timeout, 0) -> "Never";
label(timeout, 60) -> "1 minute";
label(timeout, Sec) when Sec >= 60 -> integer_to_list(Sec div 60) ++ " minutes";
label(timeout, Sec) -> integer_to_list(Sec) ++ " seconds";
label(hold_ms, Ms) -> float_to_list(Ms / 1000, [{decimals, 1}]) ++ " seconds".

tree(Role) ->
    [{window, power_window, [{title, "ERM Power"}, {width, 360}, {height, 720},
        {min_width, 280}, {min_height, 200}, {class, "erm_power"}, {wm_class, "erm_power"},
        {show, false}, {chat_shortcuts, true}], [
        {scrolled, power_view, [{expand, true}, {hscroll, never}, {vscroll, automatic}], [
            {frame, power_content, [{orient, vertical}, {spacing, 10}, {margin, 16},
                                    {hexpand, true}, {vexpand, true}, {valign, center}], [
                {label, [{text, "ERM    /    PINEPHONE"}, {align, start}, {class, "brand"}]},
                {label, power_title, [{align, start}, {class, "title"}]},
                {label, power_note, [{wrap, true}, {max_width_chars, 30}, {align, fill}, {class, "note"}]},
                group(power_menu, menu(Role)),
                group(power_confirm, [button(power_accept, confirm, "Confirm", "danger")])
            ] ++ editor(Role) ++ [button(power_cancel, cancel, "Cancel", "quiet")]}
        ]}
    ]}].

group(Id, Children) ->
    {frame, Id, [{orient, vertical}, {spacing, 10}, {show, false}], Children}.

menu(Role) ->
    [button(power_blank, screen_off, "Turn screen off", "primary")] ++
    [button(power_logout, logout, "Log out", "choice") || Role =:= session] ++
    [button(power_shutdown, poweroff, "Shut down", "danger")] ++
    [button(power_settings, settings, "Power settings", "choice") || Role =:= session].

editor(greeter) -> [];
editor(session) ->
    [group(power_editor, [field(K, Name) || {K, Name} <- fields()] ++
        [button(power_save, save, "Save settings", "primary")])].

field(Key, Name) ->
    {frame, [{orient, vertical}, {spacing, 3}, {class, "option"}], [
        {label, [{text, Name}, {class, "caption"}, {align, center}]},
        {frame, [{orient, horizontal}, {spacing, 5}], [
            arrow(Key, -1, "‹", "Previous " ++ Name),
            {label, Key, [{class, "value"}, {hexpand, true}, {align, center}]},
            arrow(Key, 1, "›", "Next " ++ Name)
        ]}
    ]}.

arrow(Key, Dir, Label, Description) ->
    {button, [{data, {step, Key, Dir}}, {label, Label}, {accessible_label, Description},
              {class, "arrow"}, {min_width, 48}, {min_height, 48}]}.

button(Id, Data, Label, Class) ->
    {button, Id, [{data, Data}, {label, Label}, {class, Class}, {min_height, 50}, {hexpand, true}]}.

css() -> <<
".erm_power {background:{{bg}};color:{{text}};font-family:{{font}};}
.erm_power scrolledwindow,.erm_power viewport {background:transparent;}
.erm_power .brand {font-size:{{12px}};font-weight:800;letter-spacing:1px;color:{{accent_text}};}
.erm_power .title {font-size:{{26px}};font-weight:800;}
.erm_power .note {font-size:{{14px}};color:{{muted}};}
.erm_power .option {background:{{card}};border-radius:14px;padding:5px;}
.erm_power .caption {color:{{muted}};font-size:{{13px}};font-weight:600;}
.erm_power .value {font-size:{{17px}};font-weight:700;}
.erm_power button {background:{{card}};color:{{text}};border:1px solid {{border}};
    border-radius:12px;box-shadow:none;text-shadow:none;font-size:{{17px}};font-weight:600;padding:3px 6px;}
.erm_power button label {color:inherit;}
.erm_power button.quiet {background:transparent;}
.erm_power button.arrow {background:{{tint}};color:{{accent_text}};border:0;font-size:24px;}
.erm_power button.primary {background:{{accent}};color:{{on_accent}};border-color:{{accent}};}
.erm_power button.danger {background:{{danger_tint}};color:{{danger}};border-color:{{danger}};}
.erm_power button:active {background:{{active}};color:{{text}};}
.erm_power button:disabled {opacity:0.55;}
.erm_power button:focus-visible {outline:2px solid {{focus}};outline-offset:1px;}
">>.
