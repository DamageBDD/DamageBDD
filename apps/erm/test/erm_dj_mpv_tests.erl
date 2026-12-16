%% Real ERM owner IPC against a local protocol fixture, not a fake player API.
%% Compile erm_mpv_proc with TEST (rebar3 eunit does this) to expose its boundary.
-module(erm_dj_mpv_tests).
-include_lib("eunit/include/eunit.hrl").

cached_audio_payload_test() ->
    {ok,Command}=erm_mpv_proc:cached_audio_command("/tmp/cache/song.mp3",<<"mp3">>),
    Packet=iolist_to_binary(erm_mpv_proc:encode_mpv_named_command(Command,42)),
    Request=jsx:decode(Packet,[return_maps]),
    ?assertMatch(#{<<"request_id">>:=42,<<"command">>:=#{<<"name">>:=<<"loadfile">>,
        <<"url">>:=<<"/tmp/cache/song.mp3">>,<<"flags">>:=<<"replace">>,
        <<"options">>:=#{<<"demuxer">>:=<<"lavf">>,<<"demuxer-lavf-format">>:=<<"mp3">>,
          <<"access-references">>:=<<"no">>,<<"autoload-files">>:=<<"no">>,
          <<"ytdl">>:=<<"no">>,<<"demuxer-lavf-o">>:=<<"protocol_whitelist=file">>}}},Request).

cancelled_dj_command_does_not_start_player_test() ->
    %% The old job no longer exists. Reject before touching even the owner
    %% state, so a queued stale load cannot start/reconnect the player.
    ?assertEqual({reply,{error,cancelled},untouched},
        erm_mpv_proc:handle_call({dj_command,make_ref(),load_file,
                                 [<<"/tmp/song.mp3">>],3000},
                                {self(),make_ref()},untouched)).

%% The real IPC roundtrip additionally runs wherever the host permits Unix
%% sockets. Some managed build sandboxes reject bind with eperm; the production
%% command builder/encoder and validation tests above still run in that case.
unix_fixture_test_() ->
    Path="/tmp/ecdj-mpv-probe-"++integer_to_list(erlang:unique_integer([positive,monotonic]))++".sock",
    case gen_tcp:listen(0,[{ifaddr,{local,Path}},binary,{active,false}]) of
        {ok,L}->gen_tcp:close(L),file:delete(Path),[fun cached_audio_ipc/0, fun legacy_and_failure_ipc/0];
        {error,eperm}->io:format("ECDJ IPC fixture unavailable: Unix sockets denied by host.~n",[]),[];
        {error,eacces}->io:format("ECDJ IPC fixture unavailable: Unix sockets denied by host.~n",[]),[]
    end.

