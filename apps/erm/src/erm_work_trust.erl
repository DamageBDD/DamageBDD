%% Only explicit trust invokes Git. Revisiting a repository checks filesystem
%% identities first, including the .git indirection used by linked worktrees.
-module(erm_work_trust).
-include_lib("kernel/include/file.hrl").
-export([list_repos/0, remember/1, validate/1, observe/1, observed_repos/0, forget/1]).
-import(erm_work_os, [require/2, realpath/1]).

-define(MAX_REGISTRY, (4 bsl 20)).

list_repos() ->
    registry(fun(Rows) ->
        {[entry(P, Id) || {P, Id} <- lists:reverse(Rows)], Rows}
    end).

remember(Path) ->
    Root = absolute(realpath(absolute(Path))),
    Id = identity(Root, true),
    registry(fun(Rows) ->
        require(identity(Root, false) =:= Id, <<"Checkout changed during validation">>),
        {result(Root, <<>>), recent(Root, Id, Rows)}
    end).

validate(Path) ->
    Root = absolute(Path),
    registry(fun(Rows) ->
        case lists:keyfind(Root, 1, Rows) of
            false -> throw({work_error, <<"Trust this checkout first">>});
            {Root, Id} ->
                #{<<"available">> := Available, <<"reason">> := Why} = entry(Root, Id),
                require(Available, Why),
                {Root, recent(Root, Id, Rows)}
        end
    end).

%% The registry is atomically replaced. Observers can read one snapshot
%% without a writer lock, creating directories or changing checkout order.
%% Return the common Git directory from the same identity check, including
%% linked worktrees, so the observer never has to run a Git command.
observe(Path) ->
    Root = absolute(Path),
    case lists:keyfind(Root, 1, observed_rows()) of
        false -> throw({work_error, <<"Trust this checkout first">>});
        {Root, Id} -> observed_common(Root, Id)
    end.

%% Discover eligible repositories without reordering them. A missing
%% checkout must not prevent other trusted checkouts from being served.
observed_repos() ->
    lists:foldl(fun({Root, Id}, Acc) ->
        try [{Root, observed_common(Root, Id)} | Acc]
        catch _:_ -> Acc end
    end, [], observed_rows()).

observed_common(Root, Id) ->
    {Current, Shared} = locate(Root, false),
    require(Current =:= Id, <<"Checkout changed. Inspect and trust it again.">>),
    Shared.

observed_rows() ->
    Dir = registry_dir(),
    case file:read_link_info(Dir) of
        {error,enoent} -> [];
        _ ->
            check_dir(Dir),
            registry_rows(filename:join(Dir, <<"trusted.json">>))
    end.

forget(Path) ->
    Root = absolute(Path),
    registry(fun(Rows) -> {ok, lists:keydelete(Root, 1, Rows)} end).

recent(Root, Id, Rows) -> lists:keydelete(Root, 1, Rows) ++ [{Root, Id}].

absolute(Path) ->
    require(is_binary(Path) andalso filename:pathtype(Path) =:= absolute
            andalso re:run(Path, <<"[\\p{C}\\p{Zl}\\p{Zp}]">>, [unicode]) =:= nomatch,
            <<"Use an absolute checkout path">>),
    Path.

entry(Root, Id) ->
    try identity(Root, false) of
        Id -> result(Root, <<>>);
        _ -> result(Root, <<"Checkout changed. Inspect and trust it again.">>)
    catch
        _:_ -> result(Root, <<"Checkout missing or changed. Check its path and Git metadata.">>)
    end.

result(Path, Reason) ->
    #{<<"path">> => Path, <<"available">> => Reason =:= <<>>, <<"reason">> => Reason}.

identity(Root, VerifyGit) ->
    {Id, _} = locate(Root, VerifyGit),
    Id.

