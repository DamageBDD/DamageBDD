%% Native home window for a running ERM session. The CLI prepares GTKGS.
-module(erm_pinephone).
-behaviour(gen_server).

-export([show/0, desktop/0, start_link/0, layout/0, layout/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-define(ACTIONS, [phone_chat, phone_unlock, phone_damage]).

show() ->
    %% Only the packaged user service opts in. The private installer keeps
    %% its small dismissible Home window on the user's existing desktop.
    case os:getenv("ERM_PINEPHONE_DESKTOP") of
        "1" -> desktop();
        _ -> home()
    end.

desktop() ->
    case {os:getenv("ERM_MANAGED_SESSION"), os:getenv("DISPLAY")} of
        {"1", [_ | _]} ->
            case layout() of
                {ok, [{window, phone_home, Options, _}], Actions} ->
                    ok = erm_phone_power:ensure_started(session),
                    Shortcuts = [{label(A), fun() -> launch(A) end} || A <- Actions] ++
                        [{"Power & screen", fun() -> erm_phone_power_ui:show(settings, session) end},
                         {"Power menu", fun() -> erm_phone_power_ui:show(menu, session) end}],
                    erm_launcher:desktop(#{window => Options, css => css(), shortcuts => Shortcuts});
                Error -> Error
            end;
        _ -> {error, not_a_user_session}
    end.

label(phone_chat) -> "ECAI Chat";
label(phone_unlock) -> "Unlock node";
label(phone_damage) -> "DamageBDD dashboard".

home() ->
    case whereis(?MODULE) of
        undefined ->
            Spec = #{id => ?MODULE, start => {?MODULE, start_link, []}, restart => temporary},
            case supervisor:start_child(erm_sup, Spec) of
                {ok, _} -> ok;
                {error, {already_started, Owner}} -> gen_server:call(Owner, show);
                Error -> Error
            end;
        Owner -> gen_server:call(Owner, show)
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    process_flag(trap_exit, true),
    case layout() of
        {ok, Tree, Actions} -> create_window(Tree, Actions);
        {error, Reason} -> {stop, Reason}
    end.

create_window(Tree, Actions) ->
    Server = gtkgs:server(),
    try
        ok = gtkgs:set_themed_stylesheet(erm_phone_style, css()),
        {ok, [Window]} = gtkgs:create_tree(Server, Tree),
        ok = gtkgs:config(Window, {show, true}),
        {ok, #{window => Window, actions => Actions, gtk => monitor(process, Server), job => idle}}
    catch _:_ ->
        cleanup(),
        {stop, phone_window_unavailable}
    end.

handle_call(show, _, #{window := Window} = S) ->
    {reply, gtkgs:config(Window, {show, true}), S};
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, phone_home, Event, _, _}, S) when Event =:= hidden; Event =:= destroy ->
    {stop, normal, S};
handle_info({'DOWN', Mon, process, _, _}, #{gtk := Mon} = S) ->
    {stop, normal, S};
handle_info({gtkgs, Action, click, _, _}, #{job := idle, actions := Actions} = S) ->
    case lists:member(Action, Actions) of
        true ->
            controls(S, false, "Opening…"),
            Owner = self(),
            Job = spawn_monitor(fun() ->
                Result = try launch(Action) catch _:_ -> unavailable end,
                Owner ! {finished, self(), Result}
            end),
            {noreply, S#{job := Job}};
        false -> {noreply, S}
    end;
handle_info({finished, Pid, Result}, #{job := {Pid, Ref}} = S) ->
    demonitor(Ref, [flush]),
    controls(S, true, message(Result)),
    {noreply, S#{job := idle}};
handle_info({'DOWN', Ref, process, Pid, _}, #{job := {Pid, Ref}} = S) ->
    controls(S, true, message(unavailable)),
    {noreply, S#{job := idle}};
handle_info(_, S) -> {noreply, S}.

terminate(_, _) -> cleanup().

cleanup() ->
    try gtkgs:destroy(phone_home) catch _:_ -> ok end,
    try gtkgs:remove_stylesheet(erm_phone_style) catch _:_ -> ok end,
    ok.

controls(#{actions := Actions}, Enabled, Message) ->
    lists:foreach(fun(Id) -> gtkgs:config(Id, {enable, Enabled}) end, Actions),
    gtkgs:config(phone_notice, {text, Message}).

launch(phone_chat) -> erm_cli_apps:open("chat");
launch(phone_unlock) -> erm_cli_apps:open("node-unlock");
launch(phone_damage) -> erm_cli_apps:open("dashboard").

message(ok) -> "";
message(_) -> "Could not open the app. Try again.".

%% Only an installed layout may be selected. The role adjusts presentation
%% exclusively. The node authorizes each protected operation independently.
-spec layout() -> {ok, list(), [atom()]} | {error, atom()}.
layout() ->
    try erm_phone_bridge:role() of
        Role -> layout(Role)
    catch _:_ -> layout(session)
    end.

-spec layout(term()) -> {ok, list(), [atom()]} | {error, atom()}.
layout(Role) ->
    case {os:getenv("ERM_LAYOUT_PROFILE"), code:priv_dir(erm)} of
        {"pinephone", Priv} when is_list(Priv) ->
            File = filename:join([Priv, "layouts", "pinephone.layout.config"]),
            case file:consult(File) of
                {ok, [{pinephone, 1, [{window, phone_home, Options, Children}]}]}
                        when is_list(Options), is_list(Children) ->
                    render(Role, Options, Children);
                {ok, _} -> {error, invalid_phone_layout};
                {error, _} -> {error, phone_layout_unavailable}
            end;
        {"pinephone", _} -> {error, erm_priv_unavailable};
        _ -> {error, unsupported_layout_profile}
    end.

render(Role, Options, Children) ->
    Actions = case Role of
        owner -> ?ACTIONS;
        _ -> lists:delete(phone_unlock, ?ACTIONS)
    end,
    try
        %% Validate before allocating GTK widgets. The layout is data and
        %% cannot introduce an executable, URL or additional event handler.
        Ids = lists:sort([phone_notice | ?ACTIONS]),
        Ids = lists:sort(ids(Children)),
        Tree = [{window, phone_home, Options, visible(Children, Actions)}],
        {ok, Tree, Actions}
    catch error:_ -> {error, invalid_phone_layout}
    end.

ids(Children) -> lists:flatmap(fun node_ids/1, Children).
node_ids({button, Id, Opts}) when Id =/= phone_notice, is_list(Opts) -> [Id];
node_ids({label, phone_notice, Opts}) when is_list(Opts) -> [phone_notice];
node_ids({label, Opts}) when is_list(Opts) -> [];
node_ids({Type, Opts, Children}) when (Type =:= frame orelse Type =:= scrolled),
                                       is_list(Opts), is_list(Children) ->
    ids(Children).

visible(Children, Actions) ->
    lists:filtermap(fun
        ({button, Id, _}) -> lists:member(Id, Actions);
        ({Type, Opts, Nodes}) when Type =:= frame; Type =:= scrolled ->
            {true, {Type, Opts, visible(Nodes, Actions)}};
        (_) -> true
    end, Children).

css() -> <<
".erm_phone {background:{{bg}};color:{{text}};font-family:{{font}};}
.erm_phone scrolledwindow,.erm_phone viewport {background:transparent;}
.erm_phone .ph_head {background:{{hero}};padding:18px;border-radius:18px;}
.erm_phone .ph_brand {font-size:{{12px}};color:{{hero_accent}};letter-spacing:1px;font-weight:700;}
.erm_phone .ph_title {font-size:{{28px}};color:{{hero_text}};font-weight:800;}
.erm_phone .ph_section {font-size:{{15px}};font-weight:700;margin-top:7px;color:{{muted}};}
.erm_phone .ph_desktop {font-size:{{20px}};font-weight:800;color:{{text}};padding:2px 4px;}
.erm_phone button {background:{{card}};color:{{text}};border:1px solid {{border}};
    border-radius:14px;box-shadow:none;text-shadow:none;font-size:{{17px}};font-weight:600;padding:6px 10px;}
.erm_phone button label {color:inherit;}
.erm_phone button.ph_shortcut {background:{{tint}};color:{{accent_text}};border-color:{{accent}};}
.erm_phone button:hover {background:{{hover}};}
.erm_phone button.ph_primary {background:{{accent}};border-color:{{accent}};color:{{on_accent}};}
.erm_phone button.ph_primary:hover {background:{{accent_hover}};}
.erm_phone button:active {background:{{active}};color:{{text}};}
.erm_phone button:focus-visible {outline:2px solid {{focus}};outline-offset:2px;}
.erm_phone button:disabled {color:{{muted}};background:{{surface}};border-color:{{border}};}
.erm_phone .ph_notice {font-size:{{14px}};color:{{accent_text}};padding:6px 18px 12px;}
">>.
