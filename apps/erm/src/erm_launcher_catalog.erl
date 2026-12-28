%% The native launcher runs in the existing ERM session. Registry names go
%% through the CLI's normal runtime and policy checks, including on phones
%% where no system-wide "erm" executable is installed.
-module(erm_launcher_catalog).
-export([items/2, activate/1, window_icon/1]).

-spec items(desktop | launcher, [{atom(), unicode:chardata(), fun(() -> term())}]) -> [map()].
items(Mode, Shortcuts) ->
    Registered = erm_cli_apps:commands(),
    Pinned = [shortcut(Key, Label, Action) || {Key, Label, Action} <- Shortcuts],
    Own = [native(Name, Description) || {Name, Description} <- Registered,
            visible(Mode, Name)],
    Local = [row(Id, Title, Icon, "", Open) || {Id, Title, Icon, Open} <- utilities()],
    Native = Pinned ++ Own ++ Local,
    %% Prefer native actions over the corresponding XDG wrappers, even for
    %% entries hidden by the phone profile. Keep distinct apps with equal
    %% display names. An XDG label can never supply a native target.
    Reserved = [<<"erm-", (list_to_binary(Name))/binary>> || {Name, _} <- Registered] ++
        [<<"erm-node-unlock">>, <<"erm-phone">>, <<"erm-home">>, <<"ecai-junior-robotics">>],
    unique(Native, #{}) ++ installed(Reserved).

%% Home already owns the desktop. Only the role-filtered phone shortcuts
%% can add its Unlock action. Standalone launchers have no shortcut list.
visible(desktop, "home") -> false;
visible(desktop, "node-unlock") -> false;
visible(launcher, "node-unlock") ->
    case os:getenv("ERM_LAYOUT_PROFILE") of
        "pinephone" -> try erm_phone_bridge:role() =:= owner catch _:_ -> false end;
        _ -> true
    end;
visible(_, _) -> true.

shortcut(Key, Label, Action) ->
    Name = case Key of
        phone_chat -> "chat";
        phone_damage -> "dashboard";
        phone_unlock -> "node-unlock";
        phone_settings -> "phone-settings";
        phone_power -> "phone-power"
    end,
    {_, Icon} = appearance(Name),
    (row(Name, Label, Icon, "", Action))#{shortcut => true}.

native(Name, Description) ->
    {Label, Icon} = appearance(Name),
    Item = row(Name, Label, Icon, Description, {native, Name}),
    case Name of
        "games-ecai" ->
            Keys = maps:get(keywords, Item),
            Item#{search_only => true, keywords := <<Keys/binary, " games ecai">>};
        _ -> Item
    end.

%% Metadata only. A new registry command appears even before an icon is
%% chosen for it. The applications themselves remain owned by erm_cli_apps.
appearance("home") -> {"ECAI Home", "go-home"};
appearance("dashboard") -> {"DamageBDD dashboard", "view-grid"};
appearance("node-unlock") -> {"Unlock DamageBDD node", "changes-prevent"};
appearance("phone-settings") -> {"Power & screen", "preferences-desktop-display"};
appearance("phone-power") -> {"Power menu", "system-shutdown"};
appearance("chat") -> {"ECAI Chat", "chat-message-new"};
appearance("workbench") -> {"ECAI Workbench", "applications-engineering"};
appearance("robotics") -> {"ECAI Robotics Lab", "applications-science"};
appearance("locate") -> {"ECAI Locate", "system-search"};
appearance("lens") -> {"ERM Lens", "camera-video"};
appearance("dj") -> {"ERM DJ", "audio-headphones"};
appearance("games") -> {"ERM Games", "applications-games"};
appearance("games-ecai") -> {"ERM Games - Launch with ECAI", "applications-games"};
appearance("gym") -> {"ERM Gym", "emoji-activities"};
appearance("shop") -> {"ERM Shop", "package-x-generic"};
appearance("appearance") -> {"Theme & Appearance", "preferences-desktop-appearance"};
appearance("packages") -> {"ERM Packages", "system-software-install"};
appearance("player") -> {"ERM Player", "media-playback-start"};
appearance("maps") -> {"ERM Maps", "mark-location"};
appearance("anatomy") -> {"ERM Anatomy", "applications-science"};
appearance("voice") -> {"ERM Voice", "audio-input-microphone"};
appearance(Name) ->
    case lists:keyfind(Name, 1, utilities()) of
        {_, Title, Icon, _} -> {Title, Icon};
        false -> {"ERM " ++ string:titlecase(Name), "application-x-executable"}
    end.

%% These existing GTKGS utilities have local UI entry points only. Keep
%% them off the CLI socket and out of the HTTP application registry.
utilities() ->
    Phone = case os:getenv("ERM_LAYOUT_PROFILE") of
        "pinephone" -> [{"dialer", "Phone", "call-start", fun erm_dialer:show/0}];
        _ -> []
    end,
    Phone ++ [
        {"operator", "ECAI Operator", "applications-system", fun erm_ecai_operator:show/0},
        {"dose", "Dose", "alarm", fun erm_dose:show/0},
        {"volume", "Volume", "audio-volume-high", fun erm_volume:show/0},
        {"zones", "World Clock", "preferences-system-time", fun erm_zones:show/0},
        {"voice-notes", "Voice Notes", "media-record", fun erm_voice_notes:start/0},
        {"share", "Share to ECAI", "document-send", fun erm_share:show/0},
        {"config", "ECAI Configuration", "preferences-system", fun erm_config:show/0},
        {"logs", "Log Viewer", "text-x-generic", fun erm_logview:show/0},
        {"nostr", "NostrMini", "mail-message-new", fun erm_nostr_client:show/0},
        {"drishti", "Drishti Bommai", "face-smile", fun erm_drishti_bommai:start/0}
    ].

row(Name, Label, Icon, Description, Target) ->
    #{id => list_to_binary(Name), label => unicode:characters_to_binary(Label),
      keywords => unicode:characters_to_binary([Label, " erm ", Name, " ", Description]),
      icon => symbolic(Icon), target => Target, shortcut => false}.

