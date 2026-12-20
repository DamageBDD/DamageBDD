%% Periodic posture reminder. Closing the window dismisses the current reminder.
-module(erm_posture).
-author("Steven Joseph <steven@stevenjoseph.in>").
-license("Apache-2.0").
-behaviour(gen_server).

-export([start/1, show_now/0, close/0, set_interval/1, snooze/1]).
-export([init/1, terminate/2, code_change/3, handle_info/2, handle_call/3, handle_cast/2]).

-define(DEFAULT_INTERVAL_MIN, 20).
-define(DEFAULT_MESSAGE, "Neutral spine. Shoulders down & back. Breathe. Unclench jaw.").
-record(state, {window, gtk_monitor, interval_min, timer_ref}).

start(Config) ->
    case erm_gtk_session:ensure_ready() of
        ok -> gen_server:start_link({local, ?MODULE}, ?MODULE, Config, []);
        Error -> Error
    end.

show_now() -> request(show_now).

close() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:call(Pid, close)
    end.

set_interval(Minutes) when is_integer(Minutes), Minutes > 0 ->
    request({set_interval, Minutes}).

snooze(Minutes) when is_integer(Minutes), Minutes > 0 ->
    request({snooze, Minutes}).

request(Request) ->
    case whereis(?MODULE) of
        undefined ->
            case start(#{}) of
                {ok, Pid} -> gen_server:call(Pid, Request);
                {error, {already_started, Pid}} -> gen_server:call(Pid, Request);
                Error -> Error
            end;
        Pid -> gen_server:call(Pid, Request)
    end.

init(Config) when is_list(Config) ->
    init(maps:from_list(Config));
init(Config) when is_map(Config) ->
    Minutes = maps:get(interval_min, Config, ?DEFAULT_INTERVAL_MIN),
    Message = maps:get(message, Config, ?DEFAULT_MESSAGE),
    case is_integer(Minutes) andalso Minutes > 0 of
        true ->
            Server = gtkgs:server(),
            case gtkgs:create_tree(Server, tree(Message)) of
                {ok, [Window]} ->
                    S = #state{window = Window, gtk_monitor = monitor(process, Server),
                               interval_min = Minutes},
                    {ok, schedule(Minutes, S)};
                {error, Reason} -> {stop, Reason}
            end;
        false -> {stop, invalid_interval}
    end;
init(_) -> init(#{}).

tree(Message) ->
    [{window, posture_window, [{title, "Posture reminder"}, {wm_class, "erm_posture"},
                               {width, 340}, {show, false}, {chat_shortcuts, true}], [
        {frame, [{orient, vertical}, {spacing, 14}, {margin, 16}], [
            {label, posture_message, [{label, Message}, {wrap, true}, {max_width_chars, 34}]},
            {frame, [{orient, horizontal}, {spacing, 8}, {homogeneous, true}], [
                {button, posture_dismiss, [{label, "Dismiss"}, {min_height, 44},
                                          {class, "suggested-action"}]},
                {button, posture_snooze, [{label, "Snooze 5 min"}, {min_height, 44}]}
            ]}
        ]}
    ]}].

handle_call(show_now, _From, S) ->
    {reply, ok, remind(S)};
handle_call({set_interval, Minutes}, _From, S) ->
    {reply, ok, schedule(Minutes, S#state{interval_min = Minutes})};
handle_call({snooze, Minutes}, _From, S) ->
    {reply, ok, schedule(Minutes, hide(S))};
handle_call(close, _From, S) ->
    {reply, ok, hide(S)};
handle_call(_, _From, S) ->
    {reply, {error, unsupported}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({timeout, Ref, tick}, S = #state{timer_ref = Ref}) ->
    {noreply, remind(S)};
handle_info({gtkgs, posture_dismiss, click, _, _}, S) ->
    {noreply, hide(S)};
handle_info({gtkgs, posture_snooze, click, _, _}, S) ->
    {noreply, schedule(5, hide(S))};
handle_info({gtkgs, posture_window, keypress, _, [escape | _]}, S) ->
    {noreply, hide(S)};
handle_info({gtkgs, posture_window, destroy, _, _}, S) ->
    {stop, normal, S};
handle_info({'DOWN', Ref, process, _, _}, S = #state{gtk_monitor = Ref}) ->
    {stop, normal, S};
handle_info(_, S) ->
    {noreply, S}.

remind(S) ->
    ok = gtkgs:config(S#state.window, {show, true}),
    ok = gtkgs:config(posture_dismiss, {setfocus, true}),
    schedule(S#state.interval_min, S).

hide(S) ->
    ok = gtkgs:config(S#state.window, {show, false}),
    S.

%% Match the reference when the timer fires. A cancelled timer may already
%% have placed its message in the mailbox when the user changes the interval.
schedule(Minutes, S) ->
    cancel_timer(S#state.timer_ref),
    S#state{timer_ref = erlang:start_timer(timer:minutes(Minutes), self(), tick)}.

cancel_timer(undefined) -> ok;
cancel_timer(Ref) -> erlang:cancel_timer(Ref).

code_change(_, _, S) -> {ok, S}.

terminate(_, #state{window = Window, timer_ref = Ref}) ->
    cancel_timer(Ref),
    try gtkgs:destroy(Window) catch _:_ -> ok end,
    ok.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

reschedule_test() ->
    S = schedule(20, #state{interval_min = 20}),
    Scheduled = schedule(5, S),
    try
        ?assertEqual(false, erlang:read_timer(S#state.timer_ref)),
        ?assertEqual(20, Scheduled#state.interval_min),
        ?assertEqual({noreply, Scheduled}, handle_info({timeout, S#state.timer_ref, tick}, Scheduled))
    after
        cancel_timer(Scheduled#state.timer_ref)
    end.
-endif.
