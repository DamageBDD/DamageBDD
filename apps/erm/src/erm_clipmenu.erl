%% Use the login's existing clipboard history. Only the one-line previews
%% from clipmenud's v6 index are loaded, never the contents of every clip.
-module(erm_clipmenu).
-include_lib("kernel/include/file.hrl").
-export([items/0, activate/1]).

-define(INDEX_LIMIT, 2097152).
-define(CLIP_LIMIT, 33554432).
-define(COPYQ_LIMIT, 8388608).
-define(STALE, {error, <<"Clipboard history changed. Reopen the menu.">>}).

items() ->
    case history() of
        {ok, _, _, Entries} ->
            {ok, [row(Line, detail(Stamp), {clipmenu, Stamp, Line}) || {Stamp, Line} <- Entries]};
        missing -> copyq_items();
        invalid -> {error, <<"Check the clipmenud cache directory and permissions.">>}
    end.

activate({clipmenu, Stamp, Line}) when is_binary(Line) ->
    %% A new clip with the same first line can replace the old file while
    %% the menu is open. Match the current timestamp before restoring it.
    case history() of
        {ok, Dir, UID, Entries} ->
            case lists:member({Stamp, Line}, Entries) of
                true -> restore(filename:join(Dir, clip_name(Line)), UID);
                false -> ?STALE
            end;
        _ -> ?STALE
    end;
activate({copyq, I, Digest}) when is_integer(I), I >= 0, I < 100 ->
    Index = integer_to_list(I),
    case erm_menu_exec:run("copyq", ["read", Index], 2000, ?COPYQ_LIMIT) of
        {ok, Text} when Text =/= <<>> ->
            case crypto:hash(sha256, Text) =:= Digest of
                true -> select_copyq(Index);
                false -> ?STALE
            end;
        _ -> ?STALE
    end;
activate(_) -> ?STALE.

