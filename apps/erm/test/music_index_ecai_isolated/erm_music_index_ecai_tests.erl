-module(erm_music_index_ecai_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.

playlist_extraction_to_native_ecai_roundtrip_test() -> with_library(fun(D,Music) ->
    Path = audio(Music,"source.flac"),start_all(),
    {ok,[Expected]} = erm_music_index:select(#{artist => <<"Export artist">>,
        tags => [<<"ambient">>],tempo => #{min => 83, max => 84}}),
    Export = filename:join(D,"native-local"),
    {ok,Info} = erm_music_index:export_ecai(Export),
    ?assertEqual(1,maps:get(docs,Info)),
    ?assertEqual(false,maps:get(audio_included,maps:get(provenance,Info))),
    {ok,Context} = ecai_music_index:load(Export),
    try
        {ok,[#{record := Actual}],#{truncated := false}} =
            ecai_music_index:search(Context,<<"forest export night">>,10),
        ?assertEqual(Expected,Actual),
        ?assertEqual(<<"Export artist">>,maps:get(artist,Actual)),
        ?assertEqual(<<"Night Album">>,maps:get(album,Actual)),
        ?assertEqual([<<"deep ambient">>,<<"downtempo">>],maps:get(tags,Actual)),
        ?assertEqual(83.5,maps:get(bpm,Actual)),
        ?assertEqual(unicode:characters_to_binary(Path),maps:get(path,Actual)),
        ?assertEqual(playlist,maps:get(source,Actual)),
        ?assertEqual(false,code:is_loaded(ecai))
    after ok = ecai_music_index:close(Context) end,
    assert_metadata_only(Export),
    ?assertEqual({ok,<<"original audio fixture">>},file:read_file(Path))
end).

cached_licence_and_provenance_survive_native_export_test() -> with_library(fun(D,_Music) ->
    Cache = filename:join([D,"ecdj","audio"]),
    ok = filelib:ensure_dir(filename:join(Cache,"placeholder")),
    Path = audio(Cache,"licensed.flac"),
    Source = <<"https://ektoplazm.com/free-music/export-fixture">>,
    Licence = #{url => <<"https://creativecommons.org/licenses/by-nc-sa/4.0/">>},
    Evidence = #{page_url => Source,
        html_sha256 => binary:encode_hex(crypto:hash(sha256,<<"licence page fixture">>))},
    Track = #{id => <<"licensed-export-fixture">>,title => <<"Licensed recording">>,
        artist => <<"Licensed artist">>,album => <<"Licensed album">>,
        tags => [<<"ambient">>],bpm => 91.25,local_path => Path,
        sha256 => binary:encode_hex(crypto:hash(sha256,<<"original audio fixture">>)),
        cache_root => Cache,source_url => Source,license => Licence,
        license_evidence => Evidence,source => ektoplazm},
    ok = write_catalogue(filename:join(D,"ecdj"),Track),start_all(),
    {ok,[Expected]} = erm_music_index:select(#{}),
    Export = filename:join(D,"native-licensed"),
    {ok,_} = erm_music_index:export_ecai(Export),
    {ok,Context} = ecai_music_index:load(Export),
    try
        {ok,[#{record := Actual}],#{truncated := false}} =
            ecai_music_index:search(Context,<<"licensed ambient">>,10),
        ?assertEqual(Expected,Actual),
        ?assertEqual(Licence,maps:get(license,Actual)),
        ?assertEqual(Evidence,maps:get(license_evidence,Actual)),
        ?assertEqual(Source,maps:get(source_url,Actual)),
        ?assertEqual(91.25,maps:get(bpm,Actual)),
        ?assertEqual(ecdj,maps:get(source,Actual)),
        ?assertEqual(false,code:is_loaded(ecai))
    after ok = ecai_music_index:close(Context) end,
    assert_metadata_only(Export),
    ?assertEqual({ok,<<"original audio fixture">>},file:read_file(Path))
end).

assert_metadata_only(Export) ->
    Files = filelib:fold_files(Export,".*",true,
        fun(P,Acc) -> [filename:split(P) -- filename:split(Export)|Acc] end,[]),
    ?assertEqual(lists:sort([["docstore","ecai_docstore.dets"],
        ["manifest.term"],["music-index.term"],["music.ecs"]]),lists:sort(Files)),
    {ok,<<"ECS1",_/binary>>} = file:read_file(filename:join(Export,"music.ecs")),ok.
start_all() ->
    {ok,_} = playlist:start_link(),{ok,_} = erm_dj:start_link(),
    {ok,_} = erm_music_index:start_link(),ok.
audio(D,N) ->
    Path = filename:join(D,N),ok = file:write_file(Path,<<"original audio fixture">>),Path.
write_catalogue(D,T) ->
    Data = #{releases => #{},tracks => #{maps:get(id,T) => T},
        feedback => #{},recent => [],policy => undefined},
    file:write_file(filename:join(D,"catalogue.term"),term_to_binary({ecdj_state,1,Data})).
with_library(F) ->
    D = filename:join("/tmp","erm-music-native-"++integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(D),Music = filename:join(D,"music"),ok = file:make_dir(Music),
    Bin = filename:join(D,"bin"),ok = file:make_dir(Bin),
    Probe = filename:join(Bin,"ffprobe"),
    ok = file:write_file(Probe,
        <<"#!/bin/sh\nprintf 'TAG:title=Forest recording\\nTAG:artist=Export artist\\nTAG:album=Night Album\\nTAG:genre=Deep Ambient;Downtempo\\nTAG:bpm=83.5\\n'\n">>),
    ok = file:change_mode(Probe,8#700),
    Env = [{K,application:get_env(erm,K)} || K <-
        [dj,music_index,media_dirs,playlist_state_file,playlist_scan_interval_ms]],
    OldPath = os:getenv("PATH"),true = os:putenv("PATH",Bin++":"++os:getenv("PATH","")),
    application:set_env(erm,dj,#{data_dir => filename:join(D,"ecdj"),commercial => false}),
    application:set_env(erm,music_index,#{path => filename:join(D,"music.index")}),
    application:set_env(erm,playlist_state_file,filename:join(D,"playlist.term")),
    application:set_env(erm,playlist_scan_interval_ms,false),
    application:set_env(erm,media_dirs,[Music]),
    try F(D,Music)
    after
        lists:foreach(fun stop/1,[erm_music_index,erm_dj,playlist]),
        lists:foreach(fun({K,undefined}) -> application:unset_env(erm,K);
            ({K,{ok,V}}) -> application:set_env(erm,K,V) end,Env),
        case OldPath of false -> os:unsetenv("PATH"); _ -> os:putenv("PATH",OldPath) end,
        file:del_dir_r(D)
    end.
stop(Name) -> case whereis(Name) of undefined -> ok; _ -> gen_server:stop(Name) end.
-endif.
