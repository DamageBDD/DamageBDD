%%% StatusNotifier host for the desktop panel. One session-bus connection,
%%% even with several monitors. Join an existing KDE watcher, or queue for
%%% its name and serve the watcher interface when we're the primary owner.
-module(erm_panel_sni).
-behaviour(gen_server).

-export([start_link/0, subscribe/0, action/4, click/2]).
-export([init/1, handle_info/2, handle_call/3, handle_cast/2, terminate/2]).

-ifdef(TEST).
-export([endpoint/1, icon/2, menu_rows/3]).
-endif.

-define(BUS, <<"org.freedesktop.DBus">>).
-define(PROPS, <<"org.freedesktop.DBus.Properties">>).
-define(WATCH, <<"org.kde.StatusNotifierWatcher">>).
-define(ROOT, <<"/StatusNotifierWatcher">>).
-define(ITEM, <<"org.kde.StatusNotifierItem">>).
-define(MENU, <<"com.canonical.dbusmenu">>).
-define(REGISTERED, <<"RegisteredStatusNotifierItems">>).

-record(state, {
    conn, unique, host, watcher,
    hosts = #{}, items = #{}, subscribers = #{}
}).
-record(item, {
    key, service, owner, path,
    view, menu, menu_only = false,
    pending = undefined, dirty = false
}).

start_link() -> gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).
subscribe() -> gen_server:call(?MODULE, subscribe).
action(Id, Action, X, Y) -> gen_server:cast(?MODULE, {action, Id, Action, X, Y}).
click(Id, MenuId) -> gen_server:cast(?MODULE, {click, Id, MenuId}).

