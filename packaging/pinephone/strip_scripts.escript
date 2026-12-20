#!/usr/bin/env escript
%%! +S 1:1 +A 1 -noshell
%% Relx copies each application's entire priv tree, including desktop helpers.
%% Only prune the private staging copy. Cached releases get a read-only check.
-mode(compile).
-include_lib("kernel/include/file.hrl").

main([Mode, Stage]) when Mode =:= "clean"; Mode =:= "check" ->
    try
        Root = filename:absname(Stage),
        %% Refuse links, a source checkout or a partial release before deleting.
        lists:foldl(fun
            ("..", _) -> throw({unsafe_stage, Root});
            (Name, Parent) ->
                Path = filename:join(Parent, Name),
                directory = type(Path),
                Path
        end, "/", filename:split(Root)),
        directory = type(filename:join(Root, "lib")),
        directory = type(filename:join(Root, "releases")),
        regular = type(filename:join([Root, "releases", "start_erl.data"])),
        %% Build the full plan before the first mutation. Children precede
        %% their cache directories. Symlinks and special files always fail.
        Plan = scan(Root, root, Mode, []),
        lists:foreach(fun
            ({regular, P}) -> ok = file:delete(P);
            ({directory, P}) -> ok = file:del_dir(P)
        end, Plan),
        io:format("Phone script audit (~s): ~B entries removed.~n", [Mode, length(Plan)])
    catch
        _:Reason ->
            io:format(standard_error, "Phone script audit failed: ~tp~n", [Reason]),
            halt(1)
    end;
main(_) ->
    io:put_chars(standard_error, "Usage: strip_scripts.escript clean|check STAGE\n"),
    halt(64).

type(Path) ->
    case file:read_link_info(Path, [raw]) of
        {ok, #file_info{type = T}} when T =:= regular; T =:= directory -> T;
        _ -> throw({unsafe_or_missing_path, Path})
    end.

scan(Dir, Scope, Mode, Acc) ->
    {ok, Names} = file:list_dir_all(Dir),
    lists:foldl(fun(Name, Plan) when is_list(Name) ->
        Path = filename:join(Dir, Name),
        case type(Path) of
            directory ->
                case Scope =:= cache orelse cache_dir(Name) of
                    true ->
                        Next = mark(Mode, Scope, directory, Path, Plan),
                        scan(Path, cache, Mode, Next);
                    false -> scan(Path, descend(Scope, Name), Mode, Plan)
                end;
            regular ->
                case Scope =:= cache orelse script(Name, Path) of
                    true -> mark(Mode, Scope, regular, Path, Plan);
                    false -> Plan
                end
        end
    end, Acc, Names).

descend(root, "lib") -> lib;
descend(lib, _) -> app;
descend(app, "priv") -> priv;
descend(priv, _) -> priv;
descend(_, _) -> other.

mark("clean", Scope, T, Path, Plan) when Scope =:= priv; Scope =:= cache ->
    [{T, Path} | Plan];
mark(_, _, _, Path, _) -> throw({unexpected_python_artifact, Path}).

cache_dir(Name) ->
    lists:member(Name, ["__pycache__", ".pytest_cache", ".mypy_cache", ".ruff_cache",
                        ".tox", ".nox", ".ipynb_checkpoints", ".venv"]) orelse
        lists:suffix(".dist-info", Name) orelse lists:suffix(".egg-info", Name).

script(Name, Path) ->
    %% Includes templates such as render.py.mustache and native extensions.
    re:run(Name, "\\.(?:py[ciodwzx]?|pyzw|px[di]|whl|egg|ipynb|cpython-[0-9]+[^.]*)(?:\\.|$)",
           [caseless, unicode, {capture, none}]) =:= match orelse
        interpreter(Name) orelse shebang(Path).

shebang(Path) ->
    {ok, F} = file:open(Path, [raw, binary, read]),
    try file:read(F, 512) of
        {ok, <<"#!", Header/binary>>} ->
            [Line | _] = binary:split(Header, <<"\n">>),
            %% Direct path, env, env -S and quoted split-string arguments.
            lists:any(fun interpreter/1, string:lexemes(binary_to_list(Line), "/ \t\r'\"="));
        {ok, _} -> false;
        eof -> false
    after file:close(F)
    end.

interpreter(Name) ->
    re:run(Name, "^(?:pythonw?|pypy|jython|ipython)(?:[0-9]+(?:\\.[0-9]+)*)?[dmut]*$",
           [caseless, unicode, {capture, none}]) =:= match.
