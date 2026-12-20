%% A touch-friendly application launcher. Search only filters buttons.
%% The phone desktop also offers installed applications through erm_appmenu.
-module(erm_launcher).
-behaviour(gen_server).

-export([start/1, show/0, close/0, desktop/1, start_desktop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {monitor, buttons, matches, mode = launcher}).

%% The CLI has already awaited the running user's renderer. Never ask
%% erm_sup to start GTK from a child's init callback under that supervisor.
desktop(Profile) ->
    %% A renderer shutdown invalidates every widget. Let the next Home
    %% request recreate them after GTK is available, without a restart loop.
    Spec = #{id => ?MODULE, start => {?MODULE, start_desktop, [Profile]},
             restart => temporary},
    case supervisor:start_child(erm_sup, Spec) of
        {ok, _} -> ok;
        {error, {already_started, Pid}} -> gen_server:call(Pid, show);
        Error -> Error
    end.

start_desktop(Profile) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, {desktop, Profile}, []).

start(Config) ->
    case erm_gtk_session:ensure_ready() of
        ok -> gen_server:start_link({local, ?MODULE}, ?MODULE, Config, []);
        {error, _} = Error -> Error
    end.

show() ->
    case whereis(?MODULE) of
        undefined -> start([]);
        Pid -> gen_server:call(Pid, show)
    end.

close() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:stop(Pid)
    end.

apps() ->
    [
        {"Games", erm_games},
        {"ERM Gym", erm_gym},
        {"ERM Shop", erm_shop},
        {"Theme & Appearance", erm_appearance},
        {"ECAI Chat", erm_chat},
        {"ERM Workbench", erm_workbench},
        {"ECAI Locate", erm_locate},
        {"ECAI Operator", erm_ecai_operator},
        {"Unlock DamageBDD node", erm_node_unlock},
        {"Dose", erm_dose}
    ].

