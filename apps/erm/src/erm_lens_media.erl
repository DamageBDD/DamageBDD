%%% Bounded image/video jobs; only validated local media paths reach GTK.
-module(erm_lens_media).

-ifdef(TEST).
-export([decoder_reply/2, validate_result/3, read_port/3]).
-endif.
-behaviour(gen_server).
-include_lib("kernel/include/file.hrl").
-export([start_link/1, request/3, request/4, cancel_before/2, retain_videos/2, status/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

start_link(C) -> gen_server:start_link({local, ?MODULE}, ?MODULE, C, []).
request(Key, Media, ReplyTo) -> request(Key, Media, ReplyTo, preload).
request(Key, Media, ReplyTo, Priority) when Priority =:= active; Priority =:= preload ->
    gen_server:cast(?MODULE, {request, Key, Media, ReplyTo, Priority}).
cancel_before(ReplyTo, Generation) ->
    gen_server:cast(?MODULE, {cancel_before, ReplyTo, Generation}).
retain_videos(ReplyTo, Keys) when is_list(Keys), length(Keys) =< 64 ->
    gen_server:cast(?MODULE, {retain_videos, ReplyTo, Keys}).
status() -> gen_server:call(?MODULE, status, 3000).

init(C) ->
    process_flag(trap_exit, true),
    {ok, #{config => C, active => #{}, queue => queue:new()}}.
handle_call(status, _, S) ->
    {reply, #{active => map_size(maps:get(active, S)), queued => queue:len(maps:get(queue, S))}, S};
handle_call(_, _, S) ->
    {reply, {error, unsupported_call}, S}.

handle_cast({request, Key, Image, To}, S) ->
    handle_cast({request, Key, Image, To, preload}, S);
handle_cast({request, Key, Image, To, Priority}, S) when
    is_pid(To), node(To) =:= node(), (Priority =:= active orelse Priority =:= preload) ->
    Q = maps:get(queue, S),
    case valid_media(Image) of
        false ->
            To ! {lens_media, Key, {error, invalid_media_request}},
            {noreply, S};
        true ->
            case {duplicate(Key, To, S), queue:len(Q) >= 48} of
                {true, _} ->
                    {noreply, promote(Key, To, Priority, S)};
                {false, true} ->
                    To ! {lens_media, Key, {error, media_queue_full}},
                    {noreply, S};
                {false, false} ->
                    Item = {Key, maps:with([url, sha256, type, mime], Image), To},
                    Q1 = case Priority of active -> queue:in_r(Item, Q); _ -> queue:in(Item, Q) end,
                    {noreply, pump(S#{queue := Q1})}
            end
    end;
handle_cast({cancel_before, To, Gen}, S) when is_pid(To), is_integer(Gen) ->
    %% Drop obsolete queued pages, not active subprocesses. Killing a port owner
    %% is not a portable guarantee that the OS decoder has exited immediately.
    Keep = [
        Item
     || Item = {Key, _, Owner} <- queue:to_list(maps:get(queue, S)),
        not (Owner =:= To andalso older(Key, Gen))
    ],
    Active = maps:map(fun(_, J) ->
        case maps:get(to, J) =:= To andalso older(maps:get(key, J), Gen) of
            true -> J#{cancelled => true};
            false -> J
        end
    end, maps:get(active, S)),
    {noreply, S#{queue := queue:from_list(Keep), active := Active}};
handle_cast({retain_videos, To, Keys}, S) when is_pid(To), is_list(Keys), length(Keys) =< 64 ->
    Keep = [Item || Item = {Key, Media, Owner} <- queue:to_list(maps:get(queue, S)),
        not (Owner =:= To andalso maps:get(type, Media, image) =:= video
             andalso not lists:member(Key, Keys))],
    Active = maps:map(fun(_, J) ->
        case maps:get(to, J) =:= To andalso maps:get(type, J, image) =:= video
             andalso not lists:member(maps:get(key, J), Keys) of
            true -> J#{cancelled => true};
            false -> J
        end
    end, maps:get(active, S)),
    {noreply, S#{queue := queue:from_list(Keep), active := Active}};
handle_cast(_, S) ->
    {noreply, S}.

handle_info({media_result, Pid, Result}, S) ->
    complete(Pid, Result, S);
handle_info({media_timeout, Pid}, S) ->
    case maps:is_key(Pid, maps:get(active, S)) of
        true ->
            exit(Pid, kill),
            complete(Pid, {error, decoder_timeout}, S);
        false ->
            {noreply, S}
    end;
handle_info({'DOWN', Mon, process, Pid, _Reason}, S) ->
    case maps:get(Pid, maps:get(active, S), undefined) of
        #{mon := Mon} -> complete(Pid, {error, decoder_worker_exit}, S);
        _ -> {noreply, S}
    end;
handle_info(_, S) ->
    {noreply, S}.

complete(Pid, Result, S) ->
    case maps:take(Pid, maps:get(active, S)) of
        error ->
            {noreply, S};
        {#{mon := Mon, key := Key, to := To, timer := Timer} = Job, Active} ->
            erlang:demonitor(Mon, [flush]),
            erlang:cancel_timer(Timer),
            case maps:get(cancelled, Job, false) of
                true -> ok;
                false -> To ! {lens_media, Key, Result}
            end,
            {noreply, pump(S#{active := Active})}
    end.

terminate(_, S) ->
    maps:foreach(
        fun(Pid, J) ->
            erlang:cancel_timer(maps:get(timer, J)),
            exit(Pid, shutdown)
        end,
        maps:get(active, S)
    ),
    ok.
code_change(_, S, _) -> {ok, S}.

older({Generation, _, _}, Gen) when is_integer(Generation) -> Generation < Gen;
older(_, _) -> false.
duplicate(Key, To, S) ->
    lists:any(
        fun(J) -> maps:get(key, J) =:= Key andalso maps:get(to, J) =:= To end,
        maps:values(maps:get(active, S))
    ) orelse
        lists:any(
            fun({K, _, P}) -> K =:= Key andalso P =:= To end,
            queue:to_list(maps:get(queue, S))
        ).

promote(Key, To, Priority, S) ->
    Items = queue:to_list(maps:get(queue, S)),
    {Matching, Rest} = lists:partition(fun({K, _, P}) -> K =:= Key andalso P =:= To end, Items),
    Active = maps:map(fun(_, J) ->
        case maps:get(key, J) =:= Key andalso maps:get(to, J) =:= To of
            true -> J#{cancelled => false};
            false -> J
        end
    end, maps:get(active, S)),
    Q = case Priority of active -> queue:from_list(Matching ++ Rest); _ -> maps:get(queue, S) end,
    S#{queue := Q, active := Active}.

valid_media(#{url := <<"https://", _/binary>> = Url} = Media) when byte_size(Url) =< 4096 ->
    Hash = maps:get(sha256, Media, <<>>),
    (Hash =:= <<>> orelse erm_lens_nostr:is_hex(Hash, 64)) andalso
        case maps:get(type, Media, image) of
            image -> true;
            video -> lists:member(maps:get(mime, Media, undefined), [<<"video/mp4">>, <<"video/webm">>]);
            _ -> false
        end;
valid_media(_) -> false.

pump(S = #{active := A, queue := Q}) when map_size(A) < 3 ->
    case queue:out(Q) of
        {empty, _} ->
            S;
        {{value, {Key, Image, To}}, Rest} ->
            case is_process_alive(To) of
                false ->
                    pump(S#{queue := Rest});
                true ->
                    C = maps:get(config, S),
                    {Pid, Mon} = erm_lens_worker:start(media_result, fun() -> decode(Image, C) end),
                    Timer = erlang:send_after(30000, self(), {media_timeout, Pid}),
                    pump(S#{
                        queue := Rest,
                        active := A#{
                            Pid =>
                                #{key => Key, to => To, mon => Mon, timer => Timer,
                                  type => maps:get(type, Image, image)}
                        }
                    })
            end
    end;
pump(S) ->
    S.

decode(Image, C) ->
    try
        Python =
            case os:find_executable("python3") of
                false -> error(python3_not_found);
                P -> P
            end,
        case filelib:is_regular(text(maps:get(media_script, C))) of
            true -> ok;
            false -> error(media_script_not_found)
        end,
        Hosts = lists:append([["--host", text(H)] || H <- maps:get(media_hosts, C, [])]),
        MediaArgs = case maps:get(type, Image, image) of
            video -> ["--video", "--mime", text(maps:get(mime, Image)),
                      "--max-video-bytes", integer_to_list(video_bytes(C)),
                      "--max-video-seconds", integer_to_list(video_seconds(C))];
            _ -> []
        end,
        Args =
            [
                text(maps:get(media_script, C)),
                text(maps:get(url, Image)),
                "--cache",
                text(maps:get(cache_dir, C)),
                "--sha256",
                text(maps:get(sha256, Image, <<>>))
            ] ++ Hosts ++ MediaArgs,
        Port = open_port({spawn_executable, Python}, [binary, exit_status, use_stdio, {args, Args}]),
        try
            Result = read_port(Port, <<>>, erlang:monotonic_time(millisecond) + 28000),
            validate_result(Result, Image, C)
        after
            try
                port_close(Port)
            catch
                _:_ -> ok
            end
        end
    catch
        error:python3_not_found -> {error, python3_not_found};
        error:media_script_not_found -> {error, media_script_not_found};
        _:_ -> {error, media_decoder_failed}
    end.

read_port(Port, Data, End) ->
    Left = End - erlang:monotonic_time(millisecond),
    case Left =< 0 of
        true ->
            {error, decoder_timeout};
        false ->
            receive
                {Port, {data, More}} when byte_size(Data) + byte_size(More) =< 8192 ->
                    read_port(Port, <<Data/binary, More/binary>>, End);
                {Port, {data, _}} ->
                    {error, oversized_decoder_response};
                {Port, {exit_status, Status}} ->
                    decoder_reply(Status, Data)
            after Left -> {error, decoder_timeout}
            end
    end.

decoder_reply(Status, Data) ->
    case {Status, erm_lens_codec:decode(Data)} of
        {0, {ok, #{<<"ok">> := File} = Reply}} when is_binary(File), map_size(Reply) =:= 1 ->
            {ok, File};
        {_, {ok, #{<<"error">> := Why} = Reply}} when is_binary(Why), map_size(Reply) =:= 1 ->
            {error, helper_error(Why)};
        {N, _} when N =/= 0 -> {error, {decoder_exit_status, N}};
        _ ->
            {error, invalid_decoder_response}
    end.

%% Keep the helper's fixed machine-readable codes intact so missing local
%% tools can stop preloading without incorrectly rejecting every remote clip.
%% Never expose an arbitrary helper message, local path, URL or credential.
helper_error(<<"video_http_status_", A, B, C>> = Why) when
    A >= $1, A =< $5, B >= $0, B =< $9, C >= $0, C =< $9 -> Why;
helper_error(<<"image_http_status_", A, B, C>> = Why) when
    A >= $1, A =< $5, B >= $0, B =< $9, C >= $0, C =< $9 -> Why;
helper_error(Why) ->
    Codes = [
        <<"invalid_url">>, <<"https_only_no_credentials">>, <<"image_host_not_allowed">>,
        <<"invalid_host">>, <<"dns_empty">>, <<"non_public_image_address">>,
        <<"encoded_body_not_supported">>, <<"image_too_large">>, <<"unsupported_media_type">>,
        <<"invalid_image_hash">>, <<"image_hash_mismatch">>, <<"unsupported_image_format">>,
        <<"image_dimensions_too_large">>, <<"unsafe_cache_directory">>, <<"cache_not_owned_by_user">>,
        <<"unsafe_cache_entry">>, <<"truncated_image_body">>, <<"normalized_image_too_large">>,
        <<"image_deadline">>, <<"invalid_video_limit">>, <<"unsupported_video_type">>,
        <<"ffprobe_unavailable">>, <<"ffmpeg_unavailable">>, <<"invalid_video">>,
        <<"video_duration_limit">>, <<"unsupported_video_codec">>, <<"video_remux_failed">>,
        <<"video_too_large">>, <<"video_decode_failed">>, <<"video_decode_timeout">>,
        <<"truncated_video_body">>, <<"decoder_memory_limit">>, <<"image_decode_or_io_failed">>,
        <<"pillow_unavailable">>, <<"local_storage_unavailable">>
    ],
    case lists:member(Why, Codes) of true -> Why; false -> <<"media_decoder_failed">> end.

validate_result({ok, File}, Image, C) ->
    Url = maps:get(url, Image),
    Hash = maps:get(sha256, Image, <<>>),
    Key = erm_lens_nostr:hex(crypto:hash(sha256, <<Url/binary, 0, Hash/binary>>)),
    Root = filename:absname(text(maps:get(cache_dir, C))),
    Extension = extension(Image),
    Expected = filename:join(Root, binary_to_list(<<Key/binary, Extension/binary>>)),
    MaxBytes = case maps:get(type, Image, image) of video -> video_bytes(C); _ -> 8388608 end,
    Reported = text(File),
    case
        filename:pathtype(Reported) =:= absolute andalso
            filename:basename(Reported) =:= filename:basename(Expected)
    of
        false ->
            {error, unsafe_decoder_path};
        true ->
            %% Python returns a canonical path. Compare file identity rather
            %% than strings, so a legitimate symlink in a HOME ancestor works.
            %% Always give GTK OUR computed cache path, never an arbitrary path
            %% chosen by the decoder. Final-component symlinks are rejected.
            case
                {
                    file:read_link_info(Root),
                    file:read_link_info(Expected),
                    file:read_link_info(Reported)
                }
            of
                {
                    {ok, #file_info{type = directory, uid = Owner}},
                    {ok, #file_info{
                        type = regular,
                        uid = Owner,
                        inode = Inode,
                        major_device = Dev,
                        minor_device = Minor,
                        size = Size
                    }},
                    {ok, #file_info{
                        type = regular,
                        uid = Owner,
                        inode = Inode,
                        major_device = Dev,
                        minor_device = Minor,
                        size = Size
                    }}
                } when
                    Size > 8, Size =< MaxBytes
                ->
                    case media_header(Expected, Image) of
                        true -> {ok, unicode:characters_to_binary(Expected)};
                        false -> {error, invalid_cached_media}
                    end;
                _ ->
                    {error, unsafe_decoder_file}
            end
    end;
validate_result(Error, _, _) ->
    Error.

text(B) when is_binary(B) -> unicode:characters_to_list(B);
text(L) when is_list(L) -> L.

video_bytes(C) -> erm_lens_config:integer(max_video_bytes, C, 33554432, 1048576, 134217728).
video_seconds(C) -> erm_lens_config:integer(max_video_seconds, C, 180, 1, 600).

extension(#{type := video, mime := <<"video/mp4">>}) -> <<".mp4">>;
extension(#{type := video, mime := <<"video/webm">>}) -> <<".webm">>;
extension(_) -> <<".png">>.

media_header(Path, Media) ->
    case file:open(Path, [read, binary, raw]) of
        {ok, Fd} ->
            try
                case {extension(Media), file:read(Fd, 12)} of
                    {<<".png">>, {ok, <<137, 80, 78, 71, 13, 10, 26, 10, _/binary>>}} -> true;
                    {<<".mp4">>, {ok, <<_:32, "ftyp", _/binary>>}} -> true;
                    {<<".webm">>, {ok, <<16#1a, 16#45, 16#df, 16#a3, _/binary>>}} -> true;
                    _ -> false
                end
            after
                file:close(Fd)
            end;
        _ ->
            false
    end.
