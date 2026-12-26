%% XDG desktop entries for the ERM picker. Exec, Terminal, Path, field codes
%% and D-Bus activation are handled by GIO only after a selection is made.
-module(erm_appmenu).
-include_lib("kernel/include/file.hrl").
-export([items/0, activate/1]).

-define(MAX_BYTES, 524288).

items() ->
    User = env("XDG_DATA_HOME", filename:join(os:getenv("HOME", "."), ".local/share")),
    System = string:lexemes(env("XDG_DATA_DIRS", "/usr/local/share:/usr/share"), ":"),
    Roots = [filename:join(D, "applications") || D <- [User | System],
                                                    filename:pathtype(D) =:= absolute],
    Entries = lists:foldl(fun(R, Acc) -> discover(R, "", Acc) end, #{}, Roots ++ bundled()),
    Desktops = binary:split(utf8(os:getenv("XDG_CURRENT_DESKTOP", "")), <<":">>, [global, trim_all]),
    Locales = locales(env("LC_ALL", env("LC_MESSAGES", env("LANG", "C")))),
    Rows = [{string:casefold(Name), Id, Row} || {Id, Path} <- maps:to_list(Entries),
            #{label := Name} = Row <- [item(Id, Path, Desktops, Locales)]],
    %% Leave the old per-user shortcut on disk. Hide the redundant alias only
    %% when the visible, installed Robotics Lab can take its place.
    HasLab = lists:keymember("erm-robotics.desktop", 2, Rows),
    {ok, [Row || {_, Id, Row} <- lists:sort(Rows),
                 not (HasLab andalso Id =:= "ecai-junior-robotics.desktop")]}.

%% Games and Shop ship descriptors even without a system-wide install.
%% User/system overrides and each file's TryExec still take priority.
bundled() ->
    case code:priv_dir(erm) of
        {error, _} -> [];
        Dir -> [filename:absname(filename:join(Dir, "applications"))]
    end.

activate({desktop, [$/ | _] = Path, Digest}) ->
    case read_entry(Path) of
        {ok, _, Digest} ->
            case erm_menu_exec:status("gio", ["launch", Path], 5000) of
                ok -> ok;
                _ -> {error, <<"Could not launch this application with gio.">>}
            end;
        _ -> {error, <<"Application changed. Reopen the menu to refresh.">>}
    end;
activate(_) -> {error, <<"Invalid application selection.">>}.

env(Key, Default) ->
    case os:getenv(Key, Default) of "" -> Default; Value -> Value end.

utf8(Text) -> unicode:characters_to_binary(Text).

%% Resolve precedence before filtering so a user Hidden=true entry masks a
%% system entry with the same ID. Follow file links (e.g. Flatpak exports),
%% never directory links below the applications directory.
discover(Dir, Prefix, Acc) ->
    case file:list_dir(Dir) of
        {ok, Names} ->
            lists:foldl(fun(Name, A) ->
                Path = filename:join(Dir, Name),
                Id = Prefix ++ Name,
                case filename:extension(Name) of
                    ".desktop" when not is_map_key(Id, A) -> A#{Id => Path};
                    ".desktop" -> A;
                    _ ->
                        case file:read_link_info(Path, [raw]) of
                            {ok, #file_info{type = directory}} -> discover(Path, Id ++ "-", A);
                            _ -> A
                        end
                end
            end, Acc, lists:sort(Names));
        _ -> Acc
    end.

read_entry(Path) ->
    case file:read_file_info(Path, [raw]) of
        {ok, #file_info{type = regular, size = N}} when N =< ?MAX_BYTES ->
            case file:read_file(Path) of
                {ok, Bytes} when byte_size(Bytes) =< ?MAX_BYTES ->
                    {ok, Bytes, crypto:hash(sha256, Bytes)};
                _ -> skip
            end;
        _ -> skip
    end.

item(Id, Path, Desktops, Locales) ->
    case read_entry(Path) of
        {ok, Bytes, Digest} ->
            Fields = case {utf8(Bytes), binary:match(Bytes, <<0>>)} of
                {Bytes, nomatch} -> parse(binary:split(Bytes, <<"\n">>, [global]), undefined);
                _ -> skip
            end,
            case visible(Fields, Desktops) of
                true -> row(Fields, Locales, utf8(filename:rootname(Id)), {desktop, Path, Digest});
                false -> skip
            end;
        _ -> skip
    end.

%% Parse only the main group. Desktop Action sections have independent names.
parse([], Fields) -> Fields;
parse([Line | Rest], Fields) ->
    case trim(Line) of
        <<>> -> parse(Rest, Fields);
        <<"#", _/binary>> -> parse(Rest, Fields);
        <<"[Desktop Entry]">> when Fields =:= undefined -> parse(Rest, #{});
        <<"[", _/binary>> -> Fields;
        _ when Fields =:= undefined -> skip;
        Text ->
            case binary:split(Text, <<"=">>) of
                [K, V] -> parse(Rest, Fields#{trim(K) => trim(V)});
                _ -> parse(Rest, Fields)
            end
    end.

%% These files often have hundreds of translations. The common case has
%% no surrounding ASCII whitespace and does not need a Unicode traversal.
trim(<<>>) -> <<>>;
trim(<<C, _/binary>> = B) when C =< 32 -> string:trim(B);
trim(B) ->
    case binary:last(B) =< 32 of true -> string:trim(B); false -> B end.

visible(#{<<"Type">> := <<"Application">>, <<"Name">> := Name} = F, Desktops) ->
    Name =/= <<>> andalso
    maps:get(<<"Hidden">>, F, <<>>) =/= <<"true">> andalso
    maps:get(<<"NoDisplay">>, F, <<>>) =/= <<"true">> andalso
    (maps:get(<<"Exec">>, F, <<>>) =/= <<>> orelse
     maps:get(<<"DBusActivatable">>, F, <<>>) =:= <<"true">>) andalso
    show_in(Desktops, F) andalso
    available(maps:get(<<"TryExec">>, F, <<>>));
visible(_, _) -> false.

show_in([], F) -> not maps:is_key(<<"OnlyShowIn">>, F);
show_in([Desktop | Rest], F) ->
    Matches = fun(Key) -> lists:member(Desktop, binary:split(maps:get(Key, F, <<>>), <<";">>, [global])) end,
    case {Matches(<<"OnlyShowIn">>), Matches(<<"NotShowIn">>)} of
        {true, _} -> true;
        {_, true} -> false;
        _ -> show_in(Rest, F)
    end.

available(<<>>) -> true;
available(Exe) -> os:find_executable(unicode:characters_to_list(clean(Exe))) =/= false.

%% LC_MESSAGES language_COUNTRY.encoding@modifier, in XDG fallback order.
locales(Locale) ->
    [Base | Mods] = binary:split(utf8(Locale), <<"@">>),
    [Region | _] = binary:split(Base, <<".">>),
    [Lang | _] = binary:split(Region, <<"_">>),
    Forms = case Region of Lang -> [Lang]; _ -> [Region, Lang] end,
    [<<"[", L/binary, S/binary, "]">> || L <- Forms,
         S <- [<<"@", M/binary>> || M <- Mods] ++ [<<>>]] ++ [<<>>].

local(Key, [Suffix | More], F) ->
    case maps:find(<<Key/binary, Suffix/binary>>, F) of
        {ok, Value} -> clean(Value);
        error -> local(Key, More, F)
    end;
local(_, [], _) -> <<>>.

row(F, Locales, Id, Value) ->
    Get = fun(K) -> local(K, Locales, F) end,
    Name = Get(<<"Name">>),
    Generic = Get(<<"GenericName">>),
    Comment = Get(<<"Comment">>),
    Detail = case [D || D <- [Generic, Comment], D =/= Name, D =/= <<>>] of
        [First | _] -> First;
        [] -> Id
    end,
    Icon = case Get(<<"Icon">>) of
        <<>> -> <<"application-x-executable">>;
        <<"/", _/binary>> -> <<"application-x-executable">>;
        IconName -> IconName
    end,
    Search = [Id, Generic, Comment, Get(<<"Keywords">>), maps:get(<<"Categories">>, F, <<>>)],
    #{desktop_id => Id, label => Name, detail => Detail, icon => Icon, value => Value,
      keywords => binary:replace(iolist_to_binary(lists:join(<<" ">>, Search)), <<";">>, <<" ">>, [global])}.

%% Keep visible strings on one line, including escaped newlines and tabs.
clean(Bin) -> clean(Bin, <<>>).
clean(<<$\\, C, Rest/binary>>, Acc) when C =:= $s; C =:= $n; C =:= $r; C =:= $t ->
    clean(Rest, <<Acc/binary, " ">>);
clean(<<$\\, C, Rest/binary>>, Acc) when C =:= $\\; C =:= $; ->
    clean(Rest, <<Acc/binary, C>>);
clean(<<C, Rest/binary>>, Acc) when C < 32 -> clean(Rest, <<Acc/binary, " ">>);
clean(<<C, Rest/binary>>, Acc) -> clean(Rest, <<Acc/binary, C>>);
clean(<<>>, Acc) -> Acc.
