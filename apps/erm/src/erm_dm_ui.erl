%%% GTKGS account chooser. The greetd helper owns the native verification
%%% window and all credential input. Only selection and status reach this UI.
-module(erm_dm_ui).
-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-define(PHONE_LOGO, "/usr/share/plymouth/themes/erm-pinephone/logo.png").

-export([start_link/0, show/0, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
show() -> gen_server:call(?MODULE, show, 10000).
status() -> gen_server:call(?MODULE, status).

init([]) ->
    {ok, #{window => undefined, users => [], sessions => [], user => undefined,
           session => undefined, phase => idle, advanced => false,
           message => <<"Choose your account to sign in or resume a desktop.">>, tone => neutral}}.

handle_call(show, _, S = #{window := undefined}) ->
    S1 = build(S),
    case maps:get(window, S1) of
        undefined -> {reply, {error, ui_unavailable}, S1};
        _ -> {reply, ok, S1}
    end;
handle_call(show, From, S) ->
    case safe(fun() -> gtkgs:config(dm_window, [{map, true}]) end) of
        ok -> {reply, ok, S};
        _ -> handle_call(show, From, S#{window => undefined})
    end;
handle_call(status, _, S) -> {reply, S, S};
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.

handle_cast(_, S) -> {noreply, S}.

handle_info({erm_dm_auth, Event}, S) ->
    {noreply, update(S, authentication(Event, S))};
handle_info({gtkgs, dm_users, select, _, Args}, S = #{phase := idle}) ->
    {noreply, choose(user, Args, S)};
handle_info({gtkgs, dm_sessions, select, _, Args}, S = #{phase := idle, advanced := true}) ->
    {noreply, choose(session, Args, S)};
handle_info({gtkgs, dm_options, click, _, _}, S = #{phase := idle, advanced := Open}) ->
    {noreply, update(S, S#{advanced => not Open})};
handle_info({gtkgs, dm_login, click, _, _}, S = #{phase := idle}) ->
    S1 = case ready(S) of
        false -> selection_status(S);
        true ->
            case erm_dm:login() of
                {ok, authenticating} -> authentication(authenticating, S#{advanced => false});
                {ok, resumed} ->
                    _ = gtkgs:config(dm_users, [{selected_index, -1}]),
                    selection_status(S#{user => undefined, advanced => false});
                {error, {switch_session, _} = Reason} -> failure(Reason, S);
                {error, busy} -> restore_auth(erm_dm_auth:status(), S);
                _ -> notice(S, error, <<"Sign-in is unavailable. Please try again.">>)
            end
    end,
    {noreply, update(S, S1)};
handle_info({gtkgs, dm_cancel, click, _, _}, S = #{phase := Phase})
  when Phase =:= prompting; Phase =:= authenticating ->
    S1 = case erm_dm:cancel() of
        ok -> authentication(cancelling, S);
        {error, session_starting} -> authentication(accepted, S)
    end,
    {noreply, update(S, S1)};
handle_info({gtkgs, Id, click, _, _}, S = #{phase := idle, advanced := true})
  when Id =:= dm_reboot; Id =:= dm_power ->
    case erm_dm_config:pinephone() of
        true ->
            Action = case Id of dm_reboot -> reboot; dm_power -> poweroff end,
            _ = erm_phone_power_ui:show({confirm, Action}, greeter),
            {noreply, S};
        false -> {noreply, update(S, power(Id, S))}
    end;
handle_info({gtkgs, dm_window, hidden, _, _}, S) ->
    _ = safe(fun() -> gtkgs:config(dm_window, [{map, true}]) end),
    {noreply, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, _) -> ok.
code_change(_, S, _) -> {ok, S}.

build(S) ->
    case {erm_dm_users:list(), erm_dm_sessions:list()} of
        {{ok, Users}, {ok, Sessions}} ->
            S1 = restore_auth(erm_dm_auth:status(), S#{users => Users, sessions => Sessions}),
            _ = safe(fun() -> gtkgs:set_stylesheet(erm_dm, stylesheet()) end),
            Arrival = phone_arrival(S1),
            case safe(fun() -> gtkgs:create_tree(gtkgs:server(), tree(S1, Arrival)) end) of
                {ok, [W]} ->
                    reveal_chooser(Arrival),
                    ok = gtkgs:config(dm_window, [{map, true}]),
                    S1#{window => W, arrival => Arrival};
                Error ->
                    ?LOG_WARNING("ERM greeter could not create the account chooser: ~p", [Error]),
                    S
            end;
        Error ->
            ?LOG_WARNING("ERM greeter could not load accounts or sessions: ~p", [Error]),
            S
    end.

restore_auth(#{user := User, session := Session, phase := Phase, last_error := Error}, S) ->
    Selected = S#{user => User, session => Session},
    case {Phase, Error} of
        {idle, undefined} -> selection_status(Selected#{phase => idle});
        {idle, Reason} -> authentication({idle, Reason}, Selected);
        {failed, Reason} -> authentication(Reason, Selected);
        {prompting, _} -> authentication(prompt, Selected);
        _ -> authentication(Phase, Selected)
    end.

%% The phone launcher sets GDK_SCALE=2. Use Plymouth's 256x300 asset at
%% physical size. Only the account chooser fades over this opaque backdrop.
phone_arrival(#{phase := idle}) ->
    erm_dm_config:pinephone() andalso filelib:is_regular(?PHONE_LOGO) andalso
        safe(fun() ->
            gtkgs:set_stylesheet(erm_dm_boot,
                <<".erm-dm.dm-phone .dm-boot { background-color: #f1f5f1;"
                  " background-image: url(\"file://" ?PHONE_LOGO "\");"
                  " background-size: 128px 150px; background-position: center;"
                  " background-repeat: no-repeat; }"
                  ".erm-dm.dm-phone .dm-cover { background-color: #f1f5f1; }">>)
        end) =:= ok;
phone_arrival(_) -> false.

chooser(true, {scrolled, dm_view, Props, Children}) ->
    {frame, dm_boot, [{class, 'dm-boot'}, {expand, true}], [
        {motion, dm_arrival, [{expand, true}], [
            {scrolled, dm_view, [{class, 'dm-cover'} | Props], Children}
        ]}
    ]};
chooser(false, View) -> View.

reveal_chooser(true) ->
    %% Queue before mapping. One native sequence leaves the chooser fully
    %% visible on unsupported backends and when reduced motion is enabled.
    _ = safe(fun() ->
        gtkgs_motion:sequence(dm_arrival, [#{duration => 0, to => #{opacity => 0.0}},
                                           #{duration => 240, to => #{opacity => 1.0}}])
    end),
    ok;
reveal_chooser(false) -> ok.

tree(S = #{users := Users, sessions := Sessions}, Arrival) ->
    P = properties(S),
    {Width, Height, Margin, Spacing, RowHeight, OptionsAlign, Class, Role} =
        case erm_dm_config:pinephone() of
            true -> {360, 720, 10, 12, 54, fill, "erm-dm dm-phone",
                     [{window_role, "erm-phone-greeter"}]};
            false -> {422, 325 + 43 * min(3, max(1, length(Users))),
                      18, 16, 43, start, 'erm-dm', []}
        end,
    AccountList = listbox(dm_users, [account_label(U) || U <- Users],
        index_of(maps:get(user, S), username, Users), 3, RowHeight, P),
    SessionsList = listbox(dm_sessions, [maps:get(label, X) || X <- Sessions],
        index_of(maps:get(session, S), id, Sessions), 2, RowHeight, P),
    [{window, dm_window, [{title, "ERM Sign In"}, {class, Class}, {map, false},
                          {width, Width}, {height, Height},
                          {min_width, 265}, {min_height, 200} | Role], [
        chooser(Arrival, {scrolled, dm_view, [{orient, vertical}, {expand, true}, {hscroll, never}], [
            {frame, dm_root, [{orient, vertical}, {spacing, Spacing}, {margin, Margin},
                              {class, 'dm-card'}, {vexpand, true}, {valign, center}], [
                {frame, dm_header, [{orient, vertical}, {spacing, 3}], [
                    {label, dm_brand, [{text, "ERM"}, {class, 'dm-brand'}, {align, start}]},
                    {label, dm_title, [{text, "Welcome"}, {class, 'dm-title'}, {align, start}]}
                ]},
                {frame, dm_accounts, [{orient, vertical}, {spacing, 6}], [
                    {label, dm_accounts_title, [{text, "Account"}, {class, 'dm-caption'}, {align, start}]},
                    AccountList
                ]},
                {frame, dm_signin, [{orient, vertical}, {spacing, 8}], [
                    {motion, dm_feedback, [], [
                        {label, dm_status, [{align, fill}, {wrap, true} | maps:get(dm_status, P)]}
                    ]},
                    {button, dm_login, [{label, "Sign in"}, {class, 'dm-primary'} | maps:get(dm_login, P)]},
                    {button, dm_cancel, [{label, "Cancel sign-in"}, {class, 'dm-quiet'} | maps:get(dm_cancel, P)]}
                ]},
                {frame, dm_settings, [{orient, vertical}, {spacing, 6}], [
                    {button, dm_options, [{class, 'dm-disclosure'}, {align, OptionsAlign} | maps:get(dm_options, P)]},
                    {motion, dm_advanced, maps:get(dm_advanced, P), [
                        {frame, dm_advanced_content, [{orient, vertical}, {spacing, 6}], [
                            {label, dm_session_title, [{text, "Desktop session"},
                                {class, 'dm-caption'}, {align, start}]},
                            SessionsList,
                            {frame, dm_power_actions, [{orient, horizontal}, {spacing, 8},
                                {homogeneous, true}], [
                                {button, dm_reboot, [{label, "Restart"}, {class, 'dm-quiet'}]},
                                {button, dm_power, [{label, "Power off"}, {class, 'dm-quiet'}]}
                            ]}
                        ]}
                    ]}
                ]}
            ]}
        ]})
    ]}].

listbox(Name, Items, Selected, MaxRows, RowHeight, Props) ->
    {listbox, Name, [{items, Items}, {selection, single}, {selected_index, Selected},
                     {hscroll, never}, {min_height, min(MaxRows, max(1, length(Items))) * RowHeight},
                     {class, 'dm-choices'} | maps:get(Name, Props)]}.

account_label(#{username := User, display_name := Name}) when Name =/= User, Name =/= <<>> ->
    <<Name/binary, " (", User/binary, ")">>;
account_label(#{username := User}) -> User.

index_of(Id, Key, Entries) -> index_of(Id, Key, Entries, 0).
index_of(Id, Key, [Entry | Rest], Index) ->
    case maps:get(Key, Entry) of
        Id -> Index;
        _ -> index_of(Id, Key, Rest, Index + 1)
    end;
index_of(_, _, [], _) -> -1.

choose(Kind, #{index := Index, text := Text}, S) ->
    choose(Kind, [Index, Text, true], S);
choose(Kind, [Index, Text, true | _], S) when is_integer(Index), Index >= 0 ->
    Entries = case Kind of user -> maps:get(users, S); session -> maps:get(sessions, S) end,
    case Index < length(Entries) of
        false -> S;
        true ->
            Entry = lists:nth(Index + 1, Entries),
            select(Kind, Entry, Text, S)
    end;
choose(_, _, S) -> S.

select(user, Entry, Label, S) ->
    User = maps:get(username, Entry),
    case account_label(Entry) =:= Label andalso erm_dm:select_user(User) =:= ok of
        true -> update(S, selection_status(S#{user => User}));
        false -> restore_selection(dm_users, username, users, user, S)
    end;
select(session, #{label := Label, id := Id}, Label, S) ->
    case erm_dm:select_session(Id) of
        ok -> update(S, selection_status(S#{session => Id}));
        _ -> restore_selection(dm_sessions, id, sessions, session, S)
    end;
select(session, _, _, S) -> restore_selection(dm_sessions, id, sessions, session, S).

restore_selection(Widget, Key, Entries, Selection, S) ->
    Index = index_of(maps:get(Selection, S), Key, maps:get(Entries, S)),
    _ = gtkgs:config(Widget, [{selected_index, Index}]),
    update(S, notice(S, error, <<"That selection is unavailable. Choose another.">>)).

ready(#{user := U, session := Id}) -> is_binary(U) andalso is_binary(Id).
selection_status(S = #{users := []}) ->
    notice(S, error, <<"No sign-in accounts are available. Contact your administrator.">>);
selection_status(S = #{sessions := []}) ->
    notice(S, error, <<"No desktop sessions are configured. Contact your administrator.">>);
selection_status(S = #{user := undefined}) -> notice(S, neutral, <<"Choose your account to sign in or resume a desktop.">>);
selection_status(S = #{session := undefined}) ->
    notice(S, neutral, <<"Choose a desktop session under Session & power.">>);
selection_status(S) -> notice(S, ready, <<"Ready to sign in.">>).

authentication(prompt, S) -> notice(S#{phase => prompting}, neutral, <<"Continue in the verification window.">>);
authentication(authenticating, S) -> notice(S#{phase => authenticating}, neutral, <<"Verifying your sign-in...">>);
authentication(accepted, S) -> notice(S#{phase => accepted}, ready, <<"Opening your desktop...">>);
authentication(cancelling, S) -> notice(S#{phase => cancelling}, neutral, <<"Cancelling sign-in...">>);
authentication(cancelled, S) -> authentication(cancelling, S);
authentication({idle, cancelled}, S) ->
    notice(S#{phase => idle}, neutral, <<"Sign-in cancelled. You can try again.">>);
authentication({idle, Reason}, S) -> failure(Reason, S#{phase => idle});
authentication(Reason, S) -> failure(Reason, S#{phase => failed}).

failure({switch_session, desktop_already_open}, S) ->
    notice(S, error, <<"This account already has an open desktop. Choose Switch user in its exit menu to make it available here.">>);
failure({switch_session, _}, S) ->
    notice(S, error, <<"Could not check or switch desktops. Please try again.">>);
failure(auth_failed, S) ->
    notice(S, error, <<"Sign-in failed. Check your details and try again.">>);
failure(_, S) -> notice(S, error, <<"Sign-in was interrupted. Please try again.">>).

power(dm_power, S) ->
    case erm_dm:poweroff() of
        {ok, _} -> notice(S, neutral, <<"Shutting down...">>);
        _ -> notice(S, error, <<"Power off is unavailable. You can still sign in.">>)
    end;
power(dm_reboot, S) ->
    case erm_dm:reboot() of
        {ok, _} -> notice(S, neutral, <<"Restarting...">>);
        _ -> notice(S, error, <<"Restart is unavailable. You can still sign in.">>)
    end.

notice(S, Tone, Message) -> S#{tone => Tone, message => Message}.

properties(S = #{phase := Phase, advanced := Open, tone := Tone, message := Message}) ->
    Idle = Phase =:= idle,
    CanCancel = Phase =:= prompting orelse Phase =:= authenticating,
    OptionsLabel = case Open of true -> "Hide session & power"; false -> "Session & power  ▾" end,
    StatusClass = case Tone of error -> "dm-status dm-error"; ready -> "dm-status dm-ready"; neutral -> "dm-status" end,
    #{dm_users => [{enable, Idle}], dm_sessions => [{enable, Idle}],
      dm_login => [{enable, Idle andalso ready(S)}], dm_cancel => [{map, CanCancel}],
      dm_options => [{enable, Idle}, {label, OptionsLabel}], dm_advanced => [{map, Open}],
      dm_status => [{text, Message}, {classes, StatusClass}]}.

update(S, New) ->
    %% Only a successful StartSession hides the chooser. Keep its allocation
    %% intact so the logo remains centered as the greeter shuts down.
    case {maps:get(arrival, S, false), maps:get(phase, S), maps:get(phase, New)} of
        {true, accepted, accepted} -> ok;
        {true, _, accepted} ->
            _ = safe(fun() -> gtkgs_motion:set(dm_arrival, #{opacity => 0.0}) end);
        {true, accepted, _} -> reveal_chooser(true);
        _ -> ok
    end,
    OldProps = properties(S),
    maps:foreach(fun(Id, Props) ->
        case maps:get(Id, OldProps) of
            Props -> ok;
            _ -> _ = safe(fun() -> gtkgs:config(Id, Props) end)
        end
    end, properties(New)),
    case {maps:get(advanced, S), maps:get(advanced, New)} of
        {false, true} ->
            fade_in(dm_advanced),
            _ = safe(fun() -> gtkgs:config(dm_view, [{scroll_end, true}]) end);
        {true, false} ->
            _ = safe(fun() -> gtkgs:config(dm_view, [{scroll_y, 0}]) end);
        _ -> ok
    end,
    case maps:get(message, New) =/= maps:get(message, S) of
        true -> fade_in(dm_feedback);
        false -> ok
    end,
    New.

fade_in(Stage) ->
    %% A single target on the GTK frame clock. The backend jumps to the final
    %% value when GTK animations are disabled or ERM reduced motion is set.
    _ = safe(fun() ->
        gtkgs_motion:sequence(Stage, [#{duration => 0, to => #{opacity => 0.78}},
                                      #{duration => 130, to => #{opacity => 1.0}}])
    end),
    ok.

stylesheet() ->
    <<".erm-dm { background-color: #f1f5f1; color: #18332e; }"
      ".erm-dm .dm-card { background-color: #fff; border: 1px solid #cadbd2;"
      " border-radius: 18px; padding: 22px; box-shadow: 0 3px 12px alpha(#18332e,0.07); }"
      ".erm-dm .dm-brand { font-size: 12px; font-weight: 800; letter-spacing: 2px; color: #146552; }"
      ".erm-dm .dm-title { font-size: 29px; font-weight: 700; color: #18332e; }"
      ".erm-dm .dm-caption { font-size: 13px; font-weight: 600; color: #435d53; }"
      ".erm-dm .dm-status { font-size: 14px; color: #4d645c; }"
      ".erm-dm .dm-status.dm-error { color: #923624; }"
      ".erm-dm .dm-status.dm-ready { color: #146552; }"
      ".erm-dm scrolledwindow.dm-choices { border: 1px solid #b9cfc6; border-radius: 10px; }"
      ".erm-dm list.dm-choices { background-color: #f7faf8; border-radius: 9px; }"
      ".erm-dm .dm-choices row { color: #18332e; border-radius: 8px; min-height: 40px; }"
      ".erm-dm .dm-choices row:selected { background-color: #d5eae0; color: #103f34; }"
      ".erm-dm button { min-height: 36px; border-radius: 10px; padding: 2px 12px;"
      " background-image: none; box-shadow: none; text-shadow: none; }"
      ".erm-dm .dm-primary { background-color: #146552; color: white; border: 1px solid #146552; font-weight: 700; }"
      ".erm-dm .dm-primary:hover { background-color: #104f40; }"
      ".erm-dm .dm-primary:disabled { background-color: #e4ebe7; color: #52625b; border-color: #d4dfd8; }"
      ".erm-dm .dm-quiet { color: #244a3c; background-color: #f1f5f1; border: 1px solid #c9d7ce; }"
      ".erm-dm .dm-disclosure { color: #45675a; font-size: 13px; padding: 0 5px;"
      " background-color: transparent; border: 1px solid transparent; }"
      ".erm-dm .dm-quiet:hover, .erm-dm .dm-disclosure:hover { background-color: #e7efe9; }"
      ".erm-dm button:focus-visible, .erm-dm row:focus-visible { outline: 2px solid #146552; outline-offset: 1px; }"
      ".erm-dm.dm-phone .dm-card { padding: 14px; }"
      ".erm-dm.dm-phone .dm-choices row, .erm-dm.dm-phone button { min-height: 48px; font-size: 16px; }"
      ".erm-dm.dm-phone .dm-disclosure { min-height: 48px; font-size: 15px; }">>.

safe(F) -> try F() catch C:R -> {error, {C, R}} end.