history() ->
    Base = os:getenv("CM_DIR", os:getenv("XDG_RUNTIME_DIR", os:getenv("TMPDIR", "/tmp"))),
    User = os:getenv("USER", os:getenv("LOGNAME", "")),
    Dir = filename:join(Base, "clipmenu.6." ++ User),
    case filename:pathtype(Base) =:= absolute andalso filename:basename(User) =:= User
        andalso {file:read_file_info("/proc/self"), file:read_link_info(Dir)} of
        {{ok, #file_info{uid = UID}}, {ok, #file_info{uid = UID, type = directory, mode = Mode}}}
                when Mode band 8#077 =:= 0 ->
            Path = filename:join(Dir, "line_cache"),
            case regular(Path, UID, ?INDEX_LIMIT) of
                true ->
                    case file:read_file(Path) of
                        {ok, Data} when byte_size(Data) =< ?INDEX_LIMIT ->
                            {ok, Dir, UID, entries(Data)};
                        _ -> invalid
                    end;
                missing -> {ok, Dir, UID, []};
                false -> invalid
            end;
        {_, {error, enoent}} -> missing;
        _ -> invalid
    end.

regular(Path, UID, Limit) ->
    case file:read_link_info(Path) of
        {ok, #file_info{type = regular, uid = UID, links = 1, size = N}} when N =< Limit -> true;
        {error, enoent} -> missing;
        _ -> false
    end.

%% Match clipmenu's numeric sort and deduplication. The unmodified index
%% bytes are part of its filename key, including spaces and tabs.
entries(Data) ->
    Rows = [{T, Line} || Record <- binary:split(Data, <<"\n">>, [global, trim_all]),
          [Time, Line] <- [binary:split(Record, <<" ">>)],
          byte_size(Time) =< 19, byte_size(Line) > 0, byte_size(Line) =< 1280,
          T <- [stamp(Time)], is_integer(T), T > 0,
          binary:match(Line, <<0>>) =:= nomatch, unicode:characters_to_binary(Line) =:= Line],
    Newest = lists:uniq(fun({_, Line}) -> Line end, lists:reverse(lists:sort(Rows))),
    lists:sublist(Newest, 1000).

stamp(Time) ->
    try binary_to_integer(Time) catch error:badarg -> invalid end.

detail(Stamp) ->
    {{_, Month, Day}, {Hour, Minute, _}} = calendar:system_time_to_local_time(Stamp, nanosecond),
    iolist_to_binary(io_lib:format("~2..0B/~2..0B  ~2..0B:~2..0B", [Day, Month, Hour, Minute])).

row(Text, Detail, Value) ->
    Label = re:replace(Text, <<"[\\x00-\\x1f\\x7f]+">>, <<" ">>, [global, {return, binary}]),
    #{label => Label, detail => Detail, icon => <<"edit-paste-symbolic">>, value => Value}.

restore(Path, UID) ->
    case regular(Path, UID, ?CLIP_LIMIT) of
        true ->
            %% xclip reads the full file and forks a persistent selection owner.
            %% Only its checksum path is passed in argv. Leave PRIMARY alone.
            case erm_menu_exec:status("xclip", ["-selection", "clipboard", "-in", Path], 3000) of
                ok -> ok;
                _ -> {error, <<"Could not restore the clipboard. Check xclip and DISPLAY.">>}
            end;
        _ -> ?STALE
    end.

%% The v6 filename is POSIX cksum of the preview followed by LF. POSIX
%% folds in the byte count, least significant byte first, before inverting.
clip_name(Line) ->
    N = byte_size(Line) + 1,
    Count = binary:encode_unsigned(N, little),
    CRC = crc(<<Line/binary, $\n, Count/binary>>, 0),
    integer_to_list(CRC bxor 16#ffffffff) ++ " " ++ integer_to_list(N).

crc(<<>>, C) -> C;
crc(<<Byte, Rest/binary>>, C) -> crc(Rest, shift(C bxor (Byte bsl 24), 8)).

shift(C, 0) -> C;
shift(C, N) ->
    Mask = case C bsr 31 of 1 -> 16#04c11db7; 0 -> 0 end,
    shift(((C bsl 1) band 16#ffffffff) bxor Mask, N - 1).

%% Older ERM sessions may run only CopyQ. Query its existing server once
%% for the batch, using a per-request delimiter so multiline text is intact.
copyq_items() ->
    try
        {ok, Count} = erm_menu_exec:run("copyq", ["size"], 1500, 64),
        N = min(100, binary_to_integer(string:trim(Count))),
        copyq_batch(N)
    catch _:_ -> {error, <<"Start clipmenud or CopyQ to collect clipboard history.">>}
    end.

copyq_batch(0) -> {ok, []};
copyq_batch(N) when N > 0 ->
    Sep = binary:encode_hex(crypto:strong_rand_bytes(16)),
    Indices = lists:seq(0, N - 1),
    Args = ["separator", binary_to_list(Sep), "read" | [integer_to_list(I) || I <- Indices]],
    case erm_menu_exec:run("copyq", Args, 3000, ?COPYQ_LIMIT) of
        {ok, Data} ->
            Pairs = lists:zip(Indices, binary:split(Data, Sep, [global])),
            {ok, [row(Preview, <<"CopyQ">>, {copyq, I, crypto:hash(sha256, Text)})
                  || {I, Text} <- Pairs, Text =/= <<>>,
                     Preview <- [preview(Text)], Preview =/= <<>>]};
        {error, too_large} when N > 10 -> copyq_batch(10);
        {error, too_large} -> {error, <<"CopyQ history exceeds the 8 MiB preview limit.">>};
        _ -> {error, <<"Could not read CopyQ history.">>}
    end.

preview(Text) ->
    %% Detach from the complete batch before handing data to the menu.
    Part = binary:copy(binary:part(Text, 0, min(512, byte_size(Text)))),
    case unicode:characters_to_binary(Part) of
        {incomplete, Prefix, _} -> Prefix;
        {error, _, _} -> <<>>;
        Valid -> Valid
    end.

select_copyq(Index) ->
    case erm_menu_exec:status("copyq", ["select", Index], 2000) of
        ok -> ok;
        _ -> {error, <<"Could not restore the CopyQ item.">>}
    end.
