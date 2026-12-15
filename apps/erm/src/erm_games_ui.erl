%% Native ERM game library. Discovery and process work stay in erm_games;
%% this owner only renders bounded pages and sends explicit user actions.
-module(erm_games_ui).
-behaviour(gen_server).

-export([show/0, start_link/0, close/0, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2,
         terminate/2, code_change/3]).
-ifdef(TEST).
-export([visible_games/4, parse_arguments/1, parse_environment/1]).
-endif.

-define(PAGE_SIZE, 12).
-define(POLL_MS, 900).

show() ->
    case whereis(?MODULE) of
        undefined ->
            case gen_server:start({local, ?MODULE}, ?MODULE, [], []) of
                {error, {already_started, Pid}} -> gen_server:call(Pid, show, 20000);
                Result -> Result
            end;
        Pid -> gen_server:call(Pid, show, 20000)
    end.
start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
close() -> case whereis(?MODULE) of undefined -> ok; P -> gen_server:stop(P) end.
status() -> case whereis(?MODULE) of
    undefined -> #{open => false};
    Pid -> gen_server:call(Pid, status)
end.

init([]) ->
    try
        case erm_games:ensure_started() of
            {error, Why} -> error({games_unavailable, Why});
            _ -> ok
        end,
        case whereis(gtknode4) of
            undefined ->
                case erm_sup:start_gtknode4_on_demand() of
                    {error, Why0} -> error({gtk_unavailable, Why0});
                    _ -> ok
                end;
            _ -> ok
        end,
        ok = gtknode4:await_ready(15000),
        _ = gtkgs:start(),
        ok = gtkgs:set_stylesheet(erm_games_style, css()),
        Widgets = build(),
        ok = gtkgs:config(maps:get(window, Widgets), {map, true}),
        ok = gtkgs:config(maps:get(search, Widgets), {focus, true}),
        self() ! poll,
        {ok, #{widgets => Widgets, games => [], snapshot => undefined,
               query => <<>>, filter => all, sort => recent, page => 0,
               selected => undefined, cards => [], card_key => undefined,
               detail_key => undefined, header_key => undefined, detail_open => false,
               refresh => undefined, action => undefined, timer => undefined,
               search_timer => undefined, search_token => undefined,
               editor => undefined, log_window => undefined}}
    catch Class:Reason:Stack ->
        cleanup(),
        {stop, {games_window_unavailable, Class, Reason, Stack}}
    end.

handle_call(show, _, S) ->
    ok = gtkgs:config(maps:get(window, maps:get(widgets, S)), {map, true}),
    {reply, ok, start_refresh(S)};
handle_call(status, _, S) ->
    %% Local BDD/diagnostic handles, not form values or process environment.
    {reply, #{open => true, selected => maps:get(selected, S),
              filter => maps:get(filter, S), query => maps:get(query, S),
              sort => maps:get(sort, S), page => maps:get(page, S),
              visible_ids => [maps:get(id, C) || C <- maps:get(cards, S)],
              widgets => maps:get(widgets, S), cards => maps:get(cards, S),
              editor => editor_public(maps:get(editor, S)),
              busy => maps:get(action, S) =/= undefined}, S};
handle_call(_, _, S) -> {reply, {error, unsupported_request}, S}.
handle_cast(_, S) -> {noreply, S}.

