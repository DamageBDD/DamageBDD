%%%-------------------------------------------------------------------
%%% Owns the temporary greeter Xorg unless the phone seat leases a display.
%%%-------------------------------------------------------------------
-module(erm_dm_greeter_host).
-behaviour(gen_server).

-export([start_link/0, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-record(state, {xorg = undefined, wm = undefined, display = undefined,
                xauthority = undefined, phase = starting,
                ui_deadline = undefined, wm_deadline = undefined}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
status() -> gen_server:call(?MODULE, status).

init([]) ->
    process_flag(trap_exit, true),
    erlang:send_after(100, self(), start_xorg),
    {ok, #state{}}.
handle_call(status, _F, S) ->
    {reply,
        #{
            phase => S#state.phase,
            display => S#state.display,
            xauthority_present => S#state.xauthority =/= undefined,
            xorg_alive => is_port(S#state.xorg),
            wm_alive => is_port(S#state.wm)
        },
        S};
handle_call(_, _, S) ->
    {reply, {error, unsupported_call}, S}.
handle_cast(_, S) -> {noreply, S}.
handle_info(start_xorg, S) ->
    case erm_dm_xorg:start_greeter_display() of
        {ok, #{port := P, display := D, xauthority := XA}} ->
            %% Leased displays are already validated and installed. Only a
            %% freshly started server has a child port and new environment.
            case P of
                undefined -> ok;
                _ ->
                    link(P),
                    os:putenv("DISPLAY", binary_to_list(D)),
                    os:putenv("XAUTHORITY", binary_to_list(XA)),
                    _ = erm_display:refresh()
            end,
            self() ! start_wm,
            {noreply, S#state{xorg = P, display = D, xauthority = XA, phase = display_ready}};
        Error ->
            {stop, {greeter_xorg_failed, Error}, S}
    end;
handle_info(start_wm, S) ->
    %% A small unconfigured WM supplies input focus and greeter window placement.
    %% Never execute a user's desktop autostart in the pre-login account.
    case os:find_executable("herbstluftwm") of
        false -> {stop, greeter_window_manager_missing, S};
        Command ->
            try open_port({spawn_executable, Command},
                          [binary, exit_status, stderr_to_stdout,
                           {args, ["--autostart", "/bin/true"]}]) of
                Port ->
                    erlang:send_after(50, self(), await_wm),
                    {noreply, S#state{wm = Port,
                        wm_deadline = erlang:monotonic_time(millisecond) + 10000}}
            catch error:Reason -> {stop, {greeter_window_manager_failed, Reason}, S} end
    end;
handle_info(await_wm, S) ->
    case erm_dm_ops:run("herbstclient", ["version"], 1000) of
        {ok, _} ->
            %% This WM owns only the greeter display, never the user's desktop.
            _ = erm_dm_ops:run("herbstclient", [
                "chain", ",", "keyunbind", "--all",
                ",", "mouseunbind", "--all"] ++ greeter_layout() ++ [
                ",", "set", "frame_gap", "0",
                ",", "set", "frame_border_width", "0",
                ",", "set", "frame_bg_active_color", "#f1f5f1",
                ",", "set", "frame_bg_normal_color", "#f1f5f1",
                ",", "set", "show_frame_decorations", "all"
            ], 1000),
            self() ! start_gtk,
            {noreply, S};
        _ ->
            case erlang:monotonic_time(millisecond) >= S#state.wm_deadline of
                true -> {stop, greeter_window_manager_timeout, S};
                false -> erlang:send_after(100, self(), await_wm), {noreply, S}
            end
    end;
handle_info(start_gtk, S) ->
    case erm_dm_sup:start_gtk() of
        {ok, _} ->
            erlang:send_after(250, self(), show_ui),
            {noreply, S#state{ui_deadline = erlang:monotonic_time(millisecond) + 30000}};
        Error -> {stop, {greeter_gtk_failed, Error}, S}
    end;
handle_info(show_ui, S) ->
    Result =
        try
            erm_dm_ui:show()
        catch
            _:_ -> error
        end,
    case Result of
        ok ->
            case erm_dm_config:pinephone() of
                true -> erm_phone_power:ensure_started(greeter);
                false -> ok
            end,
            {noreply, S#state{phase = running}};
        _ ->
            case erlang:monotonic_time(millisecond) >= S#state.ui_deadline of
                true -> {stop, greeter_ui_timeout, S};
                false -> erlang:send_after(500, self(), show_ui), {noreply, S}
            end
    end;
handle_info({P, {exit_status, Status}}, S = #state{xorg = P}) ->
    {stop, {xorg_exit, Status}, S};
handle_info({'EXIT', P, Reason}, S = #state{xorg = P}) ->
    {stop, {xorg_exit, Reason}, S};
handle_info({P, {exit_status, Status}}, S = #state{wm = P}) ->
    {stop, {window_manager_exit, Status}, S};
handle_info({'EXIT', P, Reason}, S = #state{wm = P}) ->
    {stop, {window_manager_exit, Reason}, S};
handle_info(_, S) ->
    {noreply, S}.
terminate(_, S) ->
    erm_dm_ops:stop_port(S#state.wm),
    case S#state.xorg of
        undefined -> ok;
        Port ->
            erm_dm_ops:stop_port(Port),
            erm_dm_xorg:cleanup(S#state.xauthority)
    end,
    ok.
code_change(_, S, _) -> {ok, S}.

greeter_layout() ->
    case erm_dm_config:pinephone() of
        true ->
            %% A single max frame lets the active PAM prompt and its in-process
            %% keyboard use the whole output. Closing it uncovers the chooser.
            [",", "set_layout", "max",
             ",", "rule", "focus=on", "floating=off",
             ",", "attr", "theme.tiling.title_when", "never",
             ",", "attr", "theme.tiling.border_width", "0",
             ",", "set", "window_gap", "0",
             ",", "set", "frame_padding", "0"];
        false ->
            [",", "rule", "focus=on", "floating=on", "floatplacement=center",
             %% Only the credential surface covers the chooser. The chooser
             %% stays mapped so Back can immediately restore its selection.
             ",", "rule", "title=ERM Authentication", "focus=on", "floating=off", "fullscreen=on",
             ",", "attr", "theme.floating.title_when", "never",
             ",", "attr", "theme.floating.border_width", "0"]
    end.
