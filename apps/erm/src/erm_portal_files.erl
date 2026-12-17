%% Local paths for the FileChooser backend. Inspect destinations only. The
%% requesting application is responsible for opening or creating each file.
-module(erm_portal_files).
-include_lib("kernel/include/file.hrl").
-export([initial/2, resolve/2, list/3, targets/2, validate/3]).

initial(Method, Opts) ->
    Folder = case maps:get(<<"current_folder">>, Opts, none) of
        {<<"ay">>, Bytes} -> directory(unpack(Bytes), home());
        _ -> home()
    end,
    case Method of
        save ->
            {Dir, Default} = suggested_file(Folder, maps:get(<<"current_file">>, Opts, none)),
            case maps:get(<<"current_name">>, Opts, none) of
                {<<"s">>, Name} ->
                    case basename(Name) of true -> {Dir, Name}; false -> {Dir, Default} end;
                _ -> {Dir, Default}
            end;
        _ -> {Folder, <<>>}
    end.

suggested_file(Folder, {<<"ay">>, Bytes}) ->
    case absolute(unpack(Bytes)) of
        <<>> -> {Folder, <<>>};
        Path -> {directory(filename:dirname(Path), Folder), filename:basename(Path)}
    end;
suggested_file(Folder, _) -> {Folder, <<>>}.

home() -> directory(unicode:characters_to_binary(os:getenv("HOME", "/")), <<"/">>).

directory(Path, Fallback) ->
    case absolute(Path) of
        <<>> -> Fallback;
        Dir -> case filelib:is_dir(Dir) of true -> Dir; false -> Fallback end
    end.

%% The ay values used for paths may include one C string terminator.
unpack(Bytes) when is_binary(Bytes), byte_size(Bytes) > 0 ->
    case binary:last(Bytes) of
        0 -> binary:part(Bytes, 0, byte_size(Bytes) - 1);
        _ -> Bytes
    end;
unpack(_) -> <<>>.

text(Bin) ->
    is_binary(Bin) andalso binary:match(Bin, <<0>>) =:= nomatch
        andalso unicode:characters_to_binary(Bin) =:= Bin.

basename(Name) ->
    text(Name) andalso Name =/= <<>> andalso Name =/= <<".">> andalso Name =/= <<"..">>
        andalso binary:match(Name, <<"/">>) =:= nomatch.

resolve(_, <<"/", _/binary>> = Path) -> absolute(Path);
resolve(_, <<"~">>) -> home();
resolve(_, <<"~/", Rest/binary>>) -> relative(home(), Rest);
resolve(Folder, Input) when is_binary(Input) -> relative(absolute(Folder), Input);
resolve(_, _) -> <<>>.

relative(<<>>, _) -> <<>>;
relative(<<"/">>, Input) -> absolute(<<"/", Input/binary>>);
relative(Dir, Input) -> absolute(<<Dir/binary, "/", Input/binary>>).

absolute(<<"//", _/binary>>) -> <<>>;
absolute(<<"/", _/binary>> = Path) ->
    case text(Path) of
        true ->
            Parts = lists:foldl(fun component/2, [], binary:split(Path, <<"/">>, [global])),
            filename:join([<<"/">> | lists:reverse(Parts)]);
        false -> <<>>
    end;
absolute(_) -> <<>>.

component(<<>>, Parts) -> Parts;
component(<<".">>, Parts) -> Parts;
component(<<"..">>, []) -> [];
component(<<"..">>, [_ | Rest]) -> Rest;
component(Part, Parts) -> [Part | Parts].

list(Folder, ShowHidden, Filter) ->
    case absolute(Folder) of
        <<>> -> {error, invalid_path};
        Dir ->
            case filters(Filter) of
                invalid -> {error, invalid_filter};
                Rules -> entries(Dir, ShowHidden, Rules)
            end
    end.