handle_info(poll, S) -> {noreply, start_refresh(S#{timer := undefined})};
handle_info({games_snapshot, Ref, {ok, Snapshot}},
            S = #{refresh := #{ref := Ref, monitor := Mon}}) when is_map(Snapshot) ->
    erlang:demonitor(Mon, [flush]),
    S1 = case Snapshot =:= maps:get(snapshot, S) of
        true -> S#{refresh := undefined};
        false -> render(Snapshot, S#{refresh := undefined})
    end,
    {noreply, schedule_poll(S1)};
handle_info({games_snapshot, Ref, Result},
            S = #{refresh := #{ref := Ref, monitor := Mon}}) ->
    erlang:demonitor(Mon, [flush]),
    notice(error_text(Result)),
    {noreply, schedule_poll(S#{refresh := undefined})};
handle_info({games_action, Ref, Tag, Result},
            S = #{action := #{ref := Ref, monitor := Mon}}) ->
    erlang:demonitor(Mon, [flush]),
    S1 = action_result(Tag, Result, S#{action := undefined}),
    {noreply, restart_refresh(gate(S1))};
handle_info({'DOWN', Mon, process, _, Reason},
            S = #{refresh := #{monitor := Mon}}) ->
    notice(error_text({refresh_failed, Reason})),
    {noreply, schedule_poll(S#{refresh := undefined})};
handle_info({'DOWN', Mon, process, _, Reason},
            S = #{action := #{monitor := Mon}}) ->
    notice(error_text({action_failed, Reason})),
    {noreply, gate(S#{action := undefined})};
handle_info({apply_search, Token}, S = #{search_token := Token}) ->
    {noreply, render_library(S#{query := read_text(games_search), page := 0,
                               search_timer := undefined, search_token := undefined})};
handle_info({apply_search, _}, S) -> {noreply, S};
handle_info({gtkgs, games_window, destroy, _, _}, S) -> {stop, normal, S};
handle_info({gtkgs, games_editor_window, destroy, _, _}, S) ->
    {noreply, close_editor(S)};
handle_info({gtkgs, games_log_window, destroy, _, _}, S) ->
    {noreply, close_log(S)};
handle_info({gtkgs, games_search, change, _, _}, S) ->
    cancel_timer(maps:get(search_timer, S)),
    Token = make_ref(), Timer = erlang:send_after(140, self(), {apply_search, Token}),
    {noreply, S#{search_timer := Timer, search_token := Token}};
handle_info({gtkgs, games_search, keypress, _, ['Return' | _]}, S) ->
    cancel_timer(maps:get(search_timer, S)),
    {noreply, render_library(S#{query := read_text(games_search), page := 0,
                               search_timer := undefined, search_token := undefined})};
handle_info({gtkgs, games_editor_sources, select, _, [Index | _]}, S) ->
    {noreply, select_source(Index, S)};
handle_info({gtkgs, _, click, {filter, Filter}, _}, S) ->
    {noreply, render_library(S#{filter := Filter, page := 0})};
handle_info({gtkgs, _, click, {select, Id}, _}, S) ->
    {noreply, render_library(S#{selected := Id, detail_key := undefined})};
handle_info({gtkgs, _, click, {play, Id}, _}, S) -> {noreply, play(Id, S)};
handle_info({gtkgs, _, click, {favorite, Id}, _}, S) ->
    {noreply, toggle_favorite(Id, S)};
handle_info({gtkgs, _, click, {backend, Backend}, _}, S) ->
    {noreply, select_backend(Backend, S)};
handle_info({gtkgs, Name, click, _, _}, S) -> {noreply, click(Name, S)};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) ->
    cancel_timer(maps:get(timer, S, undefined)),
    cancel_timer(maps:get(search_timer, S, undefined)),
    %% Snapshot requests are read-only. An explicit launch/save already sent
    %% to the service is allowed to finish even when the window closes.
    cancel_refresh(maps:get(refresh, S, undefined)),
    cleanup(), ok.
code_change(_, S, _) -> {ok, S}.

build() ->
    Window = w(window, games_window, gtkgs:server(),
        [{title, "ERM Games"}, {width, 1140}, {height, 840},
         {min_width, 560}, {min_height, 540}, {class, "erm_games games_main"},
         {wm_class, "erm_games"}, {wm_instance, "erm_games"}]),
    Root = w(frame, Window, [{orient, vertical}, {spacing, 12}, {margin, 22}, {expand, true}]),
    Header = row(Root, 10),
    Brand = column(Header, 2),
    label(Brand, games_brand, "ERM / PLAY", [{class, "games_eyebrow"}]),
    label(Brand, games_heading, "Your games. One place.", [{class, "games_heading"}]),
    New = button(Header, games_new, "＋ Add game", [{class, "games_secondary"}]),
    Scan = button(Header, games_rescan, "↻ Scan", [{tooltip, "Find installed games and launchers"}]),
    label(Root, games_summary, "Finding your library…", [{class, "games_muted"}]),
    Search = w(entry, games_search, Root, [{placeholder, "Search titles, genres and launchers…"},
        {change_events, true}, {hexpand, true}, {class, "games_search"}]),
    Toolbar = row(Root, 10),
    Filters = w(flow, Toolbar, [{spacing, 6}, {min_children, 1}, {max_children, 3},
                               {hexpand, true}, {vexpand, false}]),
    FilterRefs = maps:from_list([{F, button(Filters, Text,
        [{data, {filter, F}}, {class, "games_filter"}])}
        || {F, Text} <- [{all, "All games"}, {installed, "Installed"}, {favorites, "Favorites"}]]),
    Sort = button(Toolbar, games_sort, "Recent ↓", [{tooltip, "Switch between recent activity and title order"}]),
    Scroll = w(scrolled, games_scroll, Root, [{orient, vertical}, {spacing, 18},
        {expand, true}, {hscroll, never}, {vscroll, automatic}]),
    Hero = w(frame, games_hero, Scroll, [{orient, vertical}, {spacing, 8},
        {class, "games_hero accent_teal"}, {hexpand, true}, {map, false}]),
    label(Hero, games_hero_kicker, "SELECTED GAME", [{class, "games_eyebrow"}]),
    label(Hero, games_hero_title, "", [{class, "games_game_title"}, {wrap, true}]),
    label(Hero, games_hero_description, "", [{class, "games_description"}, {wrap, true}]),
    label(Hero, games_hero_status, "", [{class, "games_status"}, {wrap, true}]),
    Actions = w(flow, Hero, [{spacing, 8}, {min_children, 1}, {max_children, 5}, {hexpand, true}]),
    Play = button(Actions, games_play, "▶ Play", [{class, "games_primary"}]),
    Favorite = button(Actions, games_favorite, "☆ Favorite", []),
    Configure = button(Actions, games_configure, "Launch settings", []),
    Details = button(Actions, games_details, "Compatibility", []),
    Log = button(Actions, games_log, "Launch log", []),
    label(Hero, games_hero_notes, "", [{wrap, true}, {class, "games_muted"}, {map, false}]),
    label(Scroll, games_library_heading, "LIBRARY", [{class, "games_eyebrow"}]),
    Grid = w(flow, games_grid, Scroll, [{spacing, 12}, {homogeneous, true},
        {min_children, 1}, {max_children, 6}, {hexpand, true}, {valign, start}]),
    Empty = label(Scroll, games_empty,
        "No games match this view. Try another search or add a local game.",
        [{wrap, true}, {class, "games_empty"}, {map, false}]),
    Footer = row(Root, 10),
    label(Footer, games_page, "", [{class, "games_muted"}, {hexpand, true}]),
    Previous = button(Footer, games_previous, "← Previous", []),
    Next = button(Footer, games_next, "Next →", []),
    label(Root, games_notice, "Native games and your existing launchers, together.",
          [{wrap, true}, {class, "games_notice"}]),
    #{window => Window, search => Search, grid => Grid, scroll => Scroll,
      filters => FilterRefs, new => New, scan => Scan, sort => Sort,
      play => Play, favorite => Favorite, configure => Configure, details => Details,
      log => Log,
      previous => Previous, next => Next, empty => Empty}.

click(games_new, S) -> open_editor(new, S);
click(games_rescan, S) -> action(scan, fun erm_games:refresh/0, S);
click(games_sort, S) ->
    Sort = case maps:get(sort, S) of recent -> title; _ -> recent end,
    render_library(S#{sort := Sort, page := 0});
click(games_previous, S) -> render_library(S#{page := max(0, maps:get(page, S) - 1)});
click(games_next, S) -> render_library(S#{page := maps:get(page, S) + 1});
click(games_play, S) -> play(maps:get(selected, S), S);
click(games_favorite, S) -> toggle_favorite(maps:get(selected, S), S);
click(games_configure, S) -> open_editor(maps:get(selected, S), S);
click(games_details, S) ->
    render_detail(S#{detail_open := not maps:get(detail_open, S), detail_key := undefined});
click(games_log, S) ->
    Id = maps:get(selected, S), action({log, Id}, fun() -> erm_games:log(Id) end, S);
click(games_log_close, S) -> close_log(S);
click(games_editor_save, S) -> save_editor(S);
click(games_editor_cancel, S) -> close_editor(S);
click(games_editor_remove, S = #{editor := #{id := Id, custom := true}}) ->
    action(remove, fun() -> erm_games:remove(Id) end, S);
click(_, S) -> S.

start_refresh(S = #{refresh := undefined}) ->
    cancel_timer(maps:get(timer, S)),
    Owner = self(), Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        Result = try {ok, erm_games:snapshot()} catch C:R -> {error, {C, R}} end,
        Owner ! {games_snapshot, Ref, Result}
    end),
    S#{refresh := #{ref => Ref, pid => Pid, monitor => Mon}, timer := undefined};
start_refresh(S) -> S.
restart_refresh(S) ->
    cancel_refresh(maps:get(refresh, S)),
    start_refresh(S#{refresh := undefined}).
schedule_poll(S) ->
    cancel_timer(maps:get(timer, S)),
    S#{timer := erlang:send_after(?POLL_MS, self(), poll)}.
cancel_refresh(undefined) -> ok;
cancel_refresh(#{pid := Pid, monitor := Mon}) ->
    erlang:demonitor(Mon, [flush]), exit(Pid, kill), ok.
cancel_timer(undefined) -> ok;
cancel_timer(Timer) -> erlang:cancel_timer(Timer), ok.

action(_, _, S = #{action := A}) when A =/= undefined -> S;
action(Tag, Fun, S) ->
    Owner = self(), Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        Result = try Fun() catch C:R -> {error, {C, R}} end,
        Owner ! {games_action, Ref, Tag, Result}
    end),
    notice(progress_text(Tag)),
    gate(S#{action := #{ref => Ref, pid => Pid, monitor => Mon, tag => Tag}}).
action_result(Tag, {error, Why}, S) ->
    editor_notice(S, error_text(Why)), notice(error_text(Why)),
    case Tag of save -> enable_editor(S, true); _ -> S end;
action_result(save, _, S) -> notice("Launch settings saved."), close_editor(S);
action_result(remove, _, S) -> notice("Custom entry removed. Game files are unchanged."), close_editor(S);
action_result(scan, _, S) -> notice("Scanning your game folders and launcher libraries…"), S;
action_result({play, _}, _, S) ->
    notice("Launch requested. The game or its configured launcher will open."), S;
action_result({favorite, _}, _, S) -> notice("Favorites updated."), S;
action_result({log, Id}, Bytes, S) when is_binary(Bytes) -> open_log(Id, Bytes, S);
action_result(_, _, S) -> S.
progress_text(scan) -> "Scanning your libraries…";
progress_text(save) -> "Saving launch settings…";
progress_text(remove) -> "Removing custom entry…";
progress_text({log, _}) -> "Loading launch output…";
progress_text({play, _}) -> "Preparing your game…";
progress_text(_) -> "Updating your library…".

render(Snapshot, S) ->
    Games = maps:get(games, Snapshot, []),
    Selected0 = maps:get(selected, S),
    Selected = case find_game(Selected0, Games) of
        undefined -> initial_selection(Games);
        _ -> Selected0
    end,
    S1 = S#{games := Games, selected := Selected, snapshot := Snapshot},
    render_library(render_header(Snapshot, S1)).
render_header(Snapshot, S) ->
    Games = maps:get(games, S),
    Installed = length([G || G <- Games, maps:get(installed, G, false)]),
    Favorites = length([G || G <- Games, maps:get(favorite, G, false)]),
    Scanning = maps:get(scanning, Snapshot, false),
    Warnings = maps:get(warnings, Snapshot, []),
    HeaderKey = {length(Games), Installed, Favorites, Scanning, Warnings,
                 maps:get(last_error, Snapshot, undefined)},
    case HeaderKey =:= maps:get(header_key, S) of
        true -> S;
        false ->
            Summary = fmt("~B games  ·  ~B installed  ·  ~B favorites~ts",
                [length(Games), Installed, Favorites,
                 case Scanning of true -> "  ·  Scanning…"; false -> "" end]),
            text(games_summary, Summary),
            _ = gtkgs:config(games_rescan, {label, case Scanning of true -> "Scanning…"; false -> "↻ Scan" end}),
            case maps:get(last_error, Snapshot, undefined) of
                undefined -> case Warnings of
                    [] -> ok;
                    _ -> notice(fmt("Scan finished with ~B notice(s). Check game launch settings for unavailable paths.", [length(Warnings)]))
                end;
                Error -> notice(error_text(Error))
            end,
            S#{header_key := HeaderKey}
    end.

render_library(S) ->
    Games = visible_games(maps:get(games, S), maps:get(query, S), maps:get(filter, S), maps:get(sort, S)),
    Count = length(Games), LastPage = max(0, (Count - 1) div ?PAGE_SIZE),
    Page = min(LastPage, max(0, maps:get(page, S))),
    Visible = lists:sublist(lists:nthtail(min(Count, Page * ?PAGE_SIZE), Games), ?PAGE_SIZE),
    S0 = S#{page := Page},
    CardKey = [{maps:with([id, title, genre, accent, status, installed, favorite, launch], G),
                maps:get(id, G) =:= maps:get(selected, S)} || G <- Visible],
    S1 = case CardKey =:= maps:get(card_key, S) of
        true -> S0;
        false ->
            Existing = maps:get(cards, S),
            Cards = case [maps:get(id, C) || C <- Existing] =:= [maps:get(id, G) || G <- Visible] of
                true ->
                    %% Status/favorite updates retain the focused widget and
                    %% scroll position instead of replacing the whole grid.
                    [update_card(C, G, maps:get(id,G) =:= maps:get(selected,S)) ||
                        {C,G} <- lists:zip(Existing,Visible)];
                false ->
                    [destroy(maps:get(root,C)) || C <- Existing],
                    [card(maps:get(grid,maps:get(widgets,S)),G,
                          maps:get(id,G) =:= maps:get(selected,S)) || G <- Visible]
            end,
            S0#{cards := Cards, card_key := CardKey}
    end,
    _ = gtkgs:config(games_empty, {map, Count =:= 0}),
    text(games_page, case Count of
        0 -> "No matching games";
        _ -> fmt("~B–~B of ~B  ·  Page ~B / ~B", [Page * ?PAGE_SIZE + 1,
            min(Count, (Page + 1) * ?PAGE_SIZE), Count, Page + 1, LastPage + 1])
    end),
    _ = gtkgs:config(games_previous, {enable, Page > 0}),
    _ = gtkgs:config(games_next, {enable, Page < LastPage}),
    _ = gtkgs:config(games_sort, {label, case maps:get(sort, S) of title -> "Title A–Z"; recent -> "Recent ↓" end}),
    maps:foreach(fun(Filter, Ref) ->
        _ = gtkgs:config(Ref, {classes, case Filter =:= maps:get(filter, S) of
            true -> "games_filter selected"; false -> "games_filter" end})
    end, maps:get(filters, maps:get(widgets, S))),
    gate(render_detail(S1)).

card(Parent, G, Selected) ->
    Id = maps:get(id, G),
    Class = card_class(G, Selected),
    Root = w(frame, Parent, [{orient, vertical}, {spacing, 9}, {min_width, 214},
        {class, Class}, {hexpand, true}, {valign, fill}]),
    Cover = w(frame, Root, [{orient, vertical}, {spacing, 8}, {class, "games_cover"}, {hexpand, true}]),
    Monogram = label(Cover, monogram(maps:get(title, G, <<"GAME">>)), [{class, "games_monogram"}]),
    Genre = label(Cover, string:uppercase(to_bin(maps:get(genre, G, <<"GAME">>))), [{class, "games_genre"}, {wrap, true}]),
    Title = label(Root, maps:get(title, G), [{class, "games_card_title"}, {wrap, true}, {width_chars, 19}]),
    Status = label(Root, status_text(G), [{class, "games_card_status"}, {wrap, true}, {width_chars, 19}]),
    Controls = row(Root, 6),
    View = button(Controls, "Details", [{data, {select, Id}}, {hexpand, true}]),
    Play = button(Controls, "▶", [{data, {play, Id}}, {tooltip, "Play game"}, {class, "games_play_icon"}]),
    Favorite = button(Controls, case maps:get(favorite, G, false) of true -> "★"; false -> "☆" end,
        [{data, {favorite, Id}}, {tooltip, "Toggle favorite"}, {class, "games_star"}]),
    #{id => Id, root => Root, select => View, play => Play, favorite => Favorite,
      monogram => Monogram, genre => Genre, title => Title, status => Status}.

update_card(C, G, Selected) ->
    _ = gtkgs:config(maps:get(root,C), {classes,card_class(G,Selected)}),
    text(maps:get(monogram,C),monogram(maps:get(title,G))),
    text(maps:get(genre,C),string:uppercase(to_bin(maps:get(genre,G,<<"GAME">>)))),
    text(maps:get(title,C),maps:get(title,G)),
    text(maps:get(status,C),status_text(G)),
    _ = gtkgs:config(maps:get(favorite,C), {label,to_bin(case maps:get(favorite,G,false) of
        true -> "★"; false -> "☆" end)}),
    C.
card_class(G, Selected) ->
    "games_card " ++ accent(G) ++ case Selected of true -> " selected"; false -> "" end.

render_detail(S) ->
    Game = find_game(maps:get(selected, S), maps:get(games, S)),
    Key = {Game, maps:get(detail_open, S)},
    case Key =:= maps:get(detail_key, S) of
        true -> S;
        false ->
            _ = gtkgs:config(games_hero, {map, Game =/= undefined}),
            case Game of
                undefined -> ok;
                _ ->
                    _ = gtkgs:config(games_hero, {classes, "games_hero " ++ accent(Game)}),
                    text(games_hero_title, maps:get(title, Game)),
                    text(games_hero_description, maps:get(description, Game, "")),
                    text(games_hero_kicker, string:uppercase(to_bin(maps:get(genre, Game, "SELECTED GAME")))),
                    text(games_hero_status, detail_status(Game)),
                    _ = gtkgs:config(games_favorite, {label, case maps:get(favorite, Game, false) of
                        true -> "★ Favorited"; false -> "☆ Favorite" end}),
                    text(games_hero_notes, maps:get(notes, Game,
                        "Use your licensed installation and its required launcher. Compatibility can change with game updates.")),
                    _ = gtkgs:config(games_hero_notes, {map, maps:get(detail_open, S)}),
                    _ = gtkgs:config(games_details, {label, case maps:get(detail_open, S) of
                        true -> "Hide notes"; false -> "Compatibility" end})
            end,
            S#{detail_key := Key}
    end.

gate(S) ->
    Busy = maps:get(action, S) =/= undefined,
    G = find_game(maps:get(selected, S), maps:get(games, S)),
    _ = gtkgs:config(games_play, [{enable, not Busy andalso can_launch(G)},
        {label, play_label(G)}]),
    _ = gtkgs:config(games_favorite, {enable, not Busy andalso G =/= undefined}),
    _ = gtkgs:config(games_log, {enable, not Busy andalso G =/= undefined}),
    _ = gtkgs:config(games_new, {enable, not Busy}),
    _ = gtkgs:config(games_configure, {enable, not Busy andalso G =/= undefined}),
    Scanning = case maps:get(snapshot, S) of undefined -> true; Snap -> maps:get(scanning, Snap, false) end,
    _ = gtkgs:config(games_rescan, {enable, not Busy andalso not Scanning}),
    [begin
        CG = find_game(maps:get(id, C), maps:get(games, S)),
        _ = gtkgs:config(maps:get(play, C), {enable, not Busy andalso can_launch(CG)}),
        _ = gtkgs:config(maps:get(favorite, C), {enable, not Busy})
    end || C <- maps:get(cards, S)],
    enable_editor(S, not Busy).

visible_games(Games, Query, Filter, Sort) ->
    Words = string:lexemes(string:casefold(to_bin(Query)), " \t\r\n"),
    Filtered = [G || G <- Games, matches_filter(G, Filter), matches_query(G, Words)],
    lists:sort(fun(A, B) -> sort_key(A, Sort) < sort_key(B, Sort) end, Filtered).
matches_filter(G, installed) -> maps:get(installed, G, false);
matches_filter(G, favorites) -> maps:get(favorite, G, false);
matches_filter(_, _) -> true.
matches_query(G, Words) ->
    Text = string:casefold(join([maps:get(title, G, <<>>), maps:get(genre, G, <<>>),
        maps:get(id, G, <<>>), backend_title(game_backend(G))], " ")),
    lists:all(fun(W) -> binary:match(Text, W) =/= nomatch end, Words).
sort_key(G, title) -> {string:casefold(to_bin(maps:get(title, G))), maps:get(id, G)};
sort_key(G, _) -> {-last_played(G), string:casefold(to_bin(maps:get(title, G))), maps:get(id, G)}.
last_played(G) -> case maps:get(last_played, G, 0) of N when is_integer(N) -> N; _ -> 0 end.
first_id([]) -> undefined;
first_id([G | _]) -> maps:get(id, G).
initial_selection(Games) ->
    case [G || G <- Games, last_played(G) > 0] of
        [] -> case find_game(<<"beamng">>, Games) of
            undefined -> first_id(visible_games(Games, <<>>, all, recent));
            _ -> <<"beamng">>
        end;
        Recent -> first_id(visible_games(Recent, <<>>, all, recent))
    end.
find_game(Id, Games) -> case [G || G <- Games, maps:get(id, G) =:= Id] of [G | _] -> G; [] -> undefined end.
play(Id, S) ->
    case can_launch(find_game(Id, maps:get(games, S))) of
        true -> action({play, Id}, fun() -> erm_games:launch(Id) end, S);
        false -> notice("Open Launch settings to select an installed game or launcher."), S
    end.
toggle_favorite(Id, S) ->
    case find_game(Id, maps:get(games, S)) of
        undefined -> S;
        G -> action({favorite, Id}, fun() -> erm_games:favorite(Id, not maps:get(favorite, G, false)) end, S)
    end.
can_launch(undefined) -> false;
can_launch(G) ->
    is_map(maps:get(launch, G, undefined)) andalso
        not lists:member(maps:get(status, G, needs_setup), [needs_setup, running, launching]).
play_label(undefined) -> "▶ Play";
play_label(#{status := running}) -> "● Running";
play_label(#{status := launching}) -> "Launching…";
play_label(#{status := needs_setup}) -> "Setup needed";
play_label(_) -> "▶ Play".
status_text(G) ->
    Status = case maps:get(status, G, needs_setup) of
        ready -> "Ready";
        running -> "Running";
        launching -> "Launching";
        dispatched -> "Launch requested";
        error -> "Launch failed";
        _ -> "Setup needed"
    end,
    join([Status, backend_title(game_backend(G))], " · ").
detail_status(G) ->
    case maps:get(status, G, needs_setup) of
        needs_setup -> join([status_text(G), reason_text(maps:get(availability_reason, G, undefined))], "  ·  ");
        error -> join([status_text(G), "Check launch settings and try again."], "  ·  ");
        _ -> status_text(G)
    end.
game_backend(G) -> case maps:get(launch, G, undefined) of #{backend := B} -> B; _ -> undefined end.
backend_title(native) -> "Native";
backend_title(steam) -> "Steam";
backend_title(heroic) -> "Heroic";
backend_title(legendary) -> "Legendary";
backend_title(lutris) -> "Lutris";
backend_title(umu) -> "UMU / Proton";
backend_title(wine) -> "Wine";
backend_title(_) -> "Choose launch method".
reason_text(undefined) -> "Choose a launch method in settings.";
reason_text(Reason) -> error_text(Reason).
accent(G) ->
    case erlang:phash2(maps:get(accent, G, maps:get(id, G)), 6) of
        0 -> "accent_teal"; 1 -> "accent_lime"; 2 -> "accent_blue";
        3 -> "accent_amber"; 4 -> "accent_violet"; 5 -> "accent_rose"
    end.
monogram(Title) ->
    Words = string:lexemes(unicode:characters_to_list(Title), " .:-"),
    Characters = case Words of
        [Word] -> lists:sublist(Word, 3);
        _ -> lists:sublist([hd(W) || W <- Words, W =/= []], 3)
    end,
    string:uppercase(to_bin(Characters)).

%% Launch editor is a separate, scrolling native window. Polling never writes
%% its inputs; changing library state therefore cannot erase a user's draft.
open_editor(_, S = #{action := A}) when A =/= undefined -> S;
open_editor(undefined, S) -> S;
open_editor(Target, S) ->
    S0 = close_editor(S),
    Game = case Target of new -> #{}; _ -> find_game(Target, maps:get(games, S)) end,
    case Game of
        undefined -> S0;
        _ ->
            Id = maps:get(id, Game, to_bin("custom-" ++ integer_to_list(erlang:system_time(microsecond)))),
            Custom = Target =:= new orelse maps:get(custom, Game, false),
            Launch = case maps:get(launch, Game, undefined) of
                M when is_map(M) -> M;
                _ -> case maps:get(steam_appid, Game, undefined) of
                    undefined -> #{backend => native};
                    AppId -> #{backend => steam, app_id => AppId}
                end
            end,
            Window = w(window, games_editor_window, gtkgs:server(),
                [{title, "ERM Games · Launch settings"}, {width, 720}, {height, 820},
                 {min_width, 520}, {min_height, 460}, {class, "erm_games games_editor"},
                 {transient_for_class, "games_main"}, {wm_class, "erm_games_settings"}]),
            Root = w(frame, Window, [{orient, vertical}, {spacing, 12}, {margin, 20}, {expand, true}]),
            label(Root, "LAUNCH SETTINGS", [{class, "games_eyebrow"}]),
            label(Root, case Target of new -> "Add your game"; _ -> maps:get(title, Game) end,
                [{class, "games_heading"}, {wrap, true}]),
            Form = w(scrolled, Root, [{orient, vertical}, {spacing, 12}, {expand, true}]),
            Title = field(Form, games_editor_title, "Game title", maps:get(title, Game, <<>>), "My game"),
            _ = gtkgs:config(maps:get(row, Title), {map, Custom}),
            Sources = lists:sublist(maps:get(installs, Game, []), 16),
            SourceRow = column(Form, 6),
            label(SourceRow, "Detected installations", [{class, "games_field_label"}]),
            SourceList = w(listbox, games_editor_sources, SourceRow,
                [{items, [source_title(L) || L <- Sources]}, {min_height, 82}, {hexpand, true}]),
            _ = gtkgs:config(SourceRow, {map, Sources =/= []}),
            MethodRow = column(Form, 7),
            label(MethodRow, "Launch with", [{class, "games_field_label"}]),
            MethodFlow = w(flow, MethodRow, [{spacing, 6}, {min_children, 1}, {max_children, 4}, {hexpand, true}]),
            Methods = maps:from_list([{B, button(MethodFlow, backend_title(B),
                [{data, {backend, B}}, {class, "games_filter"}])} || B <- backends()]),
            label(Form, games_editor_hint, "", [{wrap, true}, {class, "games_muted"}]),
            Exe = field(Form, games_editor_executable, "Game executable", "", "/home/you/Games/MyGame/game"),
            App = field(Form, games_editor_app_id, "Game / application ID", "", "Store game ID or local Lutris ID"),
            Store = field(Form, games_editor_store, "Heroic store", "legendary", "legendary, gog, nile or sideload"),
            Cwd = field(Form, games_editor_cwd, "Working directory", "", "/home/you/Games/MyGame"),
            Prefix = field(Form, games_editor_prefix, "Wine prefix", "", "/home/you/.local/share/erm/games/prefixes/my-game"),
            Proton = field(Form, games_editor_proton, "Proton build", "GE-Proton", "GE-Proton or an absolute Proton directory"),
            Runner = field(Form, games_editor_runner, "Runner executable (optional)", "", "Leave blank for automatic detection"),
            Flatpak = field(Form, games_editor_flatpak_id, "Flatpak application (optional)", "", "Leave blank for a system installation"),
            GameId = field(Form, games_editor_game_id, "UMU database ID (optional)", "", "Use a known UMU ID or leave blank"),
            Arguments = editor_field(Form, games_editor_arguments, "Arguments · JSON list of strings", "[]", 72),
            Environment = editor_field(Form, games_editor_environment, "Environment · JSON object", "{}", 72),
            label(Form, "Paths and arguments are passed directly. Put one argument in each JSON string; shell expressions are not expanded.",
                [{wrap, true}, {class, "games_muted"}]),
            label(Root, games_editor_notice, "Save creates a launch profile. Use Play when you are ready.",
                [{wrap, true}, {class, "games_notice"}]),
            Footer = row(Root, 8),
            Save = button(Footer, games_editor_save, "Save settings", [{class, "games_primary"}]),
            Cancel = button(Footer, games_editor_cancel, "Cancel", []),
            Remove = button(Footer, games_editor_remove, "Remove entry", [{class, "games_danger"}]),
            _ = gtkgs:config(Remove, {map, Custom andalso Target =/= new}),
            Fields = #{title => Title, executable => Exe, app_id => App, store => Store,
                cwd => Cwd, prefix => Prefix, proton => Proton, runner => Runner, flatpak_id => Flatpak, game_id => GameId,
                args => Arguments, env => Environment},
            Editor = #{window => Window, id => Id, new => Target =:= new, custom => Custom,
                backend => maps:get(backend, Launch, native), fields => Fields, methods => Methods,
                steam_appid => maps:get(steam_appid, Game, undefined),
                sources => Sources, source_list => SourceList, save => Save, cancel => Cancel, remove => Remove},
            S1 = populate_editor(Launch, S0#{editor := Editor}),
            ok = gtkgs:config(Window, {map, true}),
            S1
    end.

populate_editor(Launch, S = #{editor := E}) ->
    Fields = maps:get(fields, E),
    [set_input(maps:get(Key, Fields), maps:get(Key, Launch, Default)) ||
        {Key, Default} <- [{executable, ""}, {app_id, ""}, {store, legendary}, {cwd, ""},
                          {prefix, ""}, {proton, "GE-Proton"}, {runner, ""}, {flatpak_id, ""}, {game_id, ""}]],
    Args = maps:get(args, Launch, []),
    set_input(maps:get(args, Fields), jsx:encode([to_bin(A) || A <- Args])),
    Env = maps:get(env, Launch, []),
    EnvMap = case Env of M when is_map(M) -> M; L when is_list(L) -> maps:from_list(L); _ -> #{} end,
    set_input(maps:get(env, Fields), jsx:encode(maps:from_list([{to_bin(K), to_bin(V)} || {K, V} <- maps:to_list(EnvMap)]))),
    Backend = maps:get(backend, Launch, native),
    %% A source change replaces a complete adapter configuration. A manual
    %% backend switch below deliberately clears the previous adapter paths.
    select_backend(Backend, S#{editor := E#{backend := Backend}}).

select_backend(Backend, S = #{editor := E}) when is_map(E) ->
    case lists:member(Backend, backends()) of
        false -> S;
        true ->
            Fields = maps:get(fields, E),
            case Backend =/= maps:get(backend, E) of
                true ->
                    set_input(maps:get(runner, Fields), ""),
                    set_input(maps:get(flatpak_id, Fields), ""),
                    set_input(maps:get(app_id, Fields), case Backend of
                        steam -> maps:get(steam_appid, E, <<>>);
                        _ -> <<>>
                    end);
                false -> ok
            end,
            Direct = lists:member(Backend, [native, wine, umu]),
            Wrapped = lists:member(Backend, [wine, umu]),
            [gtkgs:config(maps:get(row, maps:get(K, Fields)), {map, Visible}) ||
                {K, Visible} <- [{executable, Direct}, {app_id, not Direct}, {store, Backend =:= heroic},
                    {cwd, Direct}, {prefix, Wrapped}, {proton, Backend =:= umu}, {game_id, Backend =:= umu},
                    {flatpak_id, lists:member(Backend, [steam, heroic, lutris])}]],
            SupportsArgs = not lists:member(Backend, [heroic, lutris]),
            _ = gtkgs:config(maps:get(row, maps:get(args, Fields)), {map, SupportsArgs}),
            maps:foreach(fun(B, Ref) ->
                _ = gtkgs:config(Ref, {classes, case B =:= Backend of
                    true -> "games_filter selected"; false -> "games_filter" end})
            end, maps:get(methods, E)),
            text(games_editor_hint, backend_hint(Backend)),
            S#{editor := E#{backend := Backend}}
    end;
select_backend(_, S) -> S.

select_source(Index, S = #{editor := E}) when is_map(E), is_integer(Index), Index >= 0 ->
    Sources = maps:get(sources, E),
    case Index < length(Sources) of
        true -> populate_editor(lists:nth(Index + 1, Sources), S);
        false -> S
    end;
select_source(_, S) -> S.

save_editor(S = #{editor := E, action := undefined}) when is_map(E) ->
    Fields = maps:get(fields, E), Backend = maps:get(backend, E),
    case form_launch(Backend, Fields) of
        {ok, Launch} ->
            Id = maps:get(id, E), Title = input(maps:get(title, Fields)),
            case maps:get(custom, E) andalso Title =:= <<>> of
                true -> editor_notice(S, "Enter a game title."), S;
                false ->
                    Fun = case maps:get(custom, E) of
                        true -> fun() -> erm_games:save_game(#{id => Id, title => Title, launch => Launch}) end;
                        false -> fun() -> erm_games:configure(Id, Launch) end
                    end,
                    action(save, Fun, S)
            end;
        {error, Why} -> editor_notice(S, Why), S
    end;
save_editor(S) -> S.

form_launch(Backend, Fields) ->
    try
        Args = case lists:member(Backend, [heroic, lutris]) of
            true -> [];
            false -> case parse_arguments(input(maps:get(args, Fields))) of
                {ok, A} -> A; {error, E0} -> throw(E0) end
        end,
        Env = case parse_environment(input(maps:get(env, Fields))) of
            {ok, E} -> E; {error, E1} -> throw(E1) end,
        Base = #{backend => Backend, args => Args, env => Env},
        Keys = case Backend of
            native -> [executable, cwd, runner];
            wine -> [executable, cwd, prefix, runner];
            umu -> [executable, cwd, prefix, proton, runner, game_id];
            heroic -> [app_id, runner, flatpak_id];
            legendary -> [app_id, runner];
            _ -> [app_id, runner, flatpak_id]
        end,
        Launch = lists:foldl(fun(K, M) ->
            case input(maps:get(K, Fields)) of <<>> -> M; V -> M#{K => unicode:characters_to_list(V)} end
        end, Base, Keys),
        case Backend of
            heroic ->
                Store = case string:lowercase(input(maps:get(store, Fields))) of
                    <<"legendary">> -> legendary; <<"gog">> -> gog;
                    <<"nile">> -> nile; <<"sideload">> -> sideload;
                    _ -> throw("Heroic store must be legendary, gog, nile or sideload.")
                end,
                {ok, Launch#{store => Store}};
            _ -> {ok, Launch}
        end
    catch throw:Message -> {error, Message}; _:_ -> {error, "Check the launch fields and JSON syntax."} end.

parse_arguments(Text) ->
    try
        true = byte_size(Text) =< 32768,
        Args = jsx:decode(case string:trim(Text) of <<>> -> <<"[]">>; T -> T end, [return_maps]),
        true = is_list(Args) andalso length(Args) =< 128,
        true = lists:all(fun(A) -> is_binary(A) andalso byte_size(A) =< 4096 andalso binary:match(A, <<0>>) =:= nomatch end, Args),
        {ok, [unicode:characters_to_list(A) || A <- Args]}
    catch _:_ -> {error, "Arguments must be a JSON list of up to 128 strings, for example [\"-nosteam\"]."} end.
parse_environment(Text) ->
    try
        true = byte_size(Text) =< 32768,
        Env = jsx:decode(case string:trim(Text) of <<>> -> <<"{}">>; T -> T end, [return_maps]),
        true = is_map(Env) andalso map_size(Env) =< 64,
        Pairs = maps:to_list(Env),
        true = lists:all(fun({K, V}) ->
            is_binary(K) andalso byte_size(K) > 0 andalso byte_size(K) =< 128 andalso
            re:run(K, <<"^[A-Za-z_][A-Za-z0-9_]*$">>, [{capture, none}]) =:= match andalso
            is_binary(V) andalso byte_size(V) =< 4096 andalso binary:match(V, <<0>>) =:= nomatch
        end, Pairs),
        {ok, [{unicode:characters_to_list(K), unicode:characters_to_list(V)} || {K, V} <- Pairs]}
    catch _:_ -> {error, "Environment must be a JSON object with string values, for example {\"MANGOHUD\":\"1\"}."} end.

backends() -> [native, steam, heroic, legendary, lutris, umu, wine].
backend_hint(native) -> "Run a native executable or local script directly from its working directory.";
backend_hint(steam) -> "Steam opens this application ID. The Steam client and your game licence are still required.";
backend_hint(heroic) -> "Heroic opens the selected store game. Set compatibility tools and game arguments in Heroic.";
backend_hint(legendary) -> "Legendary launches an authenticated Epic installation using its AppName.";
backend_hint(lutris) -> "Lutris opens its local numeric game ID. Set runners and game arguments in Lutris.";
backend_hint(umu) -> "Run a Windows executable through UMU and Proton in its own prefix. The first launch may download a runtime.";
backend_hint(wine) -> "Run a Windows executable with Wine in a dedicated prefix.".
source_title(L) when is_map(L) ->
    Detail = maps:get(cwd, L, maps:get(executable, L, maps:get(app_id, L, ""))),
    join([backend_title(maps:get(backend, L, undefined)), Detail], " · ");
source_title(_) -> "Unavailable installation".
close_editor(S = #{editor := undefined}) -> S;
close_editor(S = #{editor := E}) -> destroy(maps:get(window, E)), S#{editor := undefined}.
enable_editor(S = #{editor := undefined}, _) -> S;
enable_editor(S = #{editor := E}, Enabled) ->
    _ = gtkgs:config(maps:get(window, E), {enable, Enabled}), S.
editor_notice(#{editor := E}, Message) when is_map(E) -> text(games_editor_notice, Message);
editor_notice(_, _) -> ok.
editor_public(undefined) -> undefined;
editor_public(E) -> maps:with([window, id, new, custom, backend, fields, methods, source_list, save, cancel, remove], E).

open_log(Id, Bytes, S) ->
    S0 = close_log(S),
    Game = find_game(Id, maps:get(games, S)),
    Title = case Game of undefined -> "Game"; _ -> maps:get(title, Game) end,
    Window = w(window, games_log_window, gtkgs:server(),
        [{title, "ERM Games · Launch log"}, {width, 820}, {height, 560},
         {min_width, 500}, {min_height, 360}, {class, "erm_games"},
         {transient_for_class, "games_main"}, {wm_class, "erm_games_log"}]),
    Root = w(frame, Window, [{orient, vertical}, {spacing, 12}, {margin, 18}, {expand, true}]),
    label(Root, Title, [{class, "games_heading"}, {wrap, true}]),
    label(Root, "Output from the most recent completed launch process.", [{class, "games_muted"}, {wrap, true}]),
    Scroll = w(scrolled, Root, [{expand, true}, {class, "games_json"}]),
    Content = case Bytes of <<>> -> "No completed launch output is available yet."; _ -> log_text(Bytes) end,
    w(editor, Scroll, [{text, Content}, {editable, false}, {wrap, true}, {hexpand, true}]),
    button(Root, games_log_close, "Close log", [{align, start}]),
    ok = gtkgs:config(Window, {map, true}),
    notice("Launch log opened."), S0#{log_window := Window}.
close_log(S = #{log_window := undefined}) -> S;
close_log(S = #{log_window := W}) -> destroy(W), S#{log_window := undefined}.
log_text(Bytes) ->
    Text = case unicode:characters_to_binary(Bytes) of
        Encoded when is_binary(Encoded) -> Encoded;
        _ -> unicode:characters_to_binary(Bytes, latin1, utf8)
    end,
    binary:replace(Text, <<0>>, <<239,191,189>>, [global]).

field(Parent, Name, Label, Value, Placeholder) ->
    Row = column(Parent, 5), label(Row, Label, [{class, "games_field_label"}]),
    Entry = w(entry, Name, Row, [{text, scalar(Value)}, {placeholder, Placeholder}, {hexpand, true}, {width_chars, 18}]),
    #{row => Row, entry => Entry}.
editor_field(Parent, Name, Label, Value, Height) ->
    Row = column(Parent, 5), label(Row, Label, [{class, "games_field_label"}]),
    Scroll = w(scrolled, Row, [{min_height, Height}, {hexpand, true}, {class, "games_json"}]),
    Entry = w(editor, Name, Scroll, [{text, Value}, {editable, true}, {wrap, true}, {hexpand, true}]),
    #{row => Row, entry => Entry}.
set_input(#{entry := Ref}, Value) -> gtkgs:config(Ref, {text, scalar(Value)}).
input(#{entry := Ref}) -> string:trim(read_text(Ref)).
scalar(undefined) -> <<>>;
scalar(A) when is_atom(A) -> atom_to_binary(A, utf8);
scalar(I) when is_integer(I) -> integer_to_binary(I);
scalar(S) -> to_bin(S).

w(Type, Parent, Options) -> created(gtkgs:create(Type, Parent, Options)).
w(Type, Name, Parent, Options) -> created(gtkgs:create(Type, Name, Parent, Options)).
created({error, Why}) -> error(Why);
created(Ref) -> Ref.
row(Parent, Spacing) -> w(frame, Parent, [{orient, horizontal}, {spacing, Spacing}, {hexpand, true}]).
column(Parent, Spacing) -> w(frame, Parent, [{orient, vertical}, {spacing, Spacing}, {hexpand, true}]).
label(P, Text, Options) -> w(label, P, [{label, to_bin(Text)}, {align, start}, {hexpand, true} | Options]).
label(P, Name, Text, Options) -> w(label, Name, P, [{label, to_bin(Text)}, {align, start}, {hexpand, true} | Options]).
button(P, Text, Options) -> w(button, P, [{label, to_bin(Text)} | Options]).
button(P, Name, Text, Options) -> w(button, Name, P, [{label, to_bin(Text)} | Options]).
text(Name, Text) -> gtkgs:config(Name, {label, to_bin(Text)}).
read_text(Ref) -> case gtkgs:read(Ref, text) of
    {ok, V} -> to_bin(V); V when is_binary(V); is_list(V) -> to_bin(V); _ -> <<>>
end.
notice(Message) -> text(games_notice, Message).
destroy(Ref) -> try gtkgs:destroy(Ref) catch _:_ -> ok end.
cleanup() ->
    destroy(games_log_window), destroy(games_editor_window), destroy(games_window),
    try gtkgs:remove_stylesheet(erm_games_style) catch _:_ -> ok end, ok.
error_text({error, Why}) -> error_text(Why);
error_text(B) when is_binary(B) -> B;
error_text(L) when is_list(L) -> to_bin(L);
error_text(executable_not_found) -> "Choose an existing game executable.";
error_text(runner_not_found) -> "Install or select the required launcher executable.";
error_text({missing_runner, Backend}) -> fmt("Install ~ts or choose its executable in Launch settings.", [backend_title(Backend)]);
error_text({missing_game_file, Path}) -> fmt("Game file not found: ~ts", [Path]);
error_text({missing_executable, Path}) -> fmt("Executable is missing or is not executable: ~ts", [Path]);
error_text({missing_directory, Path}) -> fmt("Directory not found: ~ts", [Path]);
error_text({missing_setting, executable}) -> "Select the game's executable in Launch settings.";
error_text({missing_setting, app_id}) -> "Enter this game's store or launcher ID in Launch settings.";
error_text({missing_setting, Key}) -> fmt("Set ~p in Launch settings.", [Key]);
error_text(not_configured) -> "Choose a launch method in settings.";
error_text(game_running) -> "This game already has a tracked running process.";
error_text(already_launching_or_running) -> "This game is already launching or running.";
error_text(game_is_running) -> "Close the running game before changing its launch settings.";
error_text(Why) ->
    to_bin(io_lib:format("~0P", [Why, 7])).
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L);
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(I) when is_integer(I) -> integer_to_binary(I);
to_bin(_) -> <<>>.
fmt(Format, Args) -> unicode:characters_to_binary(io_lib:format(Format, Args)).
join(Parts, Sep) -> unicode:characters_to_binary(lists:join(Sep, [scalar(P) || P <- Parts])).

css() -> <<
".erm_games { background: #0b111b; color: #edf4ff; }\n"
".erm_games label { color: #edf4ff; }\n"
".erm_games .games_eyebrow { font-size: 10px; font-weight: 800; letter-spacing: 2px; color: #85dcd0; }\n"
".erm_games .games_heading { font-size: 25px; font-weight: 800; letter-spacing: -0.4px; }\n"
".erm_games .games_muted { color: #91a4bb; font-size: 12px; }\n"
".erm_games .games_notice { color: #9eafc4; font-size: 11px; padding: 2px 0; }\n"
".erm_games button { background: #172333; background-image: none; border: 1px solid #2b3b50; color: #dbe7f7; border-radius: 9px; padding: 9px 13px; box-shadow: none; transition: 150ms ease; }\n"
".erm_games button label { color: #dbe7f7; font-size: 12px; font-weight: 600; }\n"
".erm_games button:hover { background: #22354b; border-color: #50677e; }\n"
".erm_games button:active { background: #2b435c; }\n"
".erm_games button:focus-visible { outline: 2px solid #67ded1; outline-offset: 2px; }\n"
".erm_games button:disabled { background: #111c29; border-color: #1e2b3c; }\n"
".erm_games button:disabled label { color: #61758c; }\n"
".erm_games button.games_primary { background: #bdf268; border-color: #bdf268; padding: 10px 23px; }\n"
".erm_games button.games_primary label { color: #16210c; font-weight: 800; }\n"
".erm_games button.games_primary:hover { background: #d3ff87; }\n"
".erm_games button.games_primary:disabled { background: #273827; border-color: #3d5136; }\n"
".erm_games button.games_primary:disabled label { color: #9aad8f; }\n"
".erm_games button.games_filter { border-radius: 18px; padding: 7px 14px; background: #111b29; }\n"
".erm_games button.games_filter.selected { background: #233f3d; border-color: #68c7b9; }\n"
".erm_games button.games_filter.selected label { color: #a2f3db; }\n"
".erm_games button.games_danger label { color: #ef9ca5; }\n"
".erm_games entry { min-height: 33px; background: #121e2d; color: #edf4ff; border: 1px solid #2a3c52; border-radius: 8px; caret-color: #a1ecdb; padding: 4px 11px; }\n"
".erm_games entry:focus { border-color: #66cdbd; box-shadow: 0 0 0 1px #4d9a90; }\n"
".erm_games entry.games_search { min-height: 38px; font-size: 14px; background: #111d2b; }\n"
".erm_games .games_hero { padding: 19px 22px; border: 1px solid #30465c; border-radius: 16px; background: linear-gradient(110deg, #193441, #152133 70%); }\n"
".erm_games .games_game_title { font-size: 29px; font-weight: 800; letter-spacing: -0.5px; }\n"
".erm_games .games_description { font-size: 13px; color: #b8cbdc; }\n"
".erm_games .games_status { font-size: 11px; color: #a5d7c8; }\n"
".erm_games .games_card { background: #131e2d; border: 1px solid #26374b; border-radius: 13px; padding: 12px; }\n"
".erm_games .games_card.selected { border-color: #76d7c4; box-shadow: 0 0 0 1px #365b58; }\n"
".erm_games .games_cover { min-height: 91px; padding: 14px; border-radius: 8px; background: linear-gradient(135deg, #254854, #192c43); }\n"
".erm_games .games_monogram { font-size: 39px; font-weight: 900; letter-spacing: -1px; color: #a4f2df; }\n"
".erm_games .games_genre { font-size: 9px; font-weight: 800; letter-spacing: 1.6px; color: #c7dfeb; }\n"
".erm_games .games_card_title { font-size: 15px; font-weight: 800; min-height: 40px; }\n"
".erm_games .games_card_status { font-size: 10px; color: #9caec4; min-height: 16px; }\n"
".erm_games .games_card button { padding: 7px 9px; }\n"
".erm_games button.games_play_icon label { color: #a6e68a; }\n"
".erm_games button.games_star label { color: #f2d17c; font-size: 16px; }\n"
".erm_games .accent_lime .games_cover { background: linear-gradient(135deg, #3b4930, #1c2c36); }\n"
".erm_games .accent_lime .games_monogram { color: #cdf484; }\n"
".erm_games .accent_blue .games_cover { background: linear-gradient(135deg, #263f63, #202d42); }\n"
".erm_games .accent_blue .games_monogram { color: #92c7ff; }\n"
".erm_games .accent_amber .games_cover { background: linear-gradient(135deg, #59412a, #2c2b38); }\n"
".erm_games .accent_amber .games_monogram { color: #f8d18c; }\n"
".erm_games .accent_violet .games_cover { background: linear-gradient(135deg, #42385d, #252940); }\n"
".erm_games .accent_violet .games_monogram { color: #d0afff; }\n"
".erm_games .accent_rose .games_cover { background: linear-gradient(135deg, #563343, #282c40); }\n"
".erm_games .accent_rose .games_monogram { color: #f2afc6; }\n"
".erm_games flowboxchild { padding: 0; background: transparent; border: none; }\n"
".erm_games .games_empty { padding: 28px 18px; color: #9daec2; font-size: 15px; }\n"
".erm_games .games_field_label { font-size: 11px; font-weight: 700; color: #bdd0e3; }\n"
".erm_games list, .erm_games textview, .erm_games textview text { background: #121e2d; color: #dce8f5; }\n"
".erm_games list { border: 1px solid #293a50; border-radius: 8px; }\n"
".erm_games row:selected { background: #29474b; }\n"
".erm_games .games_json { border: 1px solid #2a3c52; border-radius: 8px; padding: 8px; font-family: monospace; }\n"
>>.
