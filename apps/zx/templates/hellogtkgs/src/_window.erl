-module(〘*PREFIX*〙_window).
-behaviour(gen_server).
〘*AUTHOR*〙
〘*COPYRIGHT*〙
〘*LICENSE*〙

-export([start_link/0, init/1, handle_call/3, handle_cast/2, handle_info/2]).

start_link() ->
    gen_server:start_link(?MODULE, [], []).

init([]) ->
    ok = erm_gtk_session:ensure_ready(),
    Server = gtkgs:server(),
    Ref = monitor(process, Server),
    Tree = [
        {window, main, [{title, "〘*NAME*〙"}, {width, 320}, {height, 180}, {show, false}], [
            {frame, [{orient, vertical}, {margin, 12}, {spacing, 12}], [
                {label, [{label, "Hello from GTKGS!"}]},
                {button, close, [{label, "Close"}]}
            ]}
        ]}
    ],
    {ok, [Window]} = gtkgs:create_tree(Server, Tree),
    ok = gtkgs:config(Window, {map, true}),
    {ok, Ref}.

handle_info({gtkgs, close, click, _, _}, Ref) ->
    ok = gtkgs:destroy(main),
    {stop, normal, Ref};
handle_info({gtkgs, main, Event, _, _}, Ref) when Event =:= destroy; Event =:= hidden ->
    {stop, normal, Ref};
handle_info({'DOWN', Ref, process, _, Reason}, Ref) ->
    {stop, {renderer_down, Reason}, Ref};
handle_info(_, Ref) ->
    {noreply, Ref}.

handle_call(_, _, Ref) ->
    {reply, {error, unsupported}, Ref}.

handle_cast(_, Ref) ->
    {noreply, Ref}.