locate(Root, VerifyGit) ->
    require(realpath(Root) =:= Root, <<"Checkout path changed">>),
    Marker = filename:join(Root, <<".git">>),
    Admin = case info(Marker) of
        #file_info{type = directory} -> Marker;
        #file_info{type = regular} ->
            case pointer(Marker) of
                <<"gitdir: ", Dir/binary>> when Dir =/= <<>> -> realpath(filename:join(Root, Dir));
                _ -> throw({work_error, <<"Invalid worktree marker">>})
            end;
        _ -> throw({work_error, <<"Invalid Git directory">>})
    end,
    Common = filename:join(Admin, <<"commondir">>),
    Shared = case file:read_link_info(Common) of
        {error, enoent} -> Admin;
        _ -> realpath(filename:join(Admin, pointer(Common)))
    end,
    require(filelib:is_dir(Admin) andalso filelib:is_dir(Shared)
            andalso filelib:is_regular(filename:join(Admin, <<"HEAD">>))
            andalso filelib:is_dir(filename:join(Shared, <<"objects">>)),
            <<"Missing Git metadata">>),
    Id = lists:append([device_inode(info(P)) || P <- [Root, Marker, Admin, Shared]]),
    case VerifyGit of
        false -> ok;
        true ->
            require(realpath(erm_work_git:git(Root, [<<"rev-parse">>, <<"--show-toplevel">>])) =:= Root
                andalso realpath(erm_work_git:git(Root, [<<"rev-parse">>, <<"--absolute-git-dir">>])) =:= Admin
                andalso erm_work_git:common(Root) =:= Shared, <<"Choose the checkout root">>),
            require(erm_work_git:oid(Root, <<"refs/heads/main">>) =/= <<>>,
                    <<"A local main branch is required">>)
    end,
    {Id, Shared}.

pointer(Path) ->
    string:trim(read(Path, 16384, false), trailing, "\r\n").

info(Path) ->
    case file:read_link_info(Path) of
        {ok, I} -> I;
        {error, E} -> throw({work_error, iolist_to_binary([Path, <<": ">>, file:format_error(E)])})
    end.

device_inode(#file_info{major_device = Dev, inode = Inode}) -> [Dev, Inode].

private(#file_info{uid = Uid, mode = Mode}) ->
    Uid =:= erm_work_os:uid() andalso (Mode band 8#077) =:= 0.

read(Path, Max, Private) ->
    Info = info(Path),
    require(Info#file_info.type =:= regular andalso Info#file_info.size =< Max,
            <<"Expected a bounded regular file at ", Path/binary>>),
    require(not Private orelse private(Info), <<"Expected a private, user-owned registry at ", Path/binary>>),
    case file:open(Path, [read, raw, binary]) of
        {ok, F} ->
            try
                {ok, Opened} = file:read_file_info(F),
                require(device_inode(Info) =:= device_inode(Opened) andalso
                        (not Private orelse private(Opened)), <<"File changed during read">>),
                case file:read(F, Max + 1) of
                    {ok, B} when byte_size(B) =< Max -> B;
                    eof -> <<>>;
                    _ -> throw({work_error, <<"Cannot read ", Path/binary>>})
                end
            after file:close(F) end;
        _ -> throw({work_error, <<"Cannot open ", Path/binary>>})
    end.

registry_dir() ->
    filename:join(absolute(erm_work_os:state()), <<"erm/workbench">>).

check_dir(Dir) ->
    I = info(Dir),
    require(I#file_info.type =:= directory andalso private(I),
            <<"Expected a private Workbench directory at ", Dir/binary>>).

registry_rows(Path) ->
    case file:read_link_info(Path) of
        {error, enoent} -> [];
        _ -> decode(read(Path, ?MAX_REGISTRY, true), Path)
    end.

registry(Fun) ->
    Dir = registry_dir(),
    ok = erm_work_os:mkdir(Dir),
    check_dir(Dir),
    erm_work_os:lock(filename:join(Dir, <<"trusted.lock">>), fun() ->
        Path = filename:join(Dir, <<"trusted.json">>),
        Before = registry_rows(Path),
        {Result, After} = Fun(Before),
        case After =:= Before of
            true -> ok;
            false -> save(Path, After)
        end,
        Result
    end).

%% Preserve insertion order from version 1 so the dashboard opens the latest
%% checkout, even after upgrading a registry containing several repositories.
decode(Data, Path) ->
    try
        Finish = fun(Fields, A) -> {{object, lists:reverse(Fields)}, A} end,
        {{object, Values}, ok, <<>>} = json:decode(Data, ok, #{object_finish => Finish}),
        #{<<"version">> := 1, <<"checkouts">> := {object, Rows}} = maps:from_list(Values),
        true = length(Rows) =:= map_size(maps:from_list(Rows)),
        true = lists:all(fun({P, V}) ->
            P =:= absolute(P) andalso is_list(V) andalso length(V) =:= 8 andalso
            lists:all(fun is_integer/1, V)
        end, Rows),
        Rows
    catch
        _:_ -> throw({work_error, <<"Invalid Workbench history. Move ", Path/binary,
                                     " aside and trust each checkout again.">>})
    end.

save(Path, Rows) ->
    Data = [<<"{\"version\":1,\"checkouts\":">>,
            json:encode_key_value_list(Rows, fun json:encode_value/2), <<"}">>],
    require(iolist_size(Data) =< ?MAX_REGISTRY, <<"Repository history full. Forget unused entries.">>),
    erm_work_os:atomic_write(Path, iolist_to_binary(Data)).