init([]) ->
    process_flag(trap_exit, true),
    self() ! connect,
    {ok, #state{host = iolist_to_binary(["org.kde.StatusNotifierHost-", os:getpid()])}}.

handle_call(subscribe, {Pid, _}, #state{subscribers = Subs} = S) ->
    Pid ! snapshot(S),
    case maps:is_key(Pid, Subs) of
        true -> {reply, ok, S};
        false -> {reply, ok, S#state{subscribers = Subs#{Pid => monitor(process, Pid)}}}
    end;
handle_call(_, _, S) -> {reply, {error, unsupported_call}, S}.

handle_cast({action, Key, What, X, Y}, S)
  when is_integer(X), is_integer(Y), abs(X) < 2147483648, abs(Y) < 2147483648 ->
    case maps:get(Key, S#state.items, undefined) of
        #item{view = View} = I when is_map(View) -> action(S, I, What, X, Y);
        _ -> ok
    end,
    {noreply, S};
handle_cast({click, Key, Id}, S) when is_integer(Id) ->
    case maps:get(Key, S#state.items, undefined) of
        #item{menu = Path, owner = Owner, view = View} when is_binary(Path), is_map(View) ->
            Time = erlang:system_time(millisecond) band 16#ffffffff,
            call(S, Owner, Path, ?MENU, <<"Event">>, <<"isvu">>,
                 [Id, <<"clicked">>, {<<"i">>, 0}, Time], ignore);
        _ -> ok
    end,
    {noreply, S};
handle_cast(_, S) -> {noreply, S}.

handle_info(connect, #state{conn = undefined} = S) ->
    case erm_panel_dbus:open_link(self()) of
        {ok, Pid} -> {noreply, S#state{conn = Pid}};
        _ -> {noreply, reconnect(S)}
    end;
handle_info({dbus_ready, Pid, Unique}, #state{conn = Pid} = S) ->
    lists:foreach(fun(Rule) -> bus(S, <<"AddMatch">>, <<"s">>, [Rule], ignore) end, [
        <<"type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged'">>,
        <<"type='signal',interface='org.kde.StatusNotifierWatcher'">>,
        <<"type='signal',interface='org.kde.StatusNotifierItem'">>,
        <<"type='signal',interface='org.freedesktop.DBus.Properties',"
          "member='PropertiesChanged',arg0='org.kde.StatusNotifierItem'">>
    ]),
    bus(S, <<"RequestName">>, <<"su">>, [S#state.host, 4], ignore),
    bus(S, <<"RequestName">>, <<"su">>, [?WATCH, 0], ignore),
    bus(S, <<"GetNameOwner">>, <<"s">>, [?WATCH], watcher),
    {noreply, S#state{unique = Unique}};
handle_info({dbus, Pid, #{type := signal} = Msg}, #state{conn = Pid} = S) ->
    {noreply, signal(Msg, S)};
handle_info({dbus, Pid, #{type := call} = Msg}, #state{conn = Pid} = S) ->
    serve(Msg, S),
    {noreply, S};
handle_info({dbus_reply, {Pid, Tag}, Reply}, #state{conn = Pid} = S) ->
    {noreply, result(Tag, Reply, S)};
handle_info({'EXIT', Pid, _}, #state{conn = Pid} = S) ->
    {noreply, reconnect(S)};
handle_info({'DOWN', _, process, Pid, _}, #state{subscribers = Subs} = S) ->
    {noreply, S#state{subscribers = maps:remove(Pid, Subs)}};
handle_info(_, S) -> {noreply, S}.

terminate(_, #state{conn = Pid}) when is_pid(Pid) -> exit(Pid, shutdown), ok;
terminate(_, _) -> ok.

reconnect(S) ->
    erlang:send_after(5000, self(), connect),
    update(S#state{conn = undefined, unique = undefined, watcher = undefined,
                   hosts = #{}, items = #{}}).

bus(S, Method, Sig, Args, Tag) ->
    call(S, ?BUS, <<"/org/freedesktop/DBus">>, ?BUS, Method, Sig, Args, Tag).

call(#state{conn = Pid}, Dest, Path, Interface, Method, Sig, Args, Tag) ->
    erm_panel_dbus:call(Pid, Dest, Path, Interface, Method, Sig, Args, {Pid, Tag}).

snapshot(S) ->
    {panel_items, [V || {_, #item{view = V}} <- lists:sort(maps:to_list(S#state.items)), is_map(V)]}.

broadcast(S, Msg) -> maps:foreach(fun(Pid, _) -> Pid ! Msg end, S#state.subscribers).
update(S) -> broadcast(S, snapshot(S)), S.

%% Monitor only the current watcher, and send calls to unique service owners.
%% Never dispatch an old icon's action to a replacement using the same name.
watch(Who, #state{watcher = Who} = S) -> S;
watch(Who, S) ->
    Next = update(S#state{watcher = Who, items = #{}, hosts = #{}}),
    case Who of
        undefined -> Next;
        _ when Who =:= S#state.unique ->
            announce(Next, <<"StatusNotifierHostRegistered">>, <<>>, []),
            Next#state{hosts = #{S#state.host => Who}};
        _ ->
            call(S, Who, ?ROOT, ?WATCH, <<"RegisterStatusNotifierHost">>, <<"s">>,
                 [S#state.host], ignore),
            call(S, Who, ?ROOT, ?PROPS, <<"Get">>, <<"ss">>, [?WATCH, ?REGISTERED], {existing, Who}),
            Next
    end.

signal(#{sender := ?BUS, interface := ?BUS, member := <<"NameOwnerChanged">>,
         args := [?WATCH, _, New]}, S) ->
    watch(case New of <<>> -> undefined; _ -> New end, S);
signal(#{sender := ?BUS, interface := ?BUS, member := <<"NameOwnerChanged">>,
         args := [Name, Old, _]}, S) when Old =/= <<>> ->
    Drop = [K || {K, #item{service = N, owner = O}} <- maps:to_list(S#state.items),
                  N =:= Name orelse O =:= Name],
    Hosts = maps:filter(fun(N, O) -> N =/= Name andalso O =/= Name end, S#state.hosts),
    case map_size(Hosts) < map_size(S#state.hosts) of
        true -> announce(S, <<"StatusNotifierHostUnregistered">>, <<>>, []);
        false -> ok
    end,
    lists:foldl(fun remove/2, S#state{hosts = Hosts}, Drop);
signal(#{sender := Sender, interface := ?WATCH, path := ?ROOT,
         member := Event, args := [Key]}, #state{watcher = Sender} = S)
  when Sender =/= S#state.unique ->
    case Event of
        <<"StatusNotifierItemRegistered">> -> follow(Key, S);
        <<"StatusNotifierItemUnregistered">> ->
            case endpoint(Key) of
                {Service, Path} -> remove(<<Service/binary, Path/binary>>, S);
                error -> S
            end;
        _ -> S
    end;
signal(#{sender := Owner, path := Path, interface := Iface}, S)
  when Iface =:= ?ITEM; Iface =:= ?PROPS ->
    Items = maps:map(fun
        (_, #item{owner = O, path = P} = I) when O =:= Owner, P =:= Path -> refresh(S, I);
        (_, I) -> I
    end, S#state.items),
    S#state{items = Items};
signal(_, S) -> S.

%% Export the watcher properties and registration methods when we own it.
serve(#{interface := <<"org.freedesktop.DBus.Peer">>, member := <<"Ping">>} = M, S) ->
    reply(S, M, <<>>, []);
serve(#{path := ?ROOT, interface := I, member := Method, args := Args} = M,
      #state{watcher = W, unique = W} = S) when is_binary(W) ->
    case {I, Method, Args} of
        {<<"org.freedesktop.DBus.Introspectable">>, <<"Introspect">>, []} ->
            reply(S, M, <<"s">>, [xml()]);
        {?WATCH, <<"RegisterStatusNotifierItem">>, [<<"/", _/binary>> = Path]} ->
            Sender = maps:get(sender, M),
            resolve(item, <<Sender/binary, Path/binary>>, M, S);
        {?WATCH, <<"RegisterStatusNotifierItem">>, [Service]} ->
            resolve(item, Service, M, S);
        {?WATCH, <<"RegisterStatusNotifierHost">>, [Host]} ->
            resolve(host, Host, M, S);
        {?PROPS, <<"GetAll">>, [?WATCH]} ->
            reply(S, M, <<"a{sv}">>, [properties(S)]);
        {?PROPS, <<"Get">>, [?WATCH, Name]} ->
            case maps:find(Name, properties(S)) of
                {ok, Value} -> reply(S, M, <<"v">>, [Value]);
                error -> reject(S, M, <<"UnknownProperty">>)
            end;
        _ -> reject(S, M, <<"UnknownMethod">>)
    end;
serve(M, S) -> reject(S, M, <<"UnknownMethod">>).

properties(S) ->
    #{?REGISTERED => {<<"as">>, lists:sort(maps:keys(S#state.items))},
      <<"IsStatusNotifierHostRegistered">> => {<<"b">>, true},
      <<"ProtocolVersion">> => {<<"i">>, 0}}.

reply(S, Msg, Sig, Args) -> erm_panel_dbus:reply(S#state.conn, Msg, Sig, Args).
reject(S, Msg, Error) ->
    erm_panel_dbus:error_reply(S#state.conn, Msg, <<"org.freedesktop.DBus.Error.", Error/binary>>, Error).

announce(#state{conn = C, watcher = W, unique = W}, Member, Sig, Args) ->
    erm_panel_dbus:signal(C, ?ROOT, ?WATCH, Member, Sig, Args);
announce(_, _, _, _) -> ok.

changed(#state{conn = C, watcher = W, unique = W} = S, Event, Key) ->
    announce(S, Event, <<"s">>, [Key]),
    erm_panel_dbus:signal(C, ?ROOT, ?PROPS, <<"PropertiesChanged">>, <<"sa{sv}as">>,
                          [?WATCH, maps:with([?REGISTERED], properties(S)), []]);
changed(_, _, _) -> ok.

endpoint(Key) when is_binary(Key), byte_size(Key) =< 1024 ->
    {Service, Path} = case binary:split(Key, <<"/">>) of
        [Name] -> {Name, <<"/StatusNotifierItem">>};
        [Name, Tail] -> {Name, <<"/", Tail/binary>>}
    end,
    NamePattern = <<"^(?::[a-zA-Z0-9_-]+(?:\\.[a-zA-Z0-9_-]+)+|"
                    "[a-zA-Z_-][a-zA-Z0-9_-]*(?:\\.[a-zA-Z_-][a-zA-Z0-9_-]*)+)\\z">>,
    case byte_size(Service) =< 255 andalso matches(Service, NamePattern) andalso valid_path(Path) of
        true -> {Service, Path};
        false -> error
    end;
endpoint(_) -> error.

matches(Value, Pattern) -> re:run(Value, Pattern, [{capture, none}]) =:= match.
valid_path(Path) -> matches(Path, <<"^/(?:[a-zA-Z0-9_]+(?:/[a-zA-Z0-9_]+)*)?\\z">>).

resolve(Kind, Key, Msg, S) ->
    case endpoint(Key) of
        {Service, Path} when Kind =:= item; Service =:= Key ->
            bus(S, <<"GetNameOwner">>, <<"s">>, [Service],
                {owner, S#state.watcher, Kind, Service, Path, Msg});
        _ -> reject(S, Msg, <<"InvalidArgs">>)
    end.

%% A watcher may unregister an item before GetNameOwner returns. Reserve a
%% slot now, so a delayed reply cannot revive a stale icon after removal.
follow(Name, #state{items = Items} = S) ->
    case endpoint(Name) of
        {Service, Path} when map_size(Items) < 256 ->
            Key = <<Service/binary, Path/binary>>,
            case maps:is_key(Key, Items) of
                true -> S;
                false ->
                    Ref = make_ref(),
                    bus(S, <<"GetNameOwner">>, <<"s">>, [Service], {follow, Key, Ref}),
                    I = #item{key = Key, service = Service, path = Path, pending = Ref},
                    S#state{items = Items#{Key => I}}
            end;
        _ -> S
    end.

result(watcher, {ok, [Owner]}, S) -> watch(Owner, S);
result({existing, W}, {ok, [{<<"as">>, Keys}]}, #state{watcher = W} = S) when is_list(Keys) ->
    lists:foldl(fun follow/2, S, lists:sublist(Keys, 256));
result({follow, Key, Ref}, Reply, #state{items = Items} = S) ->
    case {maps:get(Key, Items, undefined), Reply} of
        {#item{pending = Ref} = I, {ok, [Owner]}} ->
            Next = refresh(S, I#item{owner = Owner, pending = undefined}),
            S#state{items = Items#{Key => Next}};
        {#item{pending = Ref}, _} -> remove(Key, S);
        _ -> S
    end;
result({owner, W, Kind, Service, Path, Msg}, {ok, [Owner]}, #state{watcher = W} = S) ->
    register_name(Kind, Service, Owner, Path, Msg, S);
result({owner, _, _, _, _, Msg}, _, S) ->
    reject(S, Msg, <<"InvalidArgs">>), S;
result({properties, Key, Ref}, Reply, S) ->
    case maps:get(Key, S#state.items, undefined) of
        #item{pending = Ref} = I ->
            Fresh = case Reply of
                {ok, [Props]} when is_map(Props) -> describe(I, Props);
                _ -> I
            end,
            Ready = Fresh#item{pending = undefined, dirty = false},
            Next = case I#item.dirty of true -> refresh(S, Ready); false -> Ready end,
            S1 = S#state{items = (S#state.items)#{Key => Next}},
            case I#item.view =:= Next#item.view of true -> S1; false -> update(S1) end;
        _ -> S
    end;
result({activate, Key, Owner, X, Y}, {error, _}, S) ->
    case maps:get(Key, S#state.items, undefined) of
        #item{owner = Owner, menu = Path} = I when is_binary(Path) -> action(S, I, menu, X, Y);
        _ -> ok
    end,
    S;
result({layout, Key, Owner, Path, X, Y}, Reply, S) ->
    case maps:get(Key, S#state.items, undefined) of
        #item{owner = Owner, menu = Path} = I ->
            case Reply of
                {ok, [_, {0, _, Children}]} when is_list(Children) ->
                    broadcast(S, {panel_menu, Key, menu_rows(Children, 0, true)});
                _ -> context_menu(S, I, X, Y)
            end;
        _ -> ok
    end,
    S;
result(_, _, S) -> S.

register_name(host, Name, Owner, _, M, #state{hosts = Hosts} = S) ->
    case maps:is_key(Name, Hosts) of
        false -> announce(S, <<"StatusNotifierHostRegistered">>, <<>>, []);
        true -> ok
    end,
    reply(S, M, <<>>, []),
    S#state{hosts = Hosts#{Name => Owner}};
register_name(item, Service, Owner, Path, M, #state{items = Items} = S) ->
    Key = <<Service/binary, Path/binary>>,
    case maps:find(Key, Items) of
        {ok, _} -> reply(S, M, <<>>, []), S;
        error when map_size(Items) >= 256 -> reject(S, M, <<"LimitsExceeded">>), S;
        error ->
            I = #item{key = Key, service = Service, owner = Owner, path = Path},
            S1 = S#state{items = Items#{Key => refresh(S, I)}},
            changed(S1, <<"StatusNotifierItemRegistered">>, Key),
            reply(S, M, <<>>, []),
            S1
    end.

remove(Key, S) ->
    case maps:is_key(Key, S#state.items) of
        true ->
            S1 = S#state{items = maps:remove(Key, S#state.items)},
            changed(S1, <<"StatusNotifierItemUnregistered">>, Key),
            update(S1);
        false -> S
    end.

refresh(S, #item{pending = undefined, key = Key, owner = Owner, path = Path} = I) ->
    Ref = make_ref(),
    call(S, Owner, Path, ?PROPS, <<"GetAll">>, <<"s">>, [?ITEM], {properties, Key, Ref}),
    I#item{pending = Ref};
refresh(_, I) -> I#item{dirty = true}.

%% Validate values from applications before using them as UI or D-Bus data.
%% Copy short strings so a name never retains a multi-megabyte pixmap packet.
value(P, K, Signature, Default) ->
    case maps:get(K, P, undefined) of
        {Signature, V} when Signature =:= <<"s">>, is_binary(V), byte_size(V) =< 4096 ->
            binary:copy(V);
        {Signature, V} when Signature =:= <<"o">>, is_binary(V), byte_size(V) =< 1024 ->
            case valid_path(V) of true -> binary:copy(V); false -> Default end;
        {Signature, V} when Signature =:= <<"b">>, is_boolean(V) -> V;
        {Signature, V} when Signature =:= <<"i">>, is_integer(V) -> V;
        {Signature, V} when Signature =:= <<"a(iiay)">>, is_list(V) -> V;
        {Signature, V} when Signature =:= <<"(sa(iiay)ss)">>, tuple_size(V) =:= 4 -> V;
        _ -> Default
    end.

describe(I, P) ->
    Status = value(P, <<"Status">>, <<"s">>, <<>>),
    Menu = case value(P, <<"Menu">>, <<"o">>, undefined) of
        <<"/">> -> undefined;
        <<"/NO_DBUSMENU">> -> undefined;
        Other -> Other
    end,
    Attention = Status =:= <<"NeedsAttention">>,
    View = case Status of
        <<"Passive">> -> undefined;
        _ ->
            {Name, Image} = icon(P, Attention),
            #{id => I#item.key, title => title(P, I#item.service), icon => Name,
              pixmap => Image, attention => Attention}
    end,
    I#item{view = View, menu = Menu, menu_only = value(P, <<"ItemIsMenu">>, <<"b">>, false)}.

title(P, Service) ->
    {_, _, Text, _} = value(P, <<"ToolTip">>, <<"(sa(iiay)ss)">>, {0, [], <<>>, <<>>}),
    Names = [Text, value(P, <<"Title">>, <<"s">>, <<>>), value(P, <<"Id">>, <<"s">>, <<>>), Service],
    binary:copy(hd([N || N <- Names, is_binary(N), byte_size(N) > 0, byte_size(N) =< 1024])).

icon(P, true) ->
    case {value(P, <<"AttentionIconName">>, <<"s">>, <<>>), image(P, <<"AttentionIconPixmap">>)} of
        {<<>>, undefined} -> icon(P, false);
        Pair -> Pair
    end;
icon(P, false) -> {value(P, <<"IconName">>, <<"s">>, <<>>), image(P, <<"IconPixmap">>)}.

image(P, Name) ->
    Images = value(P, Name, <<"a(iiay)">>, []),
    Valid = [{abs(max(W,H) - 18), W, H, B} || {W,H,B} <- lists:sublist(Images, 64),
             is_integer(W), is_integer(H), W > 0, H > 0, W =< 512, H =< 512,
             is_binary(B), byte_size(B) =:= W * H * 4],
    case Valid of
        [] -> undefined;
        _ ->
            {_, W, H, Bytes} = lists:min(Valid),
            {W, H, binary:copy(Bytes)}  % Do not retain the full D-Bus packet.
    end.

action(S, #item{menu_only = true} = I, activate, X, Y) -> action(S, I, menu, X, Y);
action(S, #item{owner = Owner, key = Key, path = Path}, activate, X, Y) ->
    call(S, Owner, Path, ?ITEM, <<"Activate">>, <<"ii">>, [X,Y], {activate, Key, Owner, X, Y});
action(S, #item{owner = Owner, path = Path}, secondary, X, Y) ->
    call(S, Owner, Path, ?ITEM, <<"SecondaryActivate">>, <<"ii">>, [X,Y], ignore);
action(S, #item{owner = Owner, path = Path}, Dir, _, _) when Dir =:= up; Dir =:= down ->
    Delta = case Dir of up -> 120; down -> -120 end,
    call(S, Owner, Path, ?ITEM, <<"Scroll">>, <<"is">>, [Delta, <<"vertical">>], ignore);
action(S, #item{menu = undefined} = I, menu, X, Y) -> context_menu(S, I, X, Y);
action(S, #item{owner = Owner, key = Key, menu = Path}, menu, X, Y) ->
    call(S, Owner, Path, ?MENU, <<"AboutToShow">>, <<"i">>, [0], ignore),
    Fields = [<<"label">>, <<"enabled">>, <<"visible">>, <<"type">>, <<"toggle-state">>],
    call(S, Owner, Path, ?MENU, <<"GetLayout">>, <<"iias">>, [0,-1,Fields], {layout, Key, Owner, Path, X, Y});
action(_, _, _, _, _) -> ok.

context_menu(S, I, X, Y) ->
    call(S, I#item.owner, I#item.path, ?ITEM, <<"ContextMenu">>, <<"ii">>, [X,Y], ignore).

%% Flatten the remote hierarchy for the panel's keyboard-accessible menu.
%% Submenu headings are inert, disabled parents disable their descendants.
menu_rows(Nodes, Depth, Active) when Depth < 8 ->
    lists:flatmap(fun
        ({<<"(ia{sv}av)">>, {Id, Props, Children}}) when is_integer(Id), is_map(Props), is_list(Children) ->
            Label = value(Props, <<"label">>, <<"s">>, <<>>),
            Visible = value(Props, <<"visible">>, <<"b">>, true),
            Separator = value(Props, <<"type">>, <<"s">>, <<>>) =:= <<"separator">>,
            case Visible andalso not Separator andalso byte_size(Label) =< 1024 of
                true ->
                    Enabled = Active andalso value(Props, <<"enabled">>, <<"b">>, true),
                    Prefix = binary:copy(<<"  ">>, Depth),
                    Check = case value(Props, <<"toggle-state">>, <<"i">>, -1) of
                        1 -> <<16#2713/utf8, " ">>;
                        _ -> <<>>
                    end,
                    Text = re:replace(Label, <<"_([_a-zA-Z0-9])">>, <<"\\1">>, [global,{return,binary}]),
                    Row = #{id => Id, label => <<Prefix/binary, Check/binary, Text/binary>>,
                            enabled => Enabled andalso Children =:= []},
                    [Row || Text =/= <<>>] ++ menu_rows(Children, Depth+1, Enabled);
                false -> []
            end;
        (_) -> []
    end, lists:sublist(Nodes, 128));
menu_rows(_, _, _) -> [].

xml() ->
    <<"<node><interface name='org.kde.StatusNotifierWatcher'>"
      "<method name='RegisterStatusNotifierItem'><arg type='s' direction='in'/></method>"
      "<method name='RegisterStatusNotifierHost'><arg type='s' direction='in'/></method>"
      "<property name='RegisteredStatusNotifierItems' type='as' access='read'/>"
      "<property name='IsStatusNotifierHostRegistered' type='b' access='read'/>"
      "<property name='ProtocolVersion' type='i' access='read'/>"
      "<signal name='StatusNotifierItemRegistered'><arg type='s'/></signal>"
      "<signal name='StatusNotifierItemUnregistered'><arg type='s'/></signal>"
      "<signal name='StatusNotifierHostRegistered'/>"
      "<signal name='StatusNotifierHostUnregistered'/>"
      "</interface></node>">>.
