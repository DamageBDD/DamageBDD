%% Touch-friendly audio outputs for the shared GTKGS desktop.
-module(erm_volume).
-author("Steven Joseph <steven@damagebdd.com>").
-behaviour(gen_server).

-export([start/1, show/0, close/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {window, monitor, body, content, devices, rows = #{}, timer}).
-record(row, {slider, label, mute, down, up, pct, muted, pending}).

start(Config) ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, Config, []).

show() ->
    case whereis(?MODULE) of
        undefined ->
            case gen_server:start({local, ?MODULE}, ?MODULE, [], []) of
                {error, {already_started, Pid}} -> gen_server:call(Pid, show);
                Result -> Result
            end;
        Pid -> gen_server:call(Pid, show)
    end.

close() ->
    case whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:call(Pid, close)
    end.

init(_) ->
    case erm_gtk_session:ensure_ready() of
        ok ->
            Server = gtkgs:server(),
            {W, H} = case os:getenv("ERM_LAYOUT_PROFILE") of
                "pinephone" -> {360, 640};
                _ -> {440, 420}
            end,
            Window = create(window, Server, [{title, "Volume"}, {wm_class, "erm_volume"},
                                             {width, W}, {height, H}, {show, false}]),
            Body = create(scrolled, Window, [{expand, true}, {hscroll, never},
                                              {vscroll, automatic}, {orient, vertical}]),
            S = #state{window = Window, body = Body, monitor = monitor(process, Server)},
            {ok, present(S)};
        {error, Reason} -> {stop, Reason}
    end.

create(Type, Parent, Options) ->
    {gtkgs_ref, _, _} = gtkgs:create(Type, Parent, Options).

handle_call(show, _, S) -> {reply, ok, present(S)};
handle_call(close, _, S) ->
    Reply = gtkgs:config(S#state.window, {show, false}),
    {reply, Reply, pause(S)};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({'DOWN', Ref, process, _, _}, #state{monitor = Ref} = S) ->
    {stop, normal, S#state{window = undefined}};
handle_info({gtkgs, W, destroy, _, _}, #state{window = W} = S) ->
    {stop, normal, S#state{window = undefined}};
handle_info({gtkgs, W, hidden, _, _}, #state{window = W} = S) ->
    {noreply, pause(S)};
handle_info({timeout, Ref, poll}, #state{timer = Ref} = S) ->
    Next = render(outputs(), S),
    {noreply, Next#state{timer = erlang:start_timer(1500, self(), poll)}};
handle_info({timeout, Timer, {apply_volume, Key}}, #state{rows = Rows} = S) ->
    case maps:find(Key, Rows) of
        {ok, #row{pending = Timer, pct = Pct} = Row} ->
            _ = set_volume(Key, Pct),
            {noreply, S#state{rows = Rows#{Key => Row#row{pending = undefined}}}};
        _ -> {noreply, S}
    end;
handle_info({gtkgs, Control, Event, Key, Args}, #state{rows = Rows, timer = Ref} = S)
  when is_reference(Ref) ->
    case maps:find(Key, Rows) of
        {ok, Row} ->
            Updated = adjust(Control, Event, Args, Key, Row),
            {noreply, S#state{rows = Rows#{Key => Updated}}};
        error -> {noreply, S}
    end;
handle_info(_, S) -> {noreply, S}.

terminate(_, #state{window = undefined}) -> ok;
terminate(_, #state{window = Window}) ->
    try gtkgs:destroy(Window) catch _:_ -> ok end,
    ok.

present(#state{window = Window, timer = Timer} = S) ->
    ok = gtkgs:config(Window, {show, true}),
    case Timer of
        undefined -> S#state{timer = erlang:start_timer(0, self(), poll)};
        _ -> S
    end.

pause(S = #state{timer = undefined}) -> S;
pause(S = #state{timer = Timer}) ->
    erlang:cancel_timer(Timer),
    S#state{timer = undefined}.

%% Preserve the focused scale and controls until the set of outputs changes.
render(Outputs, S = #state{devices = Devices, rows = Rows, body = Body, content = Old}) ->
    Keys = [{Key, Name} || {Key, Name, _, _} <- Outputs],
    case Keys =:= Devices of
        true ->
            Current = maps:from_list([{Key, sync(maps:get(Key, Rows), Pct, Muted)}
                                      || {Key, _, Pct, Muted} <- Outputs]),
            S#state{rows = Current};
        false ->
            case Old of undefined -> ok; _ -> gtkgs:destroy(Old) end,
            Box = create(frame, Body, [{orient, vertical}, {spacing, 12}, {margin, 10},
                                       {hexpand, true}]),
            case Outputs of
                [] -> create(label, Box, [{text, "No audio outputs available"}, {wrap, true}]);
                _ -> ok
            end,
            Current = maps:from_list([{Key, controls(Box, Output)}
                                      || {Key, _, _, _} = Output <- Outputs]),
            S#state{content = Box, devices = Keys, rows = Current}
    end.

controls(Box, {Key, Name, Pct, Muted}) ->
    create(label, Box, [{text, Name}, {wrap, true}, {max_width_chars, 32}]),
    Slider = create(scale, Box, [{orient, horizontal}, {min, 0}, {max, 150}, {step, 1},
                                 {value, Pct}, {draw_value, false}, {min_height, 48},
                                 {hexpand, true}, {accessible_label, Name}, {data, Key}]),
    Bar = create(frame, Box, [{orient, horizontal}, {spacing, 6}]),
    Button = fun(Text) -> create(button, Bar, [{label, Text}, {data, Key}, {min_height, 48},
                                                {hexpand, true}]) end,
    #row{slider = Slider, pct = Pct, muted = Muted, down = Button("-2"),
         label = create(label, Bar, [{text, percent(Pct)}, {width_chars, 5}]),
         up = Button("+2"), mute = Button(mute_label(Muted))}.

percent(Pct) -> integer_to_list(Pct) ++ "%".
mute_label(true) -> "Unmute";
mute_label(false) -> "Mute".

sync(#row{pending = Ref} = Row, _, _) when is_reference(Ref) -> Row;
sync(Row, Pct, Muted) ->
    case Row#row.pct =/= Pct of
        true ->
            gtkgs:config(Row#row.slider, {value, Pct}),
            gtkgs:config(Row#row.label, {text, percent(Pct)});
        false -> ok
    end,
    case Row#row.muted =/= Muted of
        true -> gtkgs:config(Row#row.mute, {label, mute_label(Muted)});
        false -> ok
    end,
    Row#row{pct = Pct, muted = Muted}.

adjust(C, change, [#{value := Pct}], Key, #row{slider = C} = Row) when is_number(Pct) ->
    queue_volume(Key, round(Pct), Row);
adjust(C, click, _, Key, #row{down = C, pct = Pct} = Row) -> queue_volume(Key, Pct - 2, Row);
adjust(C, click, _, Key, #row{up = C, pct = Pct} = Row) -> queue_volume(Key, Pct + 2, Row);
adjust(C, click, _, Key, #row{mute = C, muted = Muted} = Row) ->
    case toggle_mute(Key) of
        ok ->
            gtkgs:config(C, {label, mute_label(not Muted)}),
            Row#row{muted = not Muted};
        _ -> Row
    end;
adjust(_, _, _, _, Row) -> Row.

%% Coalesce drag events. Send only the latest percentage each 80 ms.
queue_volume(Key, Value, #row{pending = Pending} = Row) ->
    Pct = clamp(Value),
    Updated = sync(Row#row{pending = undefined}, Pct, Row#row.muted),
    Timer = case Pending of
        undefined -> erlang:start_timer(80, self(), {apply_volume, Key});
        _ -> Pending
    end,
    Updated#row{pending = Timer}.

clamp(Pct) -> max(0, min(150, Pct)).

outputs() ->
    case query("wpctl", ["status"], fun parse_wpctl/1) of
        [] -> query("pactl", ["list", "sinks"], fun parse_pactl/1);
        Outputs -> Outputs
    end.

query(Program, Args, Parse) ->
    case os:find_executable(Program) of
        false -> [];
        Path ->
            case erm_menu_exec:run("env", ["LC_ALL=C", Path | Args], 1200, 524288) of
                {ok, Text} -> Parse(Text);
                _ -> []
            end
    end.

%% Only collect sinks from the audio tree. Camera nodes and input devices
%% can have the same shape as audio outputs in wpctl status.
parse_wpctl(Text) ->
    Audio = hd(binary:split(Text, <<"\nVideo">>)),
    case re:split(Audio, <<"(?:Sinks|Output Devices):\\s*\\n">>, [{parts, 2}]) of
        [_, Rest] ->
            [Block | _] = re:split(Rest, <<"(?m)^[^a-zA-Z0-9\\n]*[a-zA-Z ]+:\\s*$">>, [{parts, 2}]),
            lists:filtermap(fun wpctl_line/1, binary:split(Block, <<"\n">>, [global]));
        _ -> []
    end.

wpctl_line(Line) ->
    Pattern = <<"^[^0-9]*([0-9]{1,10})\\.\\s+(.+?)\\s+\\[vol:\\s*([0-9]{1,4})(?:\\.([0-9]+))?([^\\]]*)\\]">>,
    case re:run(Line, Pattern, [{capture, [1,2,3,4,5], binary}]) of
        {match, [Id, Name, Whole, Fraction, Flags]} ->
            <<Digits:2/binary, _/binary>> = <<Fraction/binary, "00">>,
            Pct = binary_to_integer(Whole) * 100 + binary_to_integer(Digits),
            output(wpctl, Id, Name, Pct, binary:match(Flags, <<"MUTE">>) =/= nomatch);
        _ -> false
    end.

%% Parse the stable C-locale listing so older PulseAudio versions work too.
parse_pactl(Text) ->
    [_ | Blocks] = binary:split(Text, <<"Sink #">>, [global]),
    lists:filtermap(fun pactl_block/1, Blocks).

pactl_block(Block) ->
    Id = field(Block, <<"^([0-9]{1,10})\\s">>),
    Name = case field(Block, <<"^\\s*Description:\\s*([^\\n]+)">>) of
        undefined -> field(Block, <<"^\\s*Name:\\s*([^\\n]+)">>);
        Description -> Description
    end,
    Volume = field(Block, <<"^\\s*Volume:[^\\n]*?([0-9]{1,5})%">>),
    Muted = field(Block, <<"^\\s*Mute:\\s*(yes|no)">>) =:= <<"yes">>,
    case is_binary(Id) andalso is_binary(Name) andalso is_binary(Volume) of
        true -> output(pactl, Id, Name, binary_to_integer(Volume), Muted);
        false -> false
    end.

field(Block, Pattern) ->
    case re:run(Block, Pattern, [multiline, {capture, [1], binary}]) of
        {match, [Value]} -> Value;
        _ -> undefined
    end.

output(Backend, Id, Name, Pct, Muted) ->
    case unicode:characters_to_binary(Name) of
        N when is_binary(N) -> {true, {{Backend, binary_to_integer(Id)}, N, clamp(Pct), Muted}};
        _ -> false
    end.

set_volume({wpctl, Id}, Pct) ->
    erm_menu_exec:status("wpctl", ["set-volume", "--limit", "1.5", integer_to_list(Id), percent(Pct)], 1000);
set_volume({pactl, Id}, Pct) ->
    erm_menu_exec:status("pactl", ["set-sink-volume", integer_to_list(Id), percent(Pct)], 1000).

toggle_mute({wpctl, Id}) ->
    erm_menu_exec:status("wpctl", ["set-mute", integer_to_list(Id), "toggle"], 1000);
toggle_mute({pactl, Id}) ->
    erm_menu_exec:status("pactl", ["set-sink-mute", integer_to_list(Id), "toggle"], 1000).

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").

wpctl_test() ->
    Text = <<"Audio\n ├─ Sinks:\n │  * 50. Speaker [vol: 0.73 MUTED]\n"
             " │   62. USB [vol: 1.00]\n ├─ Sources:\n │ 57. Mic [vol: 0.30]\n"
             "Video\n ├─ Sinks:\n │ 9. Camera [vol: 1.00]\n"/utf8>>,
    ?assertEqual([{{wpctl, 50}, <<"Speaker">>, 73, true}, {{wpctl, 62}, <<"USB">>, 100, false}],
                 parse_wpctl(Text)),
    ?assertEqual([{{wpctl, 3}, <<"Phone">>, 50, false}],
                 parse_wpctl(<<"Output Devices:\n  3. Phone [vol: 0.5 (50%)]\n">>)).

pactl_test() ->
    Text = <<"Sink #34\n\tName: internal\n\tDescription: Headphones\n\tMute: yes\n"
             "\tVolume: front-left: 32768 / 50% / -18.0 dB\n\tBase Volume: 65536 / 100%\n"
             "Sink #bad\n\tVolume: 100%\n">>,
    ?assertEqual([{{pactl, 34}, <<"Headphones">>, 50, true}], parse_pactl(Text)).
-endif.
