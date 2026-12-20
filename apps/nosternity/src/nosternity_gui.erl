%% Optional local sample feed. Loading Nosternity or generating sample rows
%% must work on a server where the ERM desktop is not installed.
-module(nosternity_gui).
-behaviour(gen_server).

-export([start/1, show/0, close/0, fetch_notes/1, create_list/1, render_list_item/2]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2, terminate/2, code_change/3]).

-record(note, {id, content, author, timestamp}).
-record(state, {gs, window, monitor, page, offset = 0}).
-define(PAGE_SIZE, 20).

start(Config) ->
    case code:ensure_loaded(erm_gtk_session) of
        {module, Session} ->
            case Session:ensure_ready() of
                ok -> gen_server:start_link({local, ?MODULE}, ?MODULE, Config, []);
                {error, _} = Error -> Error
            end;
        {error, _} -> {error, gtk_unavailable}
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

init(_Config) ->
    {module, GS} = code:ensure_loaded(gtkgs),
    Server = GS:server(),
    Width = case os:getenv("ERM_LAYOUT_PROFILE") of "pinephone" -> 360; _ -> 600 end,
    Tree = [{window, nosternity_window, [{title, "Nosternity"}, {width, Width}, {height, 600},
             {min_width, -1}, {min_height, -1},
             {chat_shortcuts, true}, {wm_class, "nosternity"}], [
        {frame, feed_root, [{orient, vertical}, {expand, true}, {spacing, 8}, {margin, 10}], [
            {label, feed_status, [{label, "Sample feed. Reactions stay local."}, {wrap, true}]},
            {scrolled, feed_scroll, [{expand, true}, {vscroll, automatic}, {hscroll, never}]},
            {frame, feed_controls, [{orient, horizontal}, {spacing, 6}], [
                {button, previous_page, [{label, "Previous"}, {enable, false}, {hexpand, true}]},
                {button, next_page, [{label, "Next"}, {hexpand, true}]},
                {button, compose, [{label, "Compose"}, {hexpand, true}]}
            ]}
        ]}
    ]}],
    {ok, [Window]} = GS:create_tree(Server, Tree),
    {Page, 0} = create_list({feed_scroll, []}),
    ok = GS:config(Window, {show, true}),
    {ok, #state{gs = GS, window = Window, page = Page, monitor = monitor(process, Server)}}.

%% Keep the original sample data API independent of GTK and relay state.
fetch_notes(Offset) when is_integer(Offset), Offset >= 0 ->
    [#note{id = Offset + N, content = "Note " ++ integer_to_list(Offset + N),
           author = "Author" ++ integer_to_list(N),
           timestamp = lists:flatten(io_lib:format("2024-12-28 10:~2..0B", [N]))}
     || N <- lists:seq(1, ?PAGE_SIZE)].

create_list({Parent, []}) -> create_list({Parent, fetch_notes(0)});
create_list({Parent, [#note{id = Id} | _] = Notes}) ->
    {module, GS} = code:ensure_loaded(gtkgs),
    {ok, [Page]} = GS:create_tree(Parent, [
        {frame, [{orient, vertical}, {spacing, 12}, {hexpand, true}],
            [item(Note) || Note <- Notes]}
    ]),
    {Page, Id - 1}.

render_list_item(Parent, Note) ->
    {module, GS} = code:ensure_loaded(gtkgs),
    {ok, [Ref]} = GS:create_tree(Parent, [item(Note)]),
    Ref.

item(#note{id = Id, content = Content, author = Author, timestamp = Timestamp}) ->
    Heading = unicode:characters_to_binary(io_lib:format("#~B  ~ts  ~ts", [Id, Author, Timestamp])),
    {frame, [{orient, vertical}, {spacing, 4}], [
        {label, [{label, Heading}, {wrap, true}]},
        {label, [{label, Content}, {wrap, true}]},
        {frame, [{orient, horizontal}, {spacing, 6}], [
            {button, [{label, "React locally"}, {data, react}]},
            {button, [{label, "Copy text"}, {data, {copy, Content}}]}
        ]}
    ]}.

handle_call(show, _, #state{gs = GS, window = Window} = S) ->
    {reply, GS:config(Window, [{show, true}, {focus, true}]), S};
handle_call(shutdown, _, S) -> {stop, normal, ok, S};
handle_call(_, _, S) -> {reply, {error, unsupported_request}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, next_page, click, _, _}, S) ->
    page(S#state.offset + ?PAGE_SIZE, S);
handle_info({gtkgs, previous_page, click, _, _}, S) ->
    page(max(0, S#state.offset - ?PAGE_SIZE), S);
handle_info({gtkgs, Button, click, react, _}, #state{gs = GS} = S) ->
    _ = GS:config(Button, [{label, "Liked locally"}, {enable, false}]),
    {noreply, S};
handle_info({gtkgs, _, click, {copy, Text}, _}, #state{gs = GS, window = Window} = S) ->
    _ = GS:config(Window, {clipboard_text, unicode:characters_to_binary(Text)}),
    {noreply, S};
handle_info({gtkgs, compose, click, _, _}, #state{gs = GS} = S) ->
    %% Open the local preview composer without signing or publishing anything.
    Result = case code:ensure_loaded(erm_nostr_client) of
        {module, Composer} -> Composer:show();
        {error, _} = Error -> Error
    end,
    case Result of
        {error, _} -> GS:config(feed_status, {label, "ERM composer unavailable."});
        _ -> ok
    end,
    {noreply, S};
handle_info({gtkgs, nosternity_window, keypress, _, [escape | _]}, S) ->
    {stop, normal, S};
handle_info({gtkgs, nosternity_window, Event, _, _}, S) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, S};
handle_info({'DOWN', Ref, process, _, _}, #state{monitor = Ref} = S) ->
    {stop, normal, S};
handle_info(_, S) -> {noreply, S}.

page(Offset, #state{gs = GS, page = Old} = S) ->
    ok = GS:destroy(Old),
    {New, Offset} = create_list({feed_scroll, fetch_notes(Offset)}),
    ok = GS:config(previous_page, {enable, Offset > 0}),
    _ = GS:config(feed_scroll, {scroll_y, 0}),
    {noreply, S#state{page = New, offset = Offset}}.

terminate(_, #state{gs = GS, window = Window}) ->
    try GS:destroy(Window) catch _:_ -> ok end.
code_change(_, S, _) -> {ok, S}.
