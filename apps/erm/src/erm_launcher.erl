%% A touch-friendly application launcher. Only entries in the fixed catalog
%% below can be started, and the search field never supplies a module name.
-module(erm_launcher).
-behaviour(gen_server).

-export([start/1, show/0, close/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {monitor, buttons, matches}).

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

init(_Config) ->
    Server = gtkgs:server(),
    case gtkgs:create_tree(Server, tree()) of
        {ok, [_]} ->
            Buttons = [button(Name, Module) || {Name, Module} <- apps()],
            ok = present(),
            {ok, #state{monitor = monitor(process, Server), buttons = Buttons, matches = Buttons}};
        {error, Reason} -> {stop, Reason}
    end.

tree() ->
    [{window, launcher_window, [{title, "ERM Applications"}, {wm_class, "erm_launcher"},
        {width, 360}, {height, 560}, {show, false}, {chat_shortcuts, true}], [
        {frame, [{orient, vertical}, {spacing, 8}, {margin, 12}], [
            {entry, launcher_search, [{placeholder, "Find an application"},
                {accessible_label, "Find an application"}, {change_events, true}, {hexpand, true}]},
            {scrolled, [{orient, vertical}, {expand, true}, {hscroll, never}, {vscroll, automatic}], [
                {frame, launcher_list, [{orient, vertical}, {spacing, 6}, {hexpand, true}]}
            ]},
            {label, launcher_status, [{wrap, true}]}
        ]}
    ]}].

button(Name, Module) ->
    {gtkgs_ref, _, _} = Ref = gtkgs:create(button, launcher_list,
        [{label, Name}, {show, true}, {min_height, 48}, {hexpand, true}]),
    {Ref, string:casefold(unicode:characters_to_binary(Name)), Module}.

present() ->
    ok = gtkgs:config(launcher_window, {show, true}),
    gtkgs:config(launcher_search, {setfocus, true}).

handle_call(show, _, S) -> {reply, present(), S};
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
handle_info({gtkgs, launcher_window, keypress, _, [escape | _]}, S) -> {stop, normal, S};
handle_info({gtkgs, launcher_window, Event, _, _}, S) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, _, _}, #state{monitor = Mon} = S) -> {stop, normal, S};
handle_info(_, S) -> {noreply, S}.

filter(Text, #state{buttons = Buttons, matches = Old} = S) ->
    Query = string:casefold(string:trim(Text)),
    Matches = [B || {_, Name, _} = B <- Buttons, string:find(Name, Query) =/= nomatch],
    [gtkgs:config(Ref, {show, false}) || {Ref, _, _} <- Old -- Matches],
    [gtkgs:config(Ref, {show, true}) || {Ref, _, _} <- Matches -- Old],
    status(case Matches of [] -> "No matching applications"; _ -> "" end),
    S#state{matches = Matches}.

launch({_, _, Module}) ->
    try Module:show() of
        {error, _} -> status("Could not open this application.");
        _ -> status("")
    catch
        _:_ -> status("Could not open this application.")
    end.

status(Text) -> gtkgs:config(launcher_status, {label, Text}).

terminate(_, _) ->
    try gtkgs:destroy(launcher_window) catch _:_ -> ok end.