cached_audio_ipc() ->
    {Result,Request}=with_socket(fun(Path)->
        erm_mpv_proc:direct_mpv_call(load_cached_audio,["/tmp/cache/song.mp3",<<"mp3">>],Path)
    end,<<"success">>),
    ?assertEqual({ok,ok},Result),
    #{<<"command">>:=Command}=Request,
    ?assertMatch(#{<<"name">>:=<<"loadfile">>,<<"url">>:=<<"/tmp/cache/song.mp3">>,<<"flags">>:=<<"replace">>},Command),
    Options=maps:get(<<"options">>,Command),
    ?assertEqual(<<"lavf">>,maps:get(<<"demuxer">>,Options)),
    ?assertEqual(<<"mp3">>,maps:get(<<"demuxer-lavf-format">>,Options)),
    ?assertEqual(<<"no">>,maps:get(<<"access-references">>,Options)),
    ?assertEqual(<<"no">>,maps:get(<<"autoload-files">>,Options)),
    ?assertEqual(<<"no">>,maps:get(<<"ytdl">>,Options)),
    ?assertEqual(<<"protocol_whitelist=file">>,maps:get(<<"demuxer-lavf-o">>,Options)).

owner_rejects_invalid_cached_audio_test() ->
    ?assertEqual({error,invalid_cached_audio},erm_mpv_proc:direct_mpv_call(load_cached_audio,["https://example.org/a.mp3",<<"mp3">>],"/nonexistent.sock")),
    ?assertEqual({error,invalid_cached_audio},erm_mpv_proc:direct_mpv_call(load_cached_audio,["relative.mp3",<<"mp3">>],"/nonexistent.sock")),
    ?assertEqual({error,invalid_cached_audio},erm_mpv_proc:direct_mpv_call(load_cached_audio,["/tmp/a.mp3",<<"hls">>],"/nonexistent.sock")).

legacy_and_failure_ipc() ->
    {Result,Request}=with_socket(fun(Path)->
        erm_mpv_proc:direct_mpv_call(load_file,["/tmp/normal.mp3"],Path)
    end,<<"success">>),
    ?assertEqual({ok,ok},Result),
    ?assertEqual([<<"loadfile">>,<<"/tmp/normal.mp3">>,<<"replace">>],maps:get(<<"command">>,Request)),
    {Failure,_}=with_socket(fun(Path)->
        erm_mpv_proc:direct_mpv_call(load_cached_audio,["/tmp/cache/song.flac",<<"flac">>],Path)
    end,<<"loading failed">>),
    ?assertEqual({error,{mpv_error,<<"loading failed">>,undefined}},Failure).

status_with_audio_metadata_test() ->
    Status = status_fixture(<<"/music/first.mp3">>),
    ?assertMatch(#{path := <<"/music/first.mp3">>, pause := false, time_pos := 42.75}, Status),
    ?assertMatch(#{position_ms:=42780, stream_index:=1, speed:=1.5, sampled_ms:=T} when is_integer(T),
                 maps:get(visual_clock,Status)),
    ?assertEqual(#{title => <<"Graphite">>, artist => <<"Obri">>, album => <<"Studio Mix">>,
                   year => <<"2018">>, channels => <<"stereo">>, codec => <<"mp3">>,
                   sample_rate => 44100, bitrate => 320000}, maps:get(listening_media, Status)).

track_advance_during_status_test() ->
    Status = status_fixture(<<"/music/second.mp3">>),
    ?assertEqual(<<"/music/second.mp3">>, maps:get(path, Status)),
    ?assertEqual(undefined,maps:get(visual_clock,Status)),
    ?assertEqual(#{}, maps:get(listening_media, Status)).

incomplete_metadata_preserves_transport_test() ->
    Status = status_fixture(drop_last_reply),
    ?assertMatch(#{path := <<"/music/first.mp3">>, time_pos := 42.75}, Status),
    ?assertEqual(undefined,maps:get(visual_clock,Status)),
    ?assertEqual(#{}, maps:get(listening_media, Status)).

beat_clock_requires_a_playing_selected_audio_stream_test() ->
    lists:foreach(fun(Override) ->
        S = status_fixture(<<"/music/first.mp3">>,Override),
        ?assertEqual(undefined,maps:get(visual_clock,S))
    end, [#{<<"seeking">>=>true},#{<<"paused-for-cache">>=>true},#{<<"eof-reached">>=>true},
          #{<<"pause">>=>true},#{<<"current-tracks/audio/external">>=>true},
          #{<<"audio-pts">>=>undefined},#{<<"current-tracks/audio/ff-index">>=>undefined}]).

status_fixture(LastPath) -> status_fixture(LastPath,#{}).
status_fixture(LastPath, Overrides) ->
    Opts = [binary, {active,false}, {packet,line}],
    {ok, Listen} = gen_tcp:listen(0, [{ip,{127,0,0,1}} | Opts]),
    {ok, Port} = inet:port(Listen),
    {Worker, Monitor} = spawn_monitor(fun() ->
        {ok, Sock} = gen_tcp:accept(Listen,2000),
        %% One connection, interspersed event and reversed replies to exercise
        %% request correlation. The final path read brackets the queried tags.
        Replies = status_replies(Sock, LastPath, Overrides, []),
        ok = gen_tcp:send(Sock, [<<"{\"event\":\"tick\"}\n">>, Replies]),
        gen_tcp:close(Sock)
    end),
    {ok, Client} = gen_tcp:connect({127,0,0,1}, Port, Opts, 1000),
    try
        Status = erm_mpv_proc:socket_status(Client, erlang:monotonic_time(millisecond)+1000),
        receive {'DOWN', Monitor, process, Worker, Reason} -> ?assertEqual(normal, Reason)
        after 3000 -> error(status_fixture_timeout) end,
        Status
    after gen_tcp:close(Client), gen_tcp:close(Listen), exit(Worker,kill),
          erlang:demonitor(Monitor,[flush]) end.

status_replies(Socket, LastPath, Overrides, Acc) ->
    {ok, Line} = gen_tcp:recv(Socket, 0, 2000),
    #{<<"command">> := [<<"get_property">>, Name], <<"request_id">> := Id} =
        jsx:decode(Line,[return_maps]),
    End = Name =:= <<"path">> andalso Acc =/= [],
    Default = case {Name, End} of
        {<<"path">>, false} -> <<"/music/first.mp3">>;
        {<<"path">>, true} -> LastPath;
        {<<"idle-active">>, _} -> false;
        {<<"pause">>, _} -> false;
        {<<"time-pos">>, _} -> 42.75;
        {<<"audio-pts">>, _} -> 42.78;
        {<<"speed">>, _} -> 1.5;
        {<<"current-tracks/audio/ff-index">>, _} -> 1;
        {<<"current-tracks/audio/external">>, _} -> false;
        {<<"seeking">>, _} -> false;
        {<<"eof-reached">>, _} -> false;
        {<<"paused-for-cache">>, _} -> false;
        {<<"metadata/by-key/title">>, _} -> <<"Graphite">>;
        {<<"metadata/by-key/artist">>, _} -> <<"Obri">>;
        {<<"metadata/by-key/album">>, _} -> <<"Studio\nMix">>;
        {<<"metadata/by-key/date">>, _} -> <<"2018-08-12">>;
        {<<"current-tracks/audio/codec">>, _} -> <<"mp3">>;
        {<<"current-tracks/audio/demux-bitrate">>, _} -> 320000;
        {<<"audio-params/samplerate">>, _} -> 44100;
        {<<"audio-params/hr-channels">>, _} -> <<"stereo">>;
        _ -> undefined
    end,
    Value = maps:get(Name, Overrides, Default),
    Reply = case Value of
        undefined -> #{<<"error">> => <<"property unavailable">>, <<"request_id">> => Id};
        _ -> #{<<"error">> => <<"success">>, <<"request_id">> => Id, <<"data">> => Value}
    end,
    Next = [[jsx:encode(Reply), <<"\n">>]|Acc],
    case {End, LastPath} of
        {true, drop_last_reply} -> Acc;
        {true, _} -> Next;
        _ -> status_replies(Socket, LastPath, Overrides, Next)
    end.

stage_playlist_ipc_test() ->
    Current = #{<<"id">> => 41, <<"current">> => true},
    File = <<"/cache/track.flac">>,
    Next = #{<<"id">> => 43, <<"filename">> => File},
    Query = [<<"get_property">>, <<"playlist">>],
    Prefetch = [<<"set_property">>, <<"prefetch-playlist">>, true],
    {ok, Base} = erm_mpv_proc:cached_audio_command(File, <<"flac">>),
    Append = Base#{<<"flags">> => <<"append">>},
    Stage = fun(Sock) -> erm_mpv_proc:playlist_socket_call(stage_file, [41, Append], Sock) end,
    ?assertEqual({{ok, {ok, 43}}, [Query, Append, Prefetch]},
        playlist_fixture(Stage, [[Current], #{<<"playlist_entry_id">> => 43}, null])),
    ?assertEqual({{ok, {ok, 43}}, [Query, Append, Query, Prefetch]},
        playlist_fixture(Stage, [[Current], null, [#{<<"id">> => 41}, Next#{<<"current">> => true}], null])),
    ?assertEqual({{error, playback_changed}, [Query]},
        playlist_fixture(Stage, [[Current, Next]])),
    ?assertEqual({{error, playback_changed}, [Query]},
        playlist_fixture(Stage, [[Next#{<<"current">> => true}]])),
    ?assertEqual({error, invalid_cached_audio},
        erm_mpv_proc:direct_mpv_call(stage_file, [41, <<"../bad.flac">>, <<"flac">>], "/no/socket")).

playlist_ownership_ipc_test() ->
    Current = #{<<"id">> => 61, <<"current">> => true},
    Foreign = #{<<"id">> => 77},
    Query = [<<"get_property">>, <<"playlist">>],
    File = <<"/tmp/owned.ogg">>,
    Owned = #{<<"id">> => 63, <<"filename">> => File},
    Discard = fun(Sock) -> erm_mpv_proc:playlist_socket_call(discard_next, [63, File], Sock) end,
    ?assertEqual({{ok, ok}, [Query, [<<"playlist-remove">>, 2]]},
        playlist_fixture(Discard, [[Current, Foreign, Owned], null])),
    ?assertEqual({{ok, ok}, [Query]}, playlist_fixture(Discard, [[Current, Foreign]])),
    ?assertEqual({{ok, ok}, [Query]}, playlist_fixture(Discard, [[Current, Owned#{<<"playing">> => true}]])),
    ?assertEqual({{ok, ok}, [Query]}, playlist_fixture(Discard, [[Owned#{<<"current">> => true}]])),
    ?assertEqual({{ok, ok}, [Query]}, playlist_fixture(Discard, [[Current, Owned#{<<"filename">> => <<"/other">>}]])).

playlist_advance_ipc_test() ->
    Current = #{<<"id">> => 41, <<"current">> => true},
    Next = #{<<"id">> => 43},
    Query = [<<"get_property">>, <<"playlist">>],
    Advance = fun(Sock) -> erm_mpv_proc:playlist_socket_call(advance_next, [41, 43], Sock) end,
    {Result, [Query, [<<"expand-properties">>, <<"set">>, Guard, <<"1">>]]} =
        playlist_fixture(Advance, [[Current, Next], null]),
    ?assertEqual({ok, ok}, Result),
    ?assertNotEqual(nomatch, binary:match(Guard, <<"playlist/0/id==41">>)),
    ?assertNotEqual(nomatch, binary:match(Guard, <<"playlist/1/id==43">>)),
    ?assertEqual({{ok, ok}, [Query]}, playlist_fixture(Advance, [[Next#{<<"current">> => true}]])),
    ?assertEqual({{error, playback_changed}, [Query]},
        playlist_fixture(Advance, [[Current, #{<<"id">> => 42}, Next]])).

playlist_advance_eof_race_test() ->
    Current = #{<<"id">> => 41, <<"current">> => true},
    Next = #{<<"id">> => 43},
    Query = [<<"get_property">>, <<"playlist">>],
    Advance = fun(Sock) -> erm_mpv_proc:playlist_socket_call(advance_next, [41, 43], Sock) end,
    %% EOF changed the current entry after the snapshot but before the guarded
    %% selection. The command fails harmlessly; confirm its successor without
    %% dispatching a second skip that could restart or skip that recording.
    Replies = [#{<<"error">> => <<"success">>, <<"data">> => [Current, Next]},
               #{<<"error">> => <<"property not found">>},
               #{<<"error">> => <<"success">>, <<"data">> =>
                   [maps:remove(<<"current">>, Current), Next#{<<"current">> => true}]}],
    {Result, Requests} = with_socket_replies(Advance, Replies, tcp),
    ?assertEqual({ok, ok}, Result),
    [Query, Guarded, Query] = [maps:get(<<"command">>, R) || R <- Requests],
    ?assertMatch([<<"expand-properties">>, <<"set">>, _, <<"1">>], Guarded).

playlist_advance_foreign_race_test() ->
    Current = #{<<"id">> => 41, <<"current">> => true},
    Next = #{<<"id">> => 43},
    Advance = fun(Sock) -> erm_mpv_proc:playlist_socket_call(advance_next, [41, 43], Sock) end,
    Replies = [#{<<"error">> => <<"success">>, <<"data">> => [Current, Next]},
               #{<<"error">> => <<"property not found">>},
               #{<<"error">> => <<"success">>, <<"data">> =>
                   [#{<<"id">> => 99, <<"current">> => true}]}],
    {Result, Requests} = with_socket_replies(Advance, Replies, tcp),
    ?assertEqual({error, playback_changed}, Result),
    ?assertEqual(3, length(Requests)).

playlist_fixture(Fun, Data) ->
    {Result, Requests} = with_socket_replies(Fun,
        [#{<<"error">> => <<"success">>, <<"data">> => D} || D <- Data], tcp),
    {Result, [maps:get(<<"command">>, R) || R <- Requests]}.

with_socket(Fun, Error) ->
    {Result, [Request]} = with_socket_replies(Fun, [#{<<"error">> => Error}]),
    {Result, Request}.

with_socket_replies(Fun, Replies) -> with_socket_replies(Fun, Replies, local).
with_socket_replies(Fun, Replies, Transport) ->
    Path=filename:join("/tmp","ecdj-mpv-test-"++integer_to_list(erlang:unique_integer([positive,monotonic]))++".sock"),
    Address=case Transport of local -> {ifaddr,{local,Path}}; tcp -> {ip,{127,0,0,1}} end,
    {ok,Listen}=gen_tcp:listen(0,[Address,binary,{active,false},{packet,line}]),
    Parent=self(),Ref=make_ref(),
    {Worker,Monitor}=spawn_monitor(fun()->
        {ok,Socket}=gen_tcp:accept(Listen,2000),
        Requests = lists:map(fun(Reply) ->
            {ok,Line}=gen_tcp:recv(Socket,0,2000),
            Request=jsx:decode(Line,[return_maps]),
            Packet=Reply#{<<"request_id">>=>maps:get(<<"request_id">>,Request)},
            ok=gen_tcp:send(Socket,[jsx:encode(Packet),<<"\n">>]),
            Request
        end, Replies),
        Parent!{Ref,Requests},gen_tcp:close(Socket)
    end),
    Target=case Transport of
        local -> Path;
        tcp ->
            {ok,Port}=inet:port(Listen),
            {ok,Client}=gen_tcp:connect({127,0,0,1},Port,[binary,{active,false}],1000),
            Client
    end,
    try
        Result=Fun(Target),
        receive
            {Ref,Requests}->{Result,Requests};
            {'DOWN',Monitor,process,Worker,Reason}->error({fixture_failed,Reason})
        after 3000->error(fixture_timeout)
        end
    after
        case Transport of tcp -> gen_tcp:close(Target); local -> ok end,
        gen_tcp:close(Listen),file:delete(Path),exit(Worker,kill),erlang:demonitor(Monitor,[flush])
    end.

%% Opt in on hosts with mpv and Unix IPC. The PCM driver needs no sound device.
real_gapless_pcm_test_() ->
    case os:getenv("ERM_DJ_TEST_PCM") of
        "1" -> {timeout, 20, fun real_gapless_pcm/0};
        _ -> []
    end.

real_gapless_pcm() ->
    Exe = os:find_executable("mpv"),
    ?assertNotEqual(false, Exe),
    Dir = filename:join("/tmp","erm-dj-pcm-"++os:getpid()++"-"++integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    Socket = filename:join(Dir,"mpv.sock"),
    Out = filename:join(Dir,"joined.pcm"),
    A = filename:join(Dir,"a.wav"), B = filename:join(Dir,"b.wav"),
    %% Split a deterministic signal off a decoder frame boundary.
    Signal = << <<((I*311 rem 20003)-10001):16/little-signed>> || I <- lists:seq(1,148013) >>,
    <<First:200006/binary,Second/binary>> = Signal,
    try
        ok = write_pcm_wav(A,First), ok = write_pcm_wav(B,Second),
        Flags = ["--no-config","--really-quiet","--no-video","--pause=yes","--volume=100",
                 "--audio-format=s16","--audio-channels=mono","--gapless-audio=weak",
                 "--prefetch-playlist=yes","--af=lavfi=[arealtime]","--ao=pcm","--ao-pcm-waveheader=no",
                 "--ao-pcm-file="++Out,"--input-ipc-server="++Socket,A],
        Player = open_port({spawn_executable,Exe},[exit_status,{args,Flags}]),
        try
            Anchor = await_pcm_entry(Socket,erlang:monotonic_time(millisecond)+5000),
            ?assertMatch({ok,{ok,_}},erm_mpv_proc:direct_mpv_call(stage_file,[Anchor,B,<<"wav">>],Socket)),
            ?assertEqual({ok,ok},erm_mpv_proc:direct_mpv_call(play,[],Socket)),
            receive {Player,{exit_status,Status}} -> ?assertEqual(0,Status)
            after 5000 -> error(mpv_did_not_finish)
            end,
            ?assertEqual({ok,Signal},file:read_file(Out))
        after
            case erlang:port_info(Player) of
                undefined -> ok;
                _ -> _ = erm_mpv_proc:direct_mpv_call(quit,[],Socket), catch port_close(Player)
            end
        end
    after file:del_dir_r(Dir) end.

await_pcm_entry(Socket,Deadline) ->
    case erm_mpv_proc:direct_mpv_call(get_property,[<<"playlist">>],Socket) of
        {ok,{ok,[#{<<"id">> := Id, <<"current">> := true}]}} -> Id;
        Other ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> timer:sleep(25), await_pcm_entry(Socket,Deadline);
                false -> error({mpv_startup_failed,Other})
            end
    end.

write_pcm_wav(Path,Data) ->
    Size = byte_size(Data),
    file:write_file(Path,<<"RIFF",(Size+36):32/little,"WAVEfmt ",16:32/little,1:16/little,
                           1:16/little,48000:32/little,96000:32/little,2:16/little,16:16/little,
                           "data",Size:32/little,Data/binary>>).