init({desktop, #{window := Options, css := Css, shortcuts := Shortcuts}}) ->
    ok = gtkgs:set_themed_stylesheet(erm_launcher_style, Css),
    Titled = lists:keystore(title, 1, Options, {title, "ERM Desktop"}),
    Window = lists:keystore(window_role, 1, Titled, {window_role, "erm-phone-desktop"}),
    build(desktop, Window, Shortcuts ++ installed());
init(_Config) ->
    build(launcher, [{title, "ERM Applications"}, {wm_class, "erm_launcher"},
                     {width, 360}, {height, 560}, {show, false}], apps()).

%% An unreadable desktop entry must never prevent access to the phone.
installed() ->
    try
        {ok, Rows} = erm_appmenu:items(),
        [{Name, {application, Value}} ||
            #{label := Name, value := Value} <- Rows]
    catch _:_ -> [] end.

build(Mode, Window, Apps) ->
    Server = gtkgs:server(),
    case gtkgs:create_tree(Server, tree(Mode, Window)) of
        {ok, [_]} ->
            Buttons = [button(Name, Target) || {Name, Target} <- Apps],
            S = #state{monitor = monitor(process, Server), buttons = Buttons, matches = Buttons, mode = Mode},
            ok = present(S),
            {ok, S};
        {error, Reason} -> {stop, Reason}
    end.

tree(Mode, Window) ->
    Heading = case Mode of
        desktop -> [{label, [{text, "ERM Desktop"}, {align, start}, {class, "ph_desktop"}]}];
        launcher -> []
    end,
    [{window, launcher_window, [{chat_shortcuts, true} | Window], [
        {frame, [{orient, vertical}, {spacing, 8}, {margin, 12}], Heading ++ [
            {entry, launcher_search, [{placeholder, "Find an application"},
                {accessible_label, "Find an application"}, {change_events, true}, {hexpand, true}]},
            {scrolled, [{orient, vertical}, {expand, true}, {hscroll, never}, {vscroll, automatic}], [
                {frame, launcher_list, [{orient, vertical}, {spacing, 6}, {hexpand, true}]}
            ]},
            {label, launcher_status, [{wrap, true}]}
        ]}
    ]}].

button(Name, Target) ->
    %% Keep long desktop entry names from widening the phone window. Retain
    %% the full label for accessibility and search.
    Options = case Target of
        {application, _} ->
            Label = case string:length(Name) > 26 of
                true -> unicode:characters_to_binary([string:slice(Name, 0, 25), "…"]);
                false -> Name
            end,
            [{label, Label}, {accessible_label, Name}];
        Fun when is_function(Fun, 0) -> [{label, Name}, {class, "ph_shortcut"}];
        _ -> [{label, Name}]
    end,
    {gtkgs_ref, _, _} = Ref = gtkgs:create(button, launcher_list,
        [{show, true}, {min_height, 48}, {hexpand, true} | Options]),
    {Ref, string:casefold(unicode:characters_to_binary(Name)), Target}.

%% Focusing the search field on login would cover the launcher with the
%% touchscreen keyboard. Give it focus only when the user taps it.
present(#state{mode = desktop, buttons = [{First, _, _} | _]}) ->
    ok = gtkgs:config(First, {setfocus, true}),
    gtkgs:config(launcher_window, {show, true});
present(_) ->
    ok = gtkgs:config(launcher_window, {show, true}),
    gtkgs:config(launcher_search, {setfocus, true}).

handle_call(show, _, #state{mode = desktop} = S) ->
    {reply, ok, home(S)};
handle_call(show, _, S) -> {reply, present(S), S};
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, launcher_search, change, _, [#{text := Text}]}, S) ->
    {noreply, filter(Text, S)};
handle_info({gtkgs, launcher_search, keypress, _, ['Return', Text]}, S) ->
    Next = filter(Text, S),
    case Next#state.matches of
        [First | _] -> launch(First);
        [] -> ok
    end,
    {noreply, Next};
handle_info({gtkgs, Ref, click, _, _}, S) ->
    case lists:keyfind(Ref, 1, S#state.matches) of
        false -> ok;
        Button -> launch(Button)
    end,
    {noreply, S};
handle_info({gtkgs, launcher_window, hidden, _, _}, #state{mode = desktop} = S) ->
    {noreply, home(S)};
handle_info({gtkgs, launcher_window, keypress, _, [escape | _]}, #state{mode = desktop} = S) ->
    {noreply, home(S)};
handle_info({gtkgs, launcher_window, keypress, _, [escape | _]}, S) -> {stop, normal, S};
handle_info({gtkgs, launcher_window, Event, _, _}, S) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, _, _}, #state{monitor = Mon} = S) -> {stop, normal, S};
handle_info(_, S) -> {noreply, S}.

home(S) ->
    ok = gtkgs:config(launcher_search, {text, ""}),
    Next = filter("", S),
    ok = present(Next),
    Next.

filter(Text, #state{buttons = Buttons, matches = Old} = S) ->
    Query = string:casefold(string:trim(Text)),
    Matches = [B || {_, Name, _} = B <- Buttons, string:find(Name, Query) =/= nomatch],
    [gtkgs:config(Ref, {show, false}) || {Ref, _, _} <- Old -- Matches],
    [gtkgs:config(Ref, {show, true}) || {Ref, _, _} <- Matches -- Old],
    status(case Matches of [] -> "No matching applications"; _ -> "" end),
    S#state{matches = Matches}.

launch({_, _, Target}) ->
    try activate(Target) of
        {error, _} -> status("Could not open this application.");
        _ -> status("")
    catch
        _:_ -> status("Could not open this application.")
    end.

activate(Action) when is_function(Action, 0) -> Action();
activate({application, Value}) -> erm_appmenu:activate(Value);
activate(Module) -> Module:show().

status(Text) -> gtkgs:config(launcher_status, {label, Text}).

terminate(_, #state{mode = Mode}) ->
    case Mode of
        desktop -> try gtkgs:remove_stylesheet(erm_launcher_style) catch _:_ -> ok end;
        launcher -> ok
    end,
    try gtkgs:destroy(launcher_window) catch _:_ -> ok end.
