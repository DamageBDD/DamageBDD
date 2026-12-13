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
        {ok,L}->gen_tcp:close(L),file:delete(Path),[fun cached_audio_ipc/0,fun legacy_and_failure_ipc/0];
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

with_socket(Fun,Error) ->
    Path=filename:join("/tmp","ecdj-mpv-test-"++integer_to_list(erlang:unique_integer([positive,monotonic]))++".sock"),
    {ok,Listen}=gen_tcp:listen(0,[{ifaddr,{local,Path}},binary,{active,false},{packet,line}]),
    Parent=self(),Ref=make_ref(),
    {Worker,Monitor}=spawn_monitor(fun()->
        {ok,Socket}=gen_tcp:accept(Listen,2000),
        {ok,Line}=gen_tcp:recv(Socket,0,2000),
        Request=jsx:decode(Line,[return_maps]),
        ok=gen_tcp:send(Socket,[jsx:encode(#{<<"request_id">>=>maps:get(<<"request_id">>,Request),<<"error">>=>Error}),<<"\n">>]),
        Parent!{Ref,Request},gen_tcp:close(Socket)
    end),
    try
        Result=Fun(Path),
        receive
            {Ref,Request}->{Result,Request};
            {'DOWN',Monitor,process,Worker,Reason}->error({fixture_failed,Reason})
        after 3000->error(fixture_timeout)
        end
    after
        gen_tcp:close(Listen),file:delete(Path),exit(Worker,kill),erlang:demonitor(Monitor,[flush])
    end.