entries(Dir, ShowHidden, Rules) ->
    case file:list_dir_all(Dir) of
        {ok, Names} ->
            Items = [{{Kind, string:casefold(Name), Name}, Entry}
                     || Raw <- Names, Name <- [unicode:characters_to_binary(Raw)],
                        is_binary(Name), ShowHidden orelse binary:first(Name) =/= $.,
                        #{kind := Kind} = Entry <- [entry(Dir, Name, Rules)]],
            {ok, [E || {_, E} <- lists:keysort(1, Items)]};
        Error -> Error
    end.

%% Follow links when browsing, skipping broken links, loops and special files.
entry(Dir, Name, Rules) ->
    Path = filename:join(Dir, Name),
    case info(Path) of
        {ok, #file_info{type = directory}} ->
            #{kind => dir, name => Name, path => Path, size => 0};
        {ok, #file_info{type = regular, size = Size}} ->
            case matches(Name, Rules) of
                true -> #{kind => file, name => Name, path => Path, size => Size};
                false -> skip
            end;
        _ -> skip
    end.

info(Path) -> file:read_file_info(Path, [raw, {time, posix}]).

targets(Folder, #{<<"files">> := {<<"aay">>, [_ | _] = Files}}) when is_list(Files) ->
    Names = [unpack(F) || F <- Files],
    case absolute(Folder) of
        <<>> -> {error, invalid_path};
        Dir ->
            case lists:all(fun basename/1, Names) andalso unique(Names) of
                true -> {ok, [filename:join(Dir, Name) || Name <- Names]};
                false -> {error, invalid_target}
            end
    end;
targets(_, _) -> {error, invalid_selection}.

unique(Values) -> length(lists:usort(Values)) =:= length(Values).

validate(open, Directory, [_ | _] = Paths) when is_boolean(Directory) ->
    check(Paths, fun(P) -> readable(P, Directory) end);
validate(save, false, [_] = Paths) -> check(Paths, fun writable/1);
validate(save_files, false, [_ | _] = Paths) -> check(Paths, fun writable/1);
validate(_, _, _) -> {error, invalid_selection}.

check(Paths, Test) ->
    case lists:all(fun(P) -> P =/= <<>> andalso P =:= absolute(P) end, Paths)
        andalso unique(Paths) of
        true -> check(Paths, Test, ok, []);
        false -> {error, invalid_path}
    end.

check([], _, Status, URIs) -> {Status, lists:reverse(URIs)};
check([Path | Rest], Test, Status, URIs) ->
    case Test(Path) of
        {error, _} = Error -> Error;
        Result ->
            Next = case Result of confirm -> confirm; ok -> Status end,
            URI = <<"file://", (uri_string:quote(Path, "/"))/binary>>,
            check(Rest, Test, Next, [URI | URIs])
    end.

readable(Path, Directory) ->
    Type = case Directory of true -> directory; false -> regular end,
    case info(Path) of
        {ok, #file_info{type = Type, access = A}} when A =:= read; A =:= read_write -> ok;
        _ -> {error, not_readable}
    end.

writable(Path) ->
    case info(filename:dirname(Path)) of
        {ok, #file_info{type = directory, access = A}} when A =:= write; A =:= read_write ->
            case file:read_link_info(Path, [raw, {time, posix}]) of
                {error, enoent} -> ok;
                {ok, #file_info{type = regular, access = W}} when W =:= write; W =:= read_write ->
                    confirm;
                {ok, #file_info{type = regular}} -> {error, not_writable};
                {ok, _} -> {error, invalid_target};
                _ -> {error, not_writable}
            end;
        _ -> {error, not_writable}
    end.

%% Compile filter alternatives once per listing. Only read the system MIME
%% database when requested. Directories are never filtered by filename.
filters(none) -> all;
filters({Label, Rules}) when is_binary(Label), is_list(Rules) ->
    case lists:all(fun
        ({Kind, Pattern}) when Kind =:= 0; Kind =:= 1 ->
            text(Pattern) andalso byte_size(Pattern) > 0 andalso byte_size(Pattern) =< 4096;
        (_) -> false
    end, Rules) of
        true ->
            Globs = [tokens(unicode:characters_to_list(G)) || {0, G} <- Rules],
            Mimes = [M || {1, M} <- Rules],
            case lists:member(<<"*/*">>, Mimes) orelse lists:member([star], Globs) of
                true -> all;
                false -> mime_globs(Mimes, Globs)
            end;
        false -> invalid
    end;
filters(_) -> invalid.

mime_globs([], Globs) -> {Globs, []};
mime_globs(Mimes, Globs) ->
    Types = maps:from_keys(Mimes, true),
    Data = case file:read_file("/usr/share/mime/globs2") of
        {ok, Bin} -> Bin;
        _ -> <<"50:text/plain:*.txt\n50:image/jpeg:*.jpg\n50:image/jpeg:*.jpeg\n",
               "50:image/png:*.png\n50:application/pdf:*.pdf\n50:application/json:*.json">>
    end,
    lists:foldl(fun(Line, Acc) ->
        case binary:split(Line, <<":">>, [global]) of
            [_, Mime, Pattern | Flags] ->
                [Major | _] = binary:split(Mime, <<"/">>),
                case maps:is_key(Mime, Types) orelse maps:is_key(<<Major/binary, "/*">>, Types) of
                    true -> add_mime(Pattern, Flags, Acc);
                    false -> Acc
                end;
            _ -> Acc
        end
    end, {Globs, []}, binary:split(Data, <<"\n">>, [global])).

add_mime(Pattern, Flags, {Exact, Folded}) ->
    Chars = unicode:characters_to_list(Pattern),
    case lists:member(<<"cs">>, Flags) of
        true -> {[tokens(Chars) | Exact], Folded};
        false -> {Exact, [tokens(string:casefold(Chars)) | Folded]}
    end.

matches(_, all) -> true;
matches(Name, {Exact, Folded}) ->
    Chars = unicode:characters_to_list(Name),
    lists:any(fun(P) -> match(P, Chars, none) end, Exact) orelse
        (Folded =/= [] andalso begin
            Lower = string:casefold(Chars),
            lists:any(fun(P) -> match(P, Lower, none) end, Folded)
        end).

%% Filename globs are data. Match Unicode characters and retry only the most
%% recent star, avoiding shell expansion and recursive wildcard branching.
tokens([]) -> [];
tokens([$\\, C | Rest]) -> [C | tokens(Rest)];
tokens([$* | Rest]) -> [star | tokens(Rest)];
tokens([$? | Rest]) -> [any | tokens(Rest)];
tokens([$[ | Rest]) ->
    case lists:splitwith(fun(C) -> C =/= $] end, Rest) of
        {[_ | _] = Class, [$] | More]} -> [{class, Class} | tokens(More)];
        _ -> [$[ | tokens(Rest)]
    end;
tokens([C | Rest]) -> [C | tokens(Rest)].

match([], [], _) -> true;
match([star], _, _) -> true;
match([star | Rest], Name, _) -> match(Rest, Name, {Rest, Name});
match([Token | Rest], [C | More], Retry) ->
    case accepts(Token, C) of
        true -> match(Rest, More, Retry);
        false -> retry(Retry)
    end;
match(_, _, Retry) -> retry(Retry).

retry({Pattern, [_ | More]}) -> match(Pattern, More, {Pattern, More});
retry(_) -> false.

accepts(any, _) -> true;
accepts({class, [$! | Class]}, C) -> not member(Class, C);
accepts({class, Class}, C) -> member(Class, C);
accepts(C, C) -> true;
accepts(_, _) -> false.

member([], _) -> false;
member([From, $-, To | Rest], C) -> (From =< C andalso C =< To) orelse member(Rest, C);
member([C | _], C) -> true;
member([_ | Rest], C) -> member(Rest, C).
