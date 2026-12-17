%% Run in a one-shot helper. This connection belongs only to this dialog.
%% The panel and device monitor keep handling input while the user chooses.
-module(erm_panel_file).
-include_lib("kernel/include/file.hrl").
-export([choose/1, local_uri/1]).

-define(BUS, <<"org.freedesktop.DBus">>).
-define(PORTAL, <<"org.freedesktop.portal.Desktop">>).
-define(ROOT, <<"/org/freedesktop/portal/desktop">>).
-define(REQUEST, <<"org.freedesktop.portal.Request">>).

choose(Name) ->
    case erm_panel_dbus:open_link(self()) of
        {ok, Bus} ->
            Ref = monitor(process, Bus),
            try
                receive
                    {dbus_ready, Bus, <<$:, Unique/binary>>} -> open(Bus, Unique, Name);
                    {'DOWN', Ref, process, Bus, _} -> {error, portal_unavailable};
                    cancel -> cancelled
                after 7000 -> {error, portal_unavailable}
                end
            catch
                throw:cancelled -> cancelled;
                throw:unavailable -> {error, portal_unavailable}
            after
                demonitor(Ref, [flush]),
                try gen_server:stop(Bus, normal, 1000) catch exit:_ -> ok end
            end;
        _ -> {error, portal_unavailable}
    end.

open(Bus, Unique, Name) ->
    %% Subscribe before OpenFile. A fast response can precede its method return.
    match(Bus, <<"type='signal',sender='org.freedesktop.DBus',member='NameOwnerChanged',"
                 "arg0='org.freedesktop.portal.Desktop'">>),
    %% An already running portal need not have a D-Bus activation file.
    Owner = try owner(Bus) catch throw:unavailable ->
        bus(Bus, <<"StartServiceByName">>, <<"su">>, [?PORTAL, 0]),
        owner(Bus)
    end,
    Token = <<"erm_", (binary:encode_hex(crypto:strong_rand_bytes(16)))/binary>>,
    Id = binary:replace(Unique, <<".">>, <<"_">>, [global]),
    Path = <<"/org/freedesktop/portal/desktop/request/", Id/binary, "/", Token/binary>>,
    match(Bus, <<"type='signal',sender='", Owner/binary, "',path='", Path/binary,
                 "',interface='org.freedesktop.portal.Request',member='Response'">>),
    Options = #{<<"handle_token">> => {<<"s">>, Token}, <<"accept_label">> => {<<"s">>, <<"Send">>},
                <<"multiple">> => {<<"b">>, false}},
    case call(Bus, Owner, ?ROOT, <<"org.freedesktop.portal.FileChooser">>, <<"OpenFile">>,
              <<"ssa{sv}">>, [<<>>, <<"Send a file to ", Name/binary>>, Options]) of
        [Path] -> wait(Bus, Owner, Path);
        _ -> throw(unavailable)
    end.

owner(Bus) ->
    case bus(Bus, <<"GetNameOwner">>, <<"s">>, [?PORTAL]) of
        [<<$:, _/binary>> = Sender] -> Sender;
        _ -> throw(unavailable)
    end.

match(Bus, Rule) -> bus(Bus, <<"AddMatch">>, <<"s">>, [Rule]).
bus(Bus, Member, Sig, Args) ->
    call(Bus, ?BUS, <<"/org/freedesktop/DBus">>, ?BUS, Member, Sig, Args).

call(Bus, Dest, Path, Iface, Member, Sig, Args) ->
    Tag = make_ref(),
    erm_panel_dbus:call(Bus, Dest, Path, Iface, Member, Sig, Args, Tag),
    receive
        {dbus_reply, Tag, {ok, Result}} -> Result;
        {dbus_reply, Tag, {error, _}} -> throw(unavailable);
        {'DOWN', _, process, Bus, _} -> throw(unavailable);
        %% Once sent, let OpenFile return its handle so wait/3 can close it.
        cancel when Member =/= <<"OpenFile">> -> throw(cancelled)
    after 4000 -> throw(unavailable)
    end.

wait(Bus, Owner, Path) ->
    receive
        {dbus, Bus, #{type := signal, sender := Owner, path := Path, interface := ?REQUEST,
                      member := <<"Response">>, args := Args}} -> result(Args);
        {dbus, Bus, #{type := signal, sender := ?BUS, member := <<"NameOwnerChanged">>,
                      args := [?PORTAL, Owner, _]}} -> {error, portal_unavailable};
        {'DOWN', _, process, Bus, _} -> {error, portal_unavailable};
        cancel -> close(Bus, Owner, Path), cancelled
    after 300000 -> close(Bus, Owner, Path), {error, timeout}
    end.

close(Bus, Owner, Path) ->
    erm_panel_dbus:call(Bus, Owner, Path, ?REQUEST, <<"Close">>, <<>>, [], ignore).

result([1, _]) -> cancelled;
result([0, #{<<"uris">> := {<<"as">>, [Uri]}}]) when is_binary(Uri) ->
    %% Decode once. Never pass a remote URL, query or fragment to the share plugin.
    try
        #{scheme := <<"file">>, host := Host, path := Path} = Parsed = uri_string:parse(Uri),
        true = map_size(Parsed) =:= 3 andalso (Host =:= <<>> orelse Host =:= <<"localhost">>),
        local_uri(uri_string:percent_decode(Path))
    catch _:_ -> {error, invalid_file}
    end;
result([0, _]) -> {error, invalid_file};
result(_) -> {error, portal_unavailable}.

local_uri(Path) ->
    try
        <<$/, _/binary>> = Bin = unicode:characters_to_binary(Path),
        false = is_unc(Bin),
        nomatch = binary:match(Bin, <<0>>),
        {ok, #file_info{type = regular, access = Access}} = file:read_file_info(Bin),
        true = Access =:= read orelse Access =:= read_write,
        {ok, <<"file://", (uri_string:quote(Bin, "/"))/binary>>}
    catch _:_ -> {error, invalid_file}
    end.

is_unc(<<"//", _/binary>>) -> true;
is_unc(_) -> false.
