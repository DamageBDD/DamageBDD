-module(erm_default_music_index_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.
-behaviour(supervisor).
-export([init/1]).

%% The test supervisor starts the actual playlist/index specs returned by ERM's
%% userspace callback, without unrelated MPV, voice, GTK or terminal processes.
init([Specs]) -> {ok,{#{strategy => one_for_one,intensity => 3,period => 5},Specs}}.

default_index_builds_at_boot_without_a_query_test() -> with_library(fun(D,_Music) ->
    application:unset_env(erm,music_index),
    Expected=filename:join([D,"state","erm","music-metadata.index"]),
    ?assertEqual(Expected,erm_music_index:default_path()),
    ?assertEqual(Expected,erm_music_index:path()),
    Sup=start_media(),
    try
        Status=ready(),
        ?assertEqual(Expected,maps:get(path,Status)),
        ?assertEqual(1,maps:get(tracks,Status)),
        ?assertEqual(false,maps:get(loaded,Status)),
        ?assertMatch({ok,_},erm_music_index_data:load(Expected)),
        ?assertEqual(undefined,whereis(erm_dj)),
        ?assertEqual(false,code:is_loaded(ecai))
    after stop_sup(Sup) end
end).

default_index_restores_at_boot_and_reuses_postings_test() -> with_library(fun(D,_Music) ->
    application:set_env(erm,music_index,#{}),
    Sup=start_media(), _=ready(), stop_sup(Sup),
    Calls=probe_count(D),
    {ok,Before}=file:read_file(erm_music_index:default_path()),
    Sup2=start_media(),
    try
        Status=ready(),
        ?assertEqual(true,maps:get(loaded,Status)),
        ?assertEqual(1,maps:get(tracks,Status)),
        ?assertEqual(0,maps:get(postings_builds,Status)),
        ?assert(maps:get(postings_reuses,Status)>=1),
        ?assertEqual(0,maps:get(writes,Status)),
        ?assertEqual(Calls,probe_count(D)),
        ?assertEqual({ok,Before},file:read_file(erm_music_index:default_path()))
    after stop_sup(Sup2) end
end).

corrupt_default_index_rebuilds_at_boot_test() -> with_library(fun(_D,_Music) ->
    Path=erm_music_index:default_path(),
    ok=filelib:ensure_dir(Path),ok=file:write_file(Path,<<"corrupt snapshot">>),
    Sup=start_media(),
    try
        Status=ready(),
        ?assertEqual(false,maps:get(loaded,Status)),
        ?assertEqual(1,maps:get(tracks,Status)),
        ?assertEqual(undefined,maps:get(last_error,Status)),
        ?assertMatch({ok,_},erm_music_index_data:load(Path))
    after stop_sup(Sup) end
end).

explicit_index_path_does_not_load_the_default_test() -> with_library(fun(D,_Music) ->
    Sup=start_media(),_=ready(),stop_sup(Sup),
    Default=erm_music_index:default_path(),{ok,Before}=file:read_file(Default),
    Override=filename:join(D,"configured/music.index"),
    application:set_env(erm,music_index,#{path=>Override}),
    ?assertEqual(Override,erm_music_index:path()),
    Sup2=start_media(),
    try
        Status=ready(),
        ?assertEqual(Override,maps:get(path,Status)),
        ?assertEqual(false,maps:get(loaded,Status)),
        ?assertMatch({ok,_},erm_music_index_data:load(Override)),
        ?assertEqual({ok,Before},file:read_file(Default))
    after stop_sup(Sup2) end
end).

custom_playlist_location_selects_its_sibling_default_test() -> with_library(fun(D,_Music) ->
    Playlist=filename:join(D,"custom-location/playlist.term"),
    application:set_env(erm,playlist_state_file,Playlist),
    Expected=filename:join(D,"custom-location/music-metadata.index"),
    ?assertEqual(Expected,erm_music_index:path()),
    Sup=start_media(),
    try
        Status=ready(),
        ?assertEqual(Expected,maps:get(path,Status)),
        ?assertMatch({ok,_},erm_music_index_data:load(Expected))
    after stop_sup(Sup) end
end).

path_inspection_does_not_start_workers_test() -> with_library(fun(_D,_Music) ->
    _=erm_music_index:path(),_=erm_music_index:default_path(),
    ?assertEqual(undefined,whereis(erm_music_index)),
    ?assertEqual(undefined,whereis(playlist))
end).

start_media() ->
    {ok,{_,Specs}}=erm_sup:init([userspace]),
    Media=[S || S<-Specs,lists:member(maps:get(id,S),[playlist,erm_music_index])],
    ?assertEqual([playlist,erm_music_index],[maps:get(id,S)||S<-Media]),
    {ok,Sup}=supervisor:start_link(?MODULE,[Media]),Sup.
stop_sup(Sup) -> unlink(Sup),gen_server:stop(Sup,shutdown,infinity).
ready() -> ready(erlang:monotonic_time(millisecond)+5000).
ready(Deadline) ->
    Status=erm_music_index:status(),
    case maps:get(phase,Status) of
        ready -> Status;
        _ ->
            case erlang:monotonic_time(millisecond)<Deadline of
                true -> receive after 5 -> ready(Deadline) end;
                false -> error({index_never_ready,Status})
            end
    end.
probe_count(D) ->
    case file:read_file(filename:join(D,"probes")) of
        {ok,B}->length(binary:split(B,<<"\n">>,[global]))-1;
        {error,enoent}->0
    end.
with_library(F) ->
    D=filename:join("/tmp","erm-default-index-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(D),Music=filename:join(D,"music"),ok=file:make_dir(Music),
    ok=file:write_file(filename:join(Music,"boot.flac"),<<"local audio fixture">>),
    Bin=filename:join(D,"bin"),ok=file:make_dir(Bin),Probe=filename:join(Bin,"ffprobe"),
    ok=file:write_file(Probe,["#!/bin/sh\nprintf 'probe\\n' >> '",D,"/probes'\n",
        "printf 'TAG:title=Boot title\\nTAG:artist=Boot artist\\nTAG:genre=Ambient\\nTAG:bpm=83.5\\n'\n"]),
    ok=file:change_mode(Probe,8#700),
    OldOs=[{K,os:getenv(K)}||K<-["PATH","XDG_STATE_HOME"]],
    OldEnv=[{K,application:get_env(erm,K)}||K<-
        [music_index,media_dirs,playlist_state_file,playlist_scan_interval_ms,
         dj,media_enabled,tts,whisper_trigger,userspace_hlwm_enabled]],
    true=os:putenv("PATH",Bin++":"++os:getenv("PATH","")),
    true=os:putenv("XDG_STATE_HOME",filename:join(D,"state")),
    application:unset_env(erm,music_index),application:unset_env(erm,playlist_state_file),
    application:set_env(erm,media_dirs,[Music]),
    application:set_env(erm,playlist_scan_interval_ms,false),
    application:set_env(erm,dj,#{enabled=>false,data_dir=>filename:join(D,"ecdj")}),
    application:set_env(erm,media_enabled,true),
    application:set_env(erm,tts,#{enabled=>false}),
    application:set_env(erm,whisper_trigger,#{enabled=>false}),
    application:set_env(erm,userspace_hlwm_enabled,false),
    try F(D,Music)
    after
        lists:foreach(fun(Name)->case whereis(Name) of
            undefined->ok;_->gen_server:stop(Name) end end,[erm_music_index,playlist]),
        lists:foreach(fun({K,undefined})->application:unset_env(erm,K);
            ({K,{ok,V}})->application:set_env(erm,K,V) end,OldEnv),
        lists:foreach(fun({K,false})->os:unsetenv(K);({K,V})->os:putenv(K,V) end,OldOs),
        file:del_dir_r(D)
    end.
-endif.
