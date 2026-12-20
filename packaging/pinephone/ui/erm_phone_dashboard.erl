%% GTKGS dashboard for the phone release. Only the session process holds the
%% authenticated socket. Neither the password nor a bearer token is UI state.
-module(erm_phone_dashboard).
-behaviour(gen_server).

-export([show/0, auto_open/2, start_link/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-record(state, {window, gtk, session = none, job = idle}).

show() -> open(show).

auto_open(Pid, #{<<"role">> := <<"admin">>} = Snapshot) when is_pid(Pid) ->
    case open({adopt, Pid, Snapshot}) of
        ok -> ok;
        Error -> close_session(Pid), Error
    end;
auto_open(_, _) -> {error, forbidden}.

open(Request) ->
    try
        case whereis(?MODULE) of
            undefined ->
                case start() of
                    {ok, Pid} -> gen_server:call(Pid, Request);
                    {error, {already_started, Pid}} -> gen_server:call(Pid, Request);
                    _ -> {error, unavailable}
                end;
            Pid -> gen_server:call(Pid, Request)
        end
    catch _:_ -> {error, unavailable}
    end.

start() ->
    case whereis(erm_sup) of
        undefined -> gen_server:start({local, ?MODULE}, ?MODULE, [], []);
        Sup -> supervisor:start_child(Sup, #{id => ?MODULE,
            start => {?MODULE, start_link, []}, restart => temporary})
    end.

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

init([]) ->
    process_flag(sensitive, true),
    process_flag(trap_exit, true),
    Server = gtkgs:server(),
    case code:ensure_loaded(erm_theme) of
        {module, erm_theme} -> _ = gtkgs:set_themed_stylesheet(phone_dashboard_style, css());
        _ -> ok
    end,
    case gtkgs:create_tree(Server, tree()) of
        {ok, [Window]} ->
            %% Never present an unmasked entry on older native renderers.
            case gtkgs:read(pd_password, secret) of
                true -> {ok, #state{window = Window, gtk = monitor(process, Server)}};
                _ -> {stop, masked_entry_unavailable}
            end;
        _ -> {stop, dashboard_unavailable}
    end.

handle_call(show, _, S) ->
    case S of
        #state{session = none, job = idle} -> owner_action();
        _ -> ok
    end,
    {reply, gtkgs:config(S#state.window, {show, true}), S};
handle_call({adopt, Pid, Snapshot}, _, S) ->
    case attach(Pid, Snapshot, S) of
        {ok, S1} ->
            notice("Signed in through ERM"),
            {reply, gtkgs:config(S1#state.window, {show, true}), S1};
        error -> {reply, {error, expired}, S}
    end;
handle_call(_, _, S) -> {reply, {error, unsupported}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({gtkgs, pd_window, Event, _, _}, S) when Event =:= hidden; Event =:= destroy ->
    {stop, normal, S};
handle_info({'DOWN', Ref, process, _, _}, #state{gtk = Ref} = S) ->
    {stop, normal, S#state{window = undefined}};
handle_info({'DOWN', Ref, process, Pid, _}, #state{session = {Pid, Ref}} = S) ->
    {noreply, sign_out("Session ended. Please sign in again.", S#state{session = none})};
handle_info({gtkgs, pd_logout, click, _, _}, S) ->
    {noreply, sign_out("Signed out", S)};
handle_info({gtkgs, Id, click, _, _}, #state{job = idle} = S) ->
    {noreply, action(Id, S), hibernate};
handle_info({gtkgs, pd_password, keypress, _, ['Return' | _]}, #state{job = idle} = S) ->
    {noreply, action(pd_submit, S), hibernate};
handle_info({gtkgs, pd_email, keypress, _, ['Return' | _]}, #state{session = none} = S) ->
    set(pd_password, {setfocus, true}),
    {noreply, S};
handle_info({finished, Pid, Reply}, #state{job = {Pid, Ref, Op}} = S) ->
    demonitor(Ref, [flush]),
    {noreply, finish(Op, Reply, S#state{job = idle}), hibernate};
handle_info({'DOWN', Ref, process, Pid, _}, #state{job = {Pid, Ref, Op}} = S) ->
    {noreply, finish(Op, {error, unavailable}, S#state{job = idle})};
%% A login completing just as the owner unlocks must never replace the new
%% session. Close the ignored socket even if the worker already exited.
handle_info({finished, _, {ok, Pid, _}}, S) when is_pid(Pid) ->
    close_session(Pid),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

action(pd_submit, #state{session = none} = S) ->
    Email = gtkgs:read(pd_email, text),
    Password = gtkgs:read(pd_password, text),
    set(pd_password, {text, <<>>}),
    case is_binary(Email) andalso is_binary(Password) andalso
         string:trim(Email) =/= <<>> andalso Password =/= <<>> of
        true ->
            login_enabled(false),
            notice("Signing in..."),
            request(login, fun() -> erm_phone_session:login(string:trim(Email), Password) end, S);
        false -> notice("Enter your email and password."), S
    end;
action(pd_unlock, #state{session = none} = S) ->
    set(pd_password, {text, <<>>}),
    request(unlock, fun() ->
        case erm_phone_bridge:role() of
            owner -> erm_node_unlock:show();
            _ -> {error, forbidden}
        end
    end, S);
action(pd_refresh, #state{session = {Pid, _}} = S) ->
    set(pd_refresh, {enable, false}),
    notice("Refreshing balances..."),
    request(refresh, fun() -> erm_phone_session:refresh(Pid) end, S);
action(pd_chat, #state{session = {_, _}} = S) ->
    request(chat, fun() -> erm_cli_apps:open("chat") end, S);
action(_, S) -> S.

request(Op, Fun, S) ->
    Owner = self(),
    {Pid, Ref} = spawn_opt(fun() ->
        process_flag(sensitive, true),
        Result = try Fun() catch _:_ -> {error, unavailable} end,
        Owner ! {finished, self(), Result}
    end, [monitor, link]),
    S#state{job = {Pid, Ref, Op}}.

finish(login, {ok, Pid, Snapshot}, S) ->
    case attach(Pid, Snapshot, S) of
        {ok, S1} -> notice("Signed in"), S1;
        error -> close_session(Pid), finish(login, {error, unavailable}, S)
    end;
finish(login, Error, S) ->
    login_enabled(true),
    notice(case Error of
        {error, invalid_password} -> "Check your email and password.";
        {error, rate_limited} -> "Too many attempts. Try again later.";
        {error, busy} -> "The node is busy. Try again shortly.";
        {error, forbidden} -> "Sign-in was denied.";
        _ -> "Sign-in unavailable. Check the local node."
    end),
    S;
finish(refresh, {ok, Snapshot}, S) ->
    overview(Snapshot),
    notice("Balances updated"),
    S;
finish(refresh, {error, expired}, S) ->
    sign_out("Session expired. Please sign in again.", S);
finish(refresh, _, S) ->
    set(pd_refresh, {enable, true}),
    notice("Refresh failed. Showing previous balances."),
    S;
finish(_, ok, S) -> S;
finish(_, _, S) -> notice("Could not open the app."), S.

attach(Pid, Snapshot, S) ->
    case erm_phone_session:attach(Pid) of
        ok ->
            Ref = monitor(process, Pid),
            release(S),
            set(pd_email, {text, <<>>}),
            set(pd_password, {text, <<>>}),
            set(pd_login, {show, false}),
            overview(Snapshot),
            set(pd_overview, {show, true}),
            {ok, S#state{session = {Pid, Ref}, job = idle}};
        _ -> error
    end.

overview(#{<<"role">> := Role, <<"address">> := Address} = Snapshot) ->
    text(pd_role, case Role of <<"admin">> -> "Administrator"; _ -> "User" end),
    text(pd_address, Address),
    text(pd_damage, maps:get(<<"damage">>, Snapshot, <<"Unavailable">>)),
    text(pd_ae, maps:get(<<"ae">>, Snapshot, <<"Unavailable">>)),
    text(pd_sats, maps:get(<<"sats">>, Snapshot, <<"Unavailable">>)),
    set(pd_refresh, {enable, true}),
    case {Role, maps:get(<<"node">>, Snapshot, undefined)} of
        {<<"admin">>, #{<<"damage">> := D, <<"ecai">> := E, <<"uptime_s">> := U,
                        <<"memory_mb">> := M, <<"processes">> := P}} ->
            text(pd_services, <<"Damage ", D/binary, "   /   ECAI ", E/binary>>),
            text(pd_stats, lists:flatten(io_lib:format("Up ~Bh ~Bm   /   ~B MB~n~B processes",
                [U div 3600, (U rem 3600) div 60, M, P]))),
            set(pd_node, {show, true});
        _ -> hide_node()
    end.

hide_node() ->
    set(pd_node, {show, false}),
    text(pd_services, <<>>),
    text(pd_stats, <<>>).

sign_out(Message, S) ->
    release(S),
    set(pd_overview, {show, false}),
    hide_node(),
    lists:foreach(fun(Id) -> text(Id, <<>>) end,
                  [pd_address, pd_damage, pd_ae, pd_sats, pd_email, pd_password]),
    text(pd_role, "Sign in"),
    login_enabled(true),
    set(pd_login, {show, true}),
    notice(Message),
    owner_action(),
    S#state{session = none, job = idle}.

owner_action() ->
    Owner = try erm_phone_bridge:role() =:= owner catch _:_ -> false end,
    set(pd_unlock, {show, Owner}).

login_enabled(Enabled) ->
    lists:foreach(fun(Id) -> set(Id, {enable, Enabled}) end,
                  [pd_email, pd_password, pd_submit, pd_unlock]).

release(#state{job = Job, session = Session}) ->
    case Job of
        idle -> ok;
        {Worker, Mon, _} -> demonitor(Mon, [flush]), exit(Worker, kill)
    end,
    case Session of
        none -> ok;
        {Pid, Ref} -> demonitor(Ref, [flush]), close_session(Pid)
    end.

close_session(Pid) ->
    try erm_phone_session:close(Pid) catch _:_ -> ok end.

terminate(_, S) ->
    release(S),
    case S#state.window of
        undefined -> ok;
        _ ->
            try
                set(pd_password, {text, <<>>}),
                gtkgs:destroy(pd_window)
            catch _:_ -> ok end,
            try gtkgs:remove_stylesheet(phone_dashboard_style) catch _:_ -> ok end
    end.

set(Id, Options) -> ok = gtkgs:config(Id, Options).
text(Id, Text) when Id =:= pd_email; Id =:= pd_password -> set(Id, {text, Text});
text(Id, Text) -> set(Id, {label, Text}).
notice(Text) -> text(pd_notice, Text).

tree() ->
    [{window, pd_window, [
        {title, "DamageBDD dashboard"}, {class, "pd"}, {wm_class, "erm_phone_dashboard"},
        {width, 360}, {height, 640}, {min_width, 300}, {min_height, 220}, {show, false}
    ], [
        {frame, [{orient, vertical}, {expand, true}], [
            {scrolled, [{expand, true}, {hscroll, never}, {vscroll, automatic}], [
                {frame, [{orient, vertical}, {margin, 16}, {spacing, 12}, {hexpand, true}], [
                    {frame, [{orient, vertical}, {class, "pd_hero"}, {spacing, 3}], [
                        {label, [{text, "DamageBDD"}, {align, fill}, {class, "pd_brand"}]},
                        {label, pd_role, [{label, "Sign in"}, {align, fill}, {class, "pd_title"}]}
                    ]},
                    {frame, pd_login, [{orient, vertical}, {spacing, 10}, {show, true}], [
                        {entry, pd_email, [{placeholder, "Email"}, {accessible_label, "Email"},
                            {hexpand, true}, {min_height, 48}]},
                        {entry, pd_password, [{placeholder, "Password"}, {accessible_label, "Password"},
                            {secret, true}, {hexpand, true}, {min_height, 48}]},
                        button(pd_submit, "Sign in", "pd_primary"),
                        {button, pd_unlock, [{label, "Unlock node"}, {show, false}, {min_height, 52}]}
                    ]},
                    {frame, pd_overview, [{orient, vertical}, {spacing, 10}, {show, false}], [
                        {label, pd_address, [{align, fill}, {wrap, true}, {selectable, true},
                             {max_width_chars, 30}, {class, "pd_address"}]},
                        {frame, [{orient, vertical}, {class, "pd_card"}, {spacing, 9}], [
                            balance("DAMAGE", pd_damage), balance("AE", pd_ae), balance("Sats", pd_sats)
                        ]},
                        button(pd_refresh, "Refresh balances", "pd_primary"),
                        {frame, pd_node, [{orient, vertical}, {class, "pd_card"}, {spacing, 5},
                                          {show, false}], [
                            {label, [{text, "Local node"}, {align, fill}, {class, "pd_key"}]},
                            {label, pd_services, [{align, fill}, {wrap, true}]},
                            {label, pd_stats, [{align, fill}, {wrap, true}]}
                        ]},
                        button(pd_chat, "ECAI Chat", "pd_action"),
                        button(pd_logout, "Sign out", "pd_action")
                    ]}
                ]}
            ]},
            {label, pd_notice, [{align, fill}, {wrap, true}, {max_width_chars, 30}, {class, "pd_notice"}]}
        ]}
    ]}].

balance(Name, Id) ->
    {frame, [{orient, horizontal}, {spacing, 8}], [
        {label, [{text, Name}, {align, fill}, {class, "pd_key"}]},
        {label, Id, [{hexpand, true}, {align, 'end'}, {wrap, true}, {max_width_chars, 18}]}
    ]}.

button(Id, Label, Class) ->
    {button, Id, [{label, Label}, {class, Class}, {min_height, 52}, {hexpand, true}]}.

css() -> <<
".pd {background:{{bg}};color:{{text}};font-family:{{font}};}
.pd scrolledwindow,.pd viewport {background:transparent;}
.pd .pd_hero {background:{{hero}};padding:15px;border-radius:16px;}
.pd .pd_brand {font-size:{{15px}};font-weight:700;color:{{hero_accent}};}
.pd .pd_title {font-size:{{24px}};font-weight:800;color:{{hero_text}};}
.pd .pd_card {background:{{card}};padding:14px;border-radius:14px;}
.pd .pd_key {font-size:{{14px}};font-weight:700;color:{{muted}};}
.pd .pd_address {font-family:monospace;font-size:{{13px}};color:{{muted}};}
.pd .pd_notice {font-size:{{14px}};padding:6px 16px 12px;color:{{accent_text}};}
.pd entry,.pd button {color:{{text}};background:{{card}};border:1px solid {{border}};
 border-radius:12px;box-shadow:none;text-shadow:none;font-size:{{16px}};padding:4px 10px;}
.pd button {font-weight:600;}
.pd button label {color:inherit;}
.pd button:hover {background:{{hover}};}
.pd button.pd_primary {background:{{accent}};border-color:{{accent}};color:{{on_accent}};}
.pd button.pd_primary:hover {background:{{accent_hover}};}
.pd button:focus-visible,.pd entry:focus-within {outline:2px solid {{focus}};outline-offset:1px;}
.pd button:disabled {background:{{surface}};color:{{muted}};}
">>.
