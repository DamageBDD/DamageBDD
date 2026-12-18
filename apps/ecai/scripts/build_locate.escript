#!/usr/bin/env escript
%%! +S 2:2
%% SPDX-License-Identifier: Apache-2.0
-mode(compile).
-include_lib("kernel/include/file.hrl").

main(Args) ->
    App = filename:dirname(filename:dirname(filename:absname(escript:script_name()))),
    try
        Dest = destination(Args, App),
        build(filename:join([App, "c_src", "elocate_native.c"]), Dest),
        io:format("Installed ~ts~n", [Dest])
    catch
        _:Reason ->
            io:format(standard_error, "elocate build failed ~tp~n", [Reason]),
            halt(1)
    end.

destination([], App) -> filename:join([App, "priv", "locate", "elocate"]);
destination(["--output", [_|_] = Path], _) -> filename:absname(Path);
destination(["--install"], _) ->
    case os:getenv("HOME") of
        [$/|_] = Home -> filename:join([Home, ".local", "bin", "elocate"]);
        _ -> error(missing_absolute_home)
    end;
destination(_, _) ->
    io:format(standard_error, "usage: build_locate.escript [--output PATH | --install]~n", []),
    halt(64).

%% Build beside the destination. Failed builds leave any working installation
%% intact and the first install can use link(2) to avoid clobbering a new file.
build(Source, Dest) ->
    ok = filelib:ensure_dir(Dest),
    Suffix = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Work = filename:join(filename:dirname(Dest), ".elocate-" ++ Suffix),
    ok = file:make_dir(Work),
    try
        ok = file:change_mode(Work, 8#700),
        {ok, #file_info{uid = Uid}} = file:read_link_info(Work),
        Before = existing(Dest, Uid),
        Candidate = filename:join(Work, "elocate"),
        CC = os:getenv("CC", "cc"),
        Compiler = case os:find_executable(CC) of
            false -> error({compiler_missing, CC});
            Exe -> Exe
        end,
        Args = ["-std=c11", "-O3", "-Wall", "-Wextra", "-Werror",
                "-o", Candidate, Source, "-lzstd", "-lsqlite3", "-pthread", "-ldl"],
        compile_result(open_port({spawn_executable, Compiler},
                           [binary, exit_status, stderr_to_stdout, {args, Args}])),
        ok = file:change_mode(Candidate, 8#755),
        {ok, Binary} = file:read_file(Candidate),
        true = native(Binary),
        case existing(Dest, Uid) of
            absent when Before =:= absent -> ok = file:make_link(Candidate, Dest);
            Before -> ok = file:rename(Candidate, Dest);
            _ -> error({destination_changed, Dest})
        end
    after
        file:del_dir_r(Work)
    end.

compile_result(Port) ->
    receive
        {Port, {data, Data}} -> io:put_chars(standard_error, Data), compile_result(Port);
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Code}} -> error({compiler_failed, Code})
    end.

%% Only upgrade the user's own managed executables. Keep links, unrecognised
%% files, and files modified during compilation untouched.
existing(Dest, Uid) ->
    case file:read_link_info(Dest) of
        {error, enoent} -> absent;
        {ok, #file_info{type = regular, uid = Uid, links = 1, size = Size} = Info}
                when Size =< 64 * 1024 * 1024 ->
            {ok, Data} = file:read_file(Dest),
            case native(Data) orelse old_archive(Data) orelse legacy_staged(Data) of
                true -> {Info#file_info{atime = undefined}, crypto:hash(sha256, Data)};
                false -> error({unmanaged_destination, Dest})
            end;
        _ -> error({unsafe_destination, Dest})
    end.

native(<<127, "ELF", _/binary>> = Data) ->
    binary:match(Data, <<"ecai-locate/native-install/v2">>) =/= nomatch;
native(_) -> false.

%% The old self-extracting ZIP stored its marker as the archive comment.
old_archive(Data) ->
    Marker = <<"ecai-locate/user-install/v1">>,
    Length = byte_size(Marker),
    Skip = byte_size(Data) - 22 - Length,
    case Data of
        <<_:Skip/binary, "PK", 5, 6, _:16/binary, Length:16/little, Marker/binary>> -> true;
        _ -> false
    end.

%% Some cached ERM releases staged the plain helper verbatim. Only accept
%% byte-identical copies from the three known releases, never a filename match.
legacy_staged(Data) ->
    lists:member(binary:encode_hex(crypto:hash(sha256, Data), lowercase), [
        <<"79d31281bbf2b1989bd2c06b4aa7dfd70b5fbd9d707032f57ee8163c302b0313">>,
        <<"11e832b84ef9a62de4d831fb85804c9565996a3b5a10c6d8cfbb01a85f866b30">>,
        <<"3b99a02f77d6a02f796a9b01f94059d09af045c7a906c3da52f2e5b7390ae50a">>
    ]).
