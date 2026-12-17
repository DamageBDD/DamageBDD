%% XDG FileChooser implementation. The desktop portal owns the public API,
%% validates applications and exports grants. Only its current bus owner may
%% present or close dialogs here.
-module(erm_portal_backend).
-behaviour(gen_server).

-export([start_link/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-ifdef(TEST).
-export([start_link/1]).
-endif.

-define(BUS, <<"org.freedesktop.DBus">>).
-define(BUS_PATH, <<"/org/freedesktop/DBus">>).
-define(FRONT, <<"org.freedesktop.portal.Desktop">>).
-define(NAME, <<"org.freedesktop.impl.portal.desktop.erm">>).
-define(ROOT, <<"/org/freedesktop/portal/desktop">>).
-define(CHOOSER, <<"org.freedesktop.impl.portal.FileChooser">>).
-define(REQUEST, <<"org.freedesktop.impl.portal.Request">>).
-define(PROPS, <<"org.freedesktop.DBus.Properties">>).
-define(INTRO, <<"org.freedesktop.DBus.Introspectable">>).
-define(PEER, <<"org.freedesktop.DBus.Peer">>).
-define(LIMIT, 8).

-record(state, {bus, dialog, owner, active, waiting = []}).

start_link() -> start_link(fun erm_portal_dialog:run/5).
start_link(Dialog) -> gen_server:start_link(?MODULE, Dialog, []).

init(Dialog) ->
    process_flag(trap_exit, true),
    process_flag(sensitive, true),
    {ok, Bus} = erm_panel_dbus:open_link(self()),
    {ok, #state{bus = Bus, dialog = Dialog}}.

handle_call(_, _, S) -> {reply, {error, unsupported}, S}.
handle_cast(_, S) -> {noreply, S}.

%% Subscribe before taking the snapshot, then publish our name. This also
%% handles activation while the frontend itself is still starting up.
handle_info({dbus_ready, Bus, _}, S = #state{bus = Bus}) ->
    Rule = <<"type='signal',sender='org.freedesktop.DBus',path='/org/freedesktop/DBus',"
             "interface='org.freedesktop.DBus',member='NameOwnerChanged',"
             "arg0='org.freedesktop.portal.Desktop'">>,
    bus_call(Bus, <<"AddMatch">>, <<"s">>, [Rule], watch),
    {noreply, S};
handle_info({dbus_reply, watch, {ok, []}}, S) ->
    bus_call(S#state.bus, <<"GetNameOwner">>, <<"s">>, [?FRONT], lookup),
    {noreply, S};
handle_info({dbus_reply, lookup, {ok, [<<$:, _/binary>> = Owner]}}, S) ->
    publish(S#state{owner = Owner});
handle_info({dbus_reply, lookup, {error, {<<"org.freedesktop.DBus.Error.NameHasNoOwner">>, _}}}, S) ->
    publish(S#state{owner = undefined});
handle_info({dbus_reply, claim, {ok, [1]}}, S) ->
    {noreply, S};
handle_info({dbus_reply, _, _}, S) ->
    {stop, {shutdown, registration_failed}, S};
handle_info({dbus, Bus, #{type := signal, sender := ?BUS, path := ?BUS_PATH, interface := ?BUS,
                           member := <<"NameOwnerChanged">>, args := [?FRONT, _, Owner]}},
            S = #state{bus = Bus}) ->
    %% ReleaseName can leave the former owner's connection alive. Finish its
    %% pending calls without sending any selections or showing another dialog.
    [respond(Bus, Msg, {1, #{}}) || {_, Msg, _} <- S#state.waiting],
    S1 = S#state{owner = Owner, waiting = []},
    case S1#state.active of
        undefined -> {noreply, S1};
        {Path, _, _, _} -> {noreply, close(Path, S1)}
    end;
handle_info({dbus, Bus, #{type := call} = Msg}, S = #state{bus = Bus}) ->
    {noreply, dispatch(Msg, S)};
handle_info({dialog_result, Pid, Result}, S = #state{active = {_, _, Pid, _}}) ->
    {noreply, finish(Result, S)};
handle_info({'DOWN', Ref, process, Pid, _}, S = #state{active = {_, _, Pid, Ref}}) ->
    {noreply, finish({2, #{}}, S)};
handle_info({'EXIT', Bus, _}, S = #state{bus = Bus}) ->
    {stop, {shutdown, disconnected}, S};
handle_info(_, S) -> {noreply, S}.

terminate(_, S) -> cancel_active(S).

bus_call(Bus, Member, Sig, Args, Tag) ->
    erm_panel_dbus:call(Bus, ?BUS, ?BUS_PATH, ?BUS, Member, Sig, Args, Tag).

publish(S) ->
    %% DO_NOT_QUEUE. A second backend must never take over on shutdown.
    bus_call(S#state.bus, <<"RequestName">>, <<"su">>, [?NAME, 4], claim),
    {noreply, S}.

dispatch(#{interface := I, sender := From} = Msg, #state{owner = Owner} = S)
  when (I =:= ?CHOOSER orelse I =:= ?REQUEST), From =/= Owner ->
    fail(Msg, <<"AccessDenied">>, S);
dispatch(#{path := ?ROOT, interface := ?CHOOSER, member := Member} = Msg, S) ->
    case Member of
        <<"OpenFile">> -> enqueue(open, Msg, S);
        <<"SaveFile">> -> enqueue(save, Msg, S);
        <<"SaveFiles">> -> enqueue(save_files, Msg, S);
        _ -> fail(Msg, <<"UnknownMethod">>, S)
    end;
dispatch(#{path := ?ROOT} = Msg, S) ->
    meta(?CHOOSER, Msg, S);
dispatch(#{path := Path} = Msg, S) ->
    case exists(Path, S) of
        false -> fail(Msg, <<"UnknownObject">>, S);
        true ->
            case Msg of
                #{interface := ?REQUEST, member := <<"Close">>, signature := <<>>} ->
                    erm_panel_dbus:reply(S#state.bus, Msg, <<>>, []),
                    close(Path, S);
                _ -> meta(?REQUEST, Msg, S)
            end
    end.

exists(Path, #state{active = {Path, _, _, _}}) -> true;
exists(Path, #state{waiting = Waiting}) -> lists:keymember(Path, 1, Waiting).

enqueue(Method, #{signature := <<"osssa{sv}">>,
                  args := [<<"/org/freedesktop/portal/desktop/request/", _, _/binary>> = Path
                           | Args]} = Msg, S = #state{waiting = Waiting, bus = Bus}) ->
    case exists(Path, S) of
        true -> fail(Msg, <<"InvalidArgs">>, S);
        false when length(Waiting) >= ?LIMIT - 1 ->
            respond(Bus, Msg, {2, #{}}),
            S;
        false ->
            Call = {Path, maps:with([sender, serial, flags], Msg), [Method | Args]},
            erm_panel_dbus:signal(Bus, Path, ?REQUEST, <<"Created">>, <<>>, []),
            next(S#state{waiting = Waiting ++ [Call]})
    end;
enqueue(_, Msg, S) -> fail(Msg, <<"InvalidArgs">>, S).

%% One focused dialog at a time. Queued requests are already exported so
%% Close works even before their dialogs are shown.
next(S = #state{active = undefined, waiting = [{Path, Msg, Args} | Rest], dialog = Dialog}) ->
    Parent = self(),
    {Pid, Ref} = spawn_opt(fun() ->
        process_flag(sensitive, true),
        Result = try apply(Dialog, Args) of
            {0, Results} when is_map(Results) -> {0, Results};
            {1, _} -> {1, #{}};
            _ -> {2, #{}}
        catch _:_ -> {2, #{}}
        end,
        Parent ! {dialog_result, self(), Result}
    end, [link, monitor]),
    S#state{active = {Path, Msg, Pid, Ref}, waiting = Rest};
next(S) -> S.

finish(Result, S = #state{active = {_, Msg, _, Ref}}) ->
    demonitor(Ref, [flush]),
    respond(S#state.bus, Msg, Result),
    next(S#state{active = undefined}).

close(Path, S = #state{active = {Path, _, _, _}}) ->
    cancel_active(S),
    finish({1, #{}}, S);
close(Path, S = #state{waiting = Waiting}) ->
    {value, {_, Msg, _}, Rest} = lists:keytake(Path, 1, Waiting),
    respond(S#state.bus, Msg, {1, #{}}),
    S#state{waiting = Rest}.

cancel_active(#state{active = undefined}) -> ok;
cancel_active(#state{active = {_, _, Pid, _}}) -> exit(Pid, kill).

respond(Bus, Msg, {Code, Results}) ->
    erm_panel_dbus:reply(Bus, Msg, <<"ua{sv}">>, [Code, Results]).

fail(Msg, Name, S) ->
    erm_panel_dbus:error_reply(S#state.bus, Msg, <<"org.freedesktop.DBus.Error.", Name/binary>>, Name),
    S.

meta(Object, #{interface := I, member := Member, signature := Sig, args := Args} = Msg, S) ->
    case {I, Member, Sig, Args} of
        {?INTRO, <<"Introspect">>, <<>>, []} ->
            erm_panel_dbus:reply(S#state.bus, Msg, <<"s">>, [introspect(Object)]);
        {?PEER, <<"Ping">>, <<>>, []} ->
            erm_panel_dbus:reply(S#state.bus, Msg, <<>>, []);
        {?PROPS, <<"GetAll">>, <<"s">>, [Target]} ->
            Props = case Target of
                Object -> #{<<"version">> => version(Object)};
                _ -> #{}
            end,
            erm_panel_dbus:reply(S#state.bus, Msg, <<"a{sv}">>, [Props]);
        {?PROPS, <<"Get">>, <<"ss">>, [Object, <<"version">>]} ->
            erm_panel_dbus:reply(S#state.bus, Msg, <<"v">>, [version(Object)]);
        {?PROPS, <<"Get">>, _, _} -> fail(Msg, <<"UnknownProperty">>, S);
        {?PROPS, <<"Set">>, _, _} -> fail(Msg, <<"PropertyReadOnly">>, S);
        _ -> fail(Msg, <<"UnknownMethod">>, S)
    end,
    S.

version(?CHOOSER) -> {<<"u">>, 4};
version(?REQUEST) -> {<<"u">>, 2}.

introspect(Object) ->
    Methods = case Object of
        ?CHOOSER -> [chooser_method(M) || M <- ["OpenFile", "SaveFile", "SaveFiles"]];
        ?REQUEST -> "<method name='Close'/><signal name='Created'/>"
    end,
    iolist_to_binary([
        "<node><interface name='", Object, "'>", Methods,
        "<property name='version' type='u' access='read'/></interface>",
        "<interface name='", ?INTRO, "'><method name='Introspect'>"
        "<arg type='s' direction='out'/></method></interface>",
        "<interface name='", ?PEER, "'><method name='Ping'/></interface>",
        "<interface name='", ?PROPS, "'>"
        "<method name='Get'><arg type='s'/><arg type='s'/><arg type='v' direction='out'/></method>"
        "<method name='GetAll'><arg type='s'/><arg type='a{sv}' direction='out'/></method>"
        "<method name='Set'><arg type='s'/><arg type='s'/><arg type='v'/></method>"
        "</interface></node>"
    ]).

chooser_method(Name) ->
    ["<method name='", Name, "'>"
     "<arg name='handle' type='o'/><arg name='app_id' type='s'/>"
     "<arg name='parent_window' type='s'/><arg name='title' type='s'/>"
     "<arg name='options' type='a{sv}'/>"
     "<arg name='response' type='u' direction='out'/>"
     "<arg name='results' type='a{sv}' direction='out'/></method>"].
