%% The phone desktop and standalone launcher share a searchable application catalog.
-module(erm_launcher).
-behaviour(gen_server).

-export([start/1, show/0, close/0, desktop/1, start_desktop/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-ifdef(TEST).
-export([matches/4, layout/2, appearance/2]).
-endif.

-record(state, {monitor, buttons, matches, mode, prefs, query = <<>>, pending, progress}).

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

init({desktop, #{window := Options, shortcuts := Shortcuts}}) ->
    Titled = lists:keystore(title, 1, Options, {title, "ECAI Desktop"}),
    Window = lists:keystore(window_role, 1, Titled, {window_role, "erm-phone-desktop"}),
    build(desktop, Window, Shortcuts);
init(_Config) ->
    build(launcher, [{title, "ECAI Applications"}, {wm_class, "erm_launcher"},
                     {width, 360}, {height, 560}, {show, false}], []).

build(Mode, Window, Shortcuts) ->
    Server = gtkgs:server(),
    Prefs = erm_launcher_settings:load(Mode),
    Progress = case Mode of desktop -> erm_launcher_settings:progress(); launcher -> undefined end,
    View = layout(Progress, Prefs),
    Apps = erm_launcher_catalog:items(Mode, Shortcuts),
    ok = gtkgs:set_themed_stylesheet(erm_launcher_style, css()),
    case gtkgs:create_tree(Server, tree(Progress, Window, Prefs)) of
        {ok, [_]} ->
            Buttons = [button(A, View) || A <- Apps],
            Visible = [B || {_, _, App} = B <- Buttons, initially_visible(App)],
            S = #state{monitor = monitor(process, Server), buttons = Buttons,
                       matches = Visible, mode = Mode, prefs = Prefs, progress = Progress},
            ok = present(S),
            {ok, S};
        {error, Reason} -> {stop, Reason}
    end.

layout(undefined, #{view := View}) -> {launcher, View};
layout(Progress, #{view := View}) -> {erm_launcher_settings:stage(Progress), View}.

header(undefined) ->
    {label, [{text, "Applications"}, {hexpand, true}, {align, start}, {class, "la_title"}]};
header(Progress) ->
    {button, launcher_stage, stage_control(Progress)}.

stage_control({Mode, _} = Progress) ->
    Prefix = case Mode of auto -> "Auto / "; _ -> "" end,
    Label = Prefix ++ string:titlecase(atom_to_list(erm_launcher_settings:stage(Progress))),
    {Next, _} = erm_launcher_settings:cycle(Progress),
    Help = Label ++ ". Tap to switch to " ++ atom_to_list(Next),
    [{label, Label}, {hexpand, true}, {min_height, 50}, {class, "la_control"},
     {accessible_label, Help}, {tooltip, Help}].

hint({Mode, _} = Progress) -> stage_hint(Mode, erm_launcher_settings:stage(Progress)).

stage_hint(auto, simple) ->
    "Tap an app to open it. Home adds shortcuts after 5 opens. Tap Auto to stay here.";
stage_hint(auto, guided) ->
    "Type / for shortcuts. Enter opens the first match. Home gets more compact after 20 opens.";
stage_hint(_, simple) -> "Tap an app to open it. Tap Simple above to try shortcuts.";
stage_hint(_, guided) -> "Search by name or type / to see shortcuts. Enter opens the first match.";
stage_hint(_, expert) -> "Type / for shortcuts or search by name".

tree(Progress, Window, #{view := Base, search := Position} = Prefs) ->
    {Stage, _} = View = layout(Progress, Prefs),
    Tips = case Stage of
        launcher -> [];
        _ -> [{label, launcher_tip, [{text, hint(Progress)}, {wrap, true}, {class, "la_status"}]}]
    end,
    Options = lists:keystore(class, 1, Window, {class, "erm_launcher"}),
    [{window, launcher_window, [{chat_shortcuts, true} | Options], [
        {frame, [{orient, vertical}, {margin, 10}], [
            {frame, [{orient, horizontal}, {spacing, 6}], [
                header(Progress),
                {button, launcher_view, view_control(Base)}
            ]}
        ] ++ Tips ++ [
            {frame, launcher_top, [], search_at(top, Position)},
            {label, launcher_status, [{wrap, true}, {show, false}, {class, "la_status"}]},
            {scrolled, launcher_scroll, [{orient, vertical}, {expand, true},
                    {hscroll, never}, {vscroll, automatic}, {class, "la_scroll"}], [
                {flow, launcher_list, [{spacing, gap(View)}, {homogeneous, true}, {min_children, 1},
                    {max_children, columns(View)}, {hexpand, true}, {valign, start}]}
            ]},
            {frame, launcher_bottom, [], search_at(bottom, Position)}
        ]}
    ]}].

columns({_, list}) -> 1;
columns({simple, icons}) -> 3;
columns({expert, icons}) -> 8;
columns({_, icons}) -> 6.

gap({expert, _}) -> 3;
gap(_) -> 8.

view_control(icons) -> control("List", "view-list-symbolic", "Switch to list view");
view_control(list) -> control("Icons", "view-grid-symbolic", "Switch to icon view").

control(Label, Icon, Help) ->
    [{label, Label}, {icon_name, Icon}, {icon_size, 20}, {icon_position, start}, {hexpand, false},
     {min_height, 50}, {accessible_label, Help}, {tooltip, Help}, {class, "la_control"}].

%% Only the results scroll. There is exactly one editable search field, also
%% when the virtual keyboard takes space away from the results.
search_at(Position, Position) -> search(Position, <<>>);
search_at(_, _) -> [].

search(Position, Text) ->
    Move = case Position of
        top -> control("Bottom", "go-bottom-symbolic", "Move search to bottom");
        bottom -> control("Top", "go-top-symbolic", "Move search to top")
    end,
    Class = case Position of top -> "la_top"; bottom -> "la_bottom" end,
    [{frame, launcher_bar, [{orient, horizontal}, {spacing, 8}, {hexpand, true}, {class, Class}], [
        {entry, launcher_search, [{placeholder, "Search apps"}, {text, Text},
            {accessible_label, "Search applications"}, {change_events, true},
            {width_chars, 6}, {min_height, 52}, {hexpand, true}, {class, "la_search"}]},
        {button, launcher_position, Move}
    ]}].

initially_visible(App) -> not maps:get(search_only, App, false).

button(#{keywords := Keywords} = App, View) ->
    {gtkgs_ref, _, _} = Ref = gtkgs:create(button, launcher_list,
        [{show, initially_visible(App)}, {hexpand, true} | appearance(App, View)]),
    {Ref, string:casefold(Keywords), App}.

%% Only expose shortcuts already present in the role-filtered catalog.
alias_for(#{shortcut := true, id := Id}) ->
    case Id of
        <<"chat">> -> <<"/c">>;
        <<"dashboard">> -> <<"/d">>;
        <<"node-unlock">> -> <<"/u">>;
        <<"phone-settings">> -> <<"/s">>;
        <<"phone-power">> -> <<"/p">>;
        _ -> undefined
    end;
alias_for(_) -> undefined.

appearance(#{label := Name, icon := Icon, shortcut := Shortcut} = App, {Stage, _} = View) ->
    Label = case alias_for(App) of
        Code when is_binary(Code), (Stage =:= guided orelse Stage =:= expert) ->
            <<Code/binary, "  ", Name/binary>>;
        _ -> Name
    end,
    {Position, Size, Width, Height, Style} = case View of
        {expert, icons} -> {top, 24, 76, 72, "la_tile la_dense"};
        {expert, list} -> {start, 22, 0, 48, "la_row la_dense"};
        {_, icons} -> {top, 38, 94, 108, "la_tile"};
        {_, list} -> {start, 30, 0, 64, "la_row"}
    end,
    Class = case Shortcut of true -> Style ++ " la_pinned"; false -> Style end,
    [{label, Label}, {accessible_label, Label}, {tooltip, Name}, {classes, Class},
     {icon_name, Icon}, {icon_size, Size}, {icon_position, Position},
     {min_height, Height}, {min_width, Width}].

%% Focusing the search field on login would open the touchscreen keyboard.
present(#state{mode = desktop}) ->
    ok = gtkgs:config(launcher_view, {setfocus, true}),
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
        [First | _] -> {noreply, launch(First, Next)};
        [] -> {noreply, Next}
    end;
handle_info({gtkgs, launcher_stage, click, _, _}, #state{mode = desktop, progress = P} = S) ->
    {noreply, change_progress(erm_launcher_settings:cycle(P), S)};
handle_info({gtkgs, launcher_view, click, _, _}, #state{prefs = Prefs} = S) ->
    View = case maps:get(view, Prefs) of icons -> list; list -> icons end,
    Next = Prefs#{view := View},
    {noreply, remember(Next, reflow(S#state{prefs = Next}))};
handle_info({gtkgs, launcher_position, click, _, _}, #state{prefs = Prefs, query = Text} = S) ->
    {Position, Slot} = case maps:get(search, Prefs) of
        top -> {bottom, launcher_bottom};
        bottom -> {top, launcher_top}
    end,
    ok = gtkgs:destroy(launcher_bar),
    {ok, [_]} = gtkgs:create_tree(Slot, search(Position, Text)),
    %% Restore editing after replacing the search bar, including its keyboard.
    ok = gtkgs:config(launcher_search, {setfocus, true}),
    {noreply, remember(Prefs#{search := Position}, S)};
handle_info({gtkgs, Ref, click, _, _}, S) ->
    case lists:keyfind(Ref, 1, S#state.matches) of
        false -> {noreply, S};
        Button -> {noreply, launch(Button, S)}
    end;
handle_info({gtkgs, launcher_window, hidden, _, _}, #state{mode = desktop} = S) ->
    {noreply, home(S)};
handle_info({gtkgs, launcher_window, keypress, _, [escape | _]}, #state{mode = desktop} = S) ->
    {noreply, home(S)};
handle_info({gtkgs, launcher_window, keypress, _, [escape | _]}, S) -> {stop, normal, S};
handle_info({gtkgs, launcher_window, Event, _, _}, S) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, _, _}, #state{monitor = Mon} = S) -> {stop, normal, S};
handle_info({'DOWN', Ref, process, _, Reason}, #state{pending = Ref} = S) ->
    case Reason of
        normal -> ok;
        media_disabled -> status("Media playback is disabled in this profile.");
        _ -> status("Could not open this application.")
    end,
    Ready = S#state{pending = undefined},
    case {Reason, S#state.mode} of
        {normal, desktop} ->
            {noreply, change_progress(erm_launcher_settings:advance(S#state.progress), Ready)};
        _ -> {noreply, Ready}
    end;
handle_info(_, S) -> {noreply, S}.

change_progress(P, #state{progress = P} = S) -> S;
change_progress({Mode, _} = P, #state{progress = {OldMode, _} = Old} = S) ->
    Next = S#state{progress = P},
    Updated = case Mode =:= OldMode andalso
                   erm_launcher_settings:stage(P) =:= erm_launcher_settings:stage(Old) of
        true -> Next;
        false ->
            ok = gtkgs:config(launcher_stage, stage_control(P)),
            reflow(Next)
    end,
    case erm_launcher_settings:save_progress(P) of
        ok -> ok;
        {error, _} -> status("Could not save Home progress. Changes last this session.")
    end,
    Updated.

reflow(#state{progress = P, prefs = Prefs, buttons = Buttons, query = Text} = S) ->
    {Stage, Base} = View = layout(P, Prefs),
    ok = gtkgs:config(launcher_list, [{max_children, columns(View)}, {spacing, gap(View)}]),
    [ok = gtkgs:config(Ref, appearance(App, View)) || {Ref, _, App} <- Buttons],
    ok = gtkgs:config(launcher_view, view_control(Base)),
    case Stage of
        launcher -> ok;
        _ -> ok = gtkgs:config(launcher_tip, {label, hint(P)})
    end,
    filter(Text, S).

remember(Prefs, S) ->
    case erm_launcher_settings:save(Prefs) of
        ok -> results(S#state.matches);
        {error, _} -> status("Layout changed for this session only. Could not save settings.")
    end,
    S#state{prefs = Prefs}.

home(S) ->
    ok = gtkgs:config(launcher_search, {text, ""}),
    Next = filter(<<>>, S),
    ok = present(Next),
    Next.

filter(Text, #state{buttons = Buttons, matches = Old} = S) ->
    Query = string:casefold(string:trim(unicode:characters_to_binary(Text))),
    {Stage, _} = layout(S#state.progress, S#state.prefs),
    Matches = [B || {_, Keys, App} = B <- Buttons, matches(Stage, Query, Keys, App)],
    [gtkgs:config(Ref, {show, false}) || {Ref, _, _} <- Old -- Matches],
    [gtkgs:config(Ref, {show, true}) || {Ref, _, _} <- Matches -- Old],
    ok = gtkgs:config(launcher_scroll, {scroll_y, 0}),
    results(Matches),
    S#state{matches = Matches, query = Text}.

%% Only offer secondary actions during a search. Clearing the query or
%% returning Home always restores a single tile for the primary application.
matches(_, <<>>, _, App) -> initially_visible(App);
matches(Stage, <<"/", _/binary>> = Query, _, App) when Stage =:= guided; Stage =:= expert ->
    case alias_for(App) of
        undefined -> false;
        Code -> Query =:= <<"/">> orelse Query =:= Code
    end;
matches(_, Query, Keys, _) -> string:find(Keys, Query) =/= nomatch.

results([]) -> status("No matching applications");
results(_) -> status("").

%% A slow application startup must not freeze the desktop or link a failing
%% application to the launcher. Ignore a second tap until startup completes.
launch({_, _, #{target := Target}}, #state{pending = undefined} = S) ->
    status(""),
    {_, Ref} = spawn_monitor(fun() ->
        case erm_launcher_catalog:activate(Target) of
            {error, media_disabled} -> exit(media_disabled);
            {error, _} -> exit(unavailable);
            _ -> ok
        end
    end),
    S#state{pending = Ref};
launch(_, S) -> S.

status(Text) -> gtkgs:config(launcher_status, [{label, Text}, {show, Text =/= ""}]).

terminate(_, _) ->
    try gtkgs:remove_stylesheet(erm_launcher_style) catch _:_ -> ok end,
    try gtkgs:destroy(launcher_window) catch _:_ -> ok end.

css() -> <<"
.erm_launcher {background:{{bg}};color:{{text}};font-family:{{font}};}
.erm_launcher .la_title {font-size:{{20px}};font-weight:800;}
.erm_launcher .la_top {margin-top:8px;}
.erm_launcher .la_scroll {margin:10px 0;}
.erm_launcher .la_scroll,.erm_launcher viewport,.erm_launcher flowboxchild
    {background:transparent;padding:0;border:none;}
.erm_launcher .la_tile,.erm_launcher .la_row,.erm_launcher .la_control {
    background:{{card}};color:{{text}};border:1px solid {{border}};border-radius:14px;
    padding:6px 12px;font-size:{{17px}};font-weight:600;box-shadow:none;text-shadow:none;}
.erm_launcher .la_tile {padding:6px 3px;font-size:{{14px}};}
.erm_launcher .la_dense {padding:2px 3px;font-size:{{14px}};border-radius:8px;}
.erm_launcher .la_control {padding:4px 10px;font-size:{{15px}};}
.erm_launcher .la_search {background:{{input}};color:{{text}};border:1px solid {{border}};
    border-radius:14px;font-size:{{17px}};padding:0 12px;}
.erm_launcher .la_pinned {background:{{tint}};border-color:{{accent}};color:{{accent_text}};}
.erm_launcher .la_tile image,.erm_launcher .la_row image {color:{{accent_text}};}
.erm_launcher .la_status {color:{{accent_text}};padding:6px;font-size:{{14px}};}
.erm_launcher .la_scroll button:hover,.erm_launcher .la_control:hover {background:{{hover}};}
.erm_launcher .la_scroll button:active,.erm_launcher .la_control:active {background:{{active}};}
.erm_launcher .la_scroll button:focus-visible,.erm_launcher .la_control:focus-visible,
.erm_launcher .la_search:focus-within {outline:2px solid {{focus}};outline-offset:-2px;}
">>.