unique([], _) -> [];
unique([#{id := Id} = Row | Tail], Seen) ->
    case is_map_key(Id, Seen) of
        true -> unique(Tail, Seen);
        false -> [Row | unique(Tail, Seen#{Id => true})]
    end.

installed(Reserved) ->
    %% A broken desktop database must not prevent access to ERM itself.
    try
        {ok, Apps} = erm_appmenu:items(),
        [#{id => <<"xdg:", Id/binary>>, label => Label, icon => theme_icon(Icon),
           keywords => <<Label/binary, " ", Keywords/binary>>, shortcut => false,
           target => {application, Value}} ||
            #{desktop_id := Id, label := Label, icon := Icon, keywords := Keywords, value := Value} <- Apps,
            Label =/= <<>>, not lists:member(Id, Reserved)]
    catch _:_ -> [] end.

activate({native, Name}) -> erm_cli_apps:open(Name);
activate({application, Value}) -> erm_appmenu:activate(Value);
activate(Action) when is_function(Action, 0) -> Action().

symbolic(Icon) -> iolist_to_binary([Icon, "-symbolic"]).

%% Neither X11 class names nor desktop entries may supply file paths or
%% URLs to GTK. The launcher and the window picker use the same ERM icons.
theme_icon(Name) when is_binary(Name), byte_size(Name) =< 255 ->
    case re:run(Name, <<"\\A[a-zA-Z0-9_][a-zA-Z0-9_.+-]*\\z">>, [{capture, none}]) of
        match -> Name;
        nomatch -> <<"application-x-executable-symbolic">>
    end;
theme_icon(_) -> <<"application-x-executable-symbolic">>.

-spec window_icon(term()) -> binary().
window_icon(Class) ->
    case string:lowercase(theme_icon(Class)) of
        <<"erm_", Rest/binary>> ->
            {_, Icon} = appearance(window_name(Rest)),
            symbolic(Icon);
        Other -> Other
    end.

window_name(<<"pinephone">>) -> "home";
window_name(<<"launcher">>) -> "home";
window_name(<<"phone_dashboard">>) -> "dashboard";
window_name(<<"power">>) -> "phone-settings";
window_name(<<"mpv">>) -> "player";
window_name(<<"ecai_operator">>) -> "operator";
window_name(<<"nostr_client">>) -> "nostr";
window_name(<<"logview">>) -> "logs";
window_name(<<"games_", _/binary>>) -> "games";
window_name(Rest) -> binary_to_list(binary:replace(Rest, <<"_">>, <<"-">>, [global])).
