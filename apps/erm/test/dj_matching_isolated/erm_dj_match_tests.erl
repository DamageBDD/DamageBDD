-module(erm_dj_match_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.
-include("erm_playlist.hrl").
-export([command/3]).

artist_and_genre_constraints_test() ->
    T = music(<<"one">>, <<"Massive Attack">>, [<<"trip hop">>, <<"downtempo">>], 90),
    ?assert(erm_dj_match:matches(T, #{artist => <<" MASSIVE ATTACK ">>})),
    ?assertNot(erm_dj_match:matches(T, #{artist => <<"Massive">>})),
    ?assert(erm_dj_match:matches(T, #{tags => [<<"TRIP HOP">>, <<"downtempo">>]})),
    ?assertNot(erm_dj_match:matches(T, #{tags => [<<"trip hop">>, <<"house">>]})),
    ?assert(erm_dj_match:matches(T#{tags => [<<"deep-house">>]}, #{tags => [<<"house">>]})),
    ?assertNot(erm_dj_match:matches(T#{tags => [<<"rockabilly">>]}, #{tags => [<<"rock">>]})).

source_constraint_survives_repeat_rotation_test() ->
    Track = music(<<"remote">>,<<"Artist">>,[<<"ambient">>],90),
    Remote = Track#{source=>ektoplazm_catalog},
    Cached = Track#{source=>ecdj,id=><<"manual">>},
    Local = Track#{source=>playlist,id=><<"local">>,tags=>[<<"ektoplazm">>,<<"ambient">>]},
    C = #{source=>ektoplazm,tags=>[<<"ambient">>]},
    ?assertEqual([Remote,Cached],erm_dj_match:constrain([Local,Remote,Cached],C,[])),
    ?assertEqual([Cached],erm_dj_match:constrain([Local,Remote,Cached],C,[<<"remote">>,<<"manual">>])),
    ?assertEqual([],erm_dj_match:constrain([Local],C,[])).

cached_only_is_hard_even_after_rotation_test() ->
    T = (music(<<"x">>,<<"A">>,[<<"ambient">>],90))#{source=>ektoplazm_catalog,album=><<"One">>},
    Cold = T#{id=><<"cold">>},
    Hot = T#{id=><<"hot">>,cached=>true},
    Manual = T#{source=>ecdj,id=><<"manual">>},
    Local = T#{source=>playlist,id=><<"local">>},
    C = #{source=>ektoplazm,cached_only=>true,album=><<"one">>,title=><<"X">>},
    ?assertEqual([Hot#{cached_only=>true}],erm_dj_match:constrain([Cold,Hot,Manual,Local],C,
                 [<<"manual">>,<<"hot">>])),
    ?assertEqual([],erm_dj_match:constrain([Cold,Local],C,[])),
    ?assertNot(erm_dj_match:matches(Hot,C#{album=><<"Somewhere">>})),
    ?assertNot(erm_dj_match:matches(Hot,C#{title=><<"x y">>})),
    ?assert(erm_dj_match:matches(Local,maps:remove(source,C))),
    ?assertEqual([Cold],erm_dj_match:constrain([Cold,Hot],maps:remove(cached_only,C),[<<"hot">>])).

cache_only_cold_source_returns_without_catalog_test() -> with_root(fun(D) ->
    start_playlist(D),start_dj(D,#{}),
    ?assertMatch({error,{empty_library,#{request:=#{cached_only:=true}}}},
                 erm_dj_match:recommend(#{source=>ektoplazm,cached_only=>true},[],8)),
    ?assertEqual(undefined,whereis(erm_dj_catalog))
end).

tempo_boundaries_and_unknown_test() ->
    T = music(<<"one">>, <<"Artist">>, [], 120),
    ?assert(erm_dj_match:matches(T, #{tempo => #{min => 120, max => 125}})),
    ?assert(erm_dj_match:matches(T#{bpm => 125}, #{tempo => #{min => 120, max => 125}})),
    ?assertNot(erm_dj_match:matches(T#{bpm => 125.1}, #{tempo => #{min => 120, max => 125}})),
    ?assert(erm_dj_match:matches(T, #{tempo => 125})),
    ?assertNot(erm_dj_match:matches(T, #{tempo => 126})),
    ?assertNot(erm_dj_match:matches(maps:remove(bpm,T), #{tempo => 120})),
    ?assertNot(erm_dj_match:matches(maps:remove(bpm,T), #{tempo => #{min => 20, max => 400}})),
    ?assert(erm_dj_match:matches(maps:remove(bpm,T), #{})).

tempo_metadata_validation_test() ->
    ?assertEqual(123.5, erm_dj_match:parse_bpm(<<" 123.5 ">>)),
    ?assertEqual(120, erm_dj_match:parse_bpm("120")),
    lists:foreach(fun(V) -> ?assertEqual(undefined, erm_dj_match:parse_bpm(V)) end,
        [0,19,401,-120,<<"120 BPM">>,<<"1e2">>,<<"NaN">>,<<"120;rm">>,undefined]).

playlist_conversion_test() ->
    T = #track{id=17,path="/music/file.flac",title="Teardrop",artist="Massive Attack",
        genre="Trip Hop;Downtempo",bpm=90},
    M = erm_dj_match:from_playlist(T),
    ?assertMatch(#{id:=<<"local:17">>,source:=playlist,playlist_id:=17,
        title:=<<"Teardrop">>,artist:=<<"Massive Attack">>,bpm:=90},M),
    ?assertEqual([<<"trip hop">>,<<"downtempo">>],maps:get(tags,M)),
    F = erm_dj_match:from_playlist(T#track{title=undefined,bpm=undefined}),
    ?assertEqual(<<"file">>,maps:get(title,F)),
    ?assertNot(maps:is_key(bpm,F)).

fractional_tempo_survives_conversion_test() ->
    Below=erm_dj_match:from_playlist(#track{id=1,path="/music/below.flac",bpm=124.6}),
    Above=erm_dj_match:from_playlist(#track{id=2,path="/music/above.flac",bpm=125.4}),
    Exact=erm_dj_match:from_playlist(#track{id=3,path="/music/exact.flac",bpm=125}),
    Request=#{tempo=>#{min=>125,max=>125}},
    ?assertNot(erm_dj_match:matches(Below,Request)),
    ?assertNot(erm_dj_match:matches(Above,Request)),
    ?assert(erm_dj_match:matches(Exact,Request)).

repeat_rotation_preserves_request_test() ->
    A=music(<<"a">>,<<"Artist">>,[<<"ambient">>],90),
    B=music(<<"b">>,<<"Artist">>,[<<"ambient">>],92),
    C=music(<<"c">>,<<"Other">>,[<<"house">>],125),
    Request=#{artist=><<"Artist">>,tags=>[<<"ambient">>]},
    ?assertEqual([B],erm_dj_match:constrain([A,B,C],Request,[<<"a">>])),
    ?assertEqual([B],erm_dj_match:constrain([A,B,C],Request,[<<"a">>,<<"b">>])),
    ?assertEqual([A],erm_dj_match:constrain([A],Request,[<<"a">>])),
    ?assertEqual([],erm_dj_match:constrain([C],Request,[])).

saved_playlist_v2_without_new_fields_test() -> with_root(fun(D) ->
    Path=audio(D,"old.flac"), StatePath=filename:join(D,"playlist.term"),
    Old=#{id=>7,path=>Path,artist=>"Existing artist",album=>"Existing album",
        genre=>"ambient",liked=>true,mtime=>42},
    ok=file:write_file(StatePath,term_to_binary(#{version=>2,tracks=>[Old],
        order=>[7],cur=>7,previous=>undefined,src_dirs=>[],mode=>keep_order})),
    application:set_env(erm,playlist_state_file,StatePath),
    {ok,_}=playlist:start_link(),
    {ok,T}=playlist:current(),
    ?assertMatch(#track{id=7,artist="Existing artist",liked=true,title=undefined,bpm=undefined},T),
    ?assertEqual(<<"old">>,maps:get(title,erm_dj_match:from_playlist(T)))
end).

ffprobe_title_tempo_persist_restart_test() -> with_root(fun(D) ->
    fake_probe(D,"TAG:title=Tagged title\nTAG:artist=Tagged artist\nTAG:genre=Deep House\nTAG:TBPM=123.5\n"),
    Path=audio(D,"tagged.flac"),
    start_playlist(D),
    ?assertEqual({ok,1},playlist:add_files([Path])),
    [{_,T}]=playlist:all(),
    ?assertMatch(#track{title="Tagged title",artist="Tagged artist",genre="Deep House",bpm=123.5},T),
    ok=gen_server:stop(playlist),
    {ok,_}=playlist:start_link(),
    [{_,Restored}]=playlist:all(),
    ?assertEqual(T,Restored)
end).

ffprobe_invalid_bpm_does_not_invent_tempo_test() -> with_root(fun(D) ->
    fake_probe(D,"TAG:title=Untimed\nTAG:bpm=unknown\nTAG:tempo=128\n"),
    Path=audio(D,"untimed.flac"),start_playlist(D),
    {ok,1}=playlist:add_files([Path]),
    [{_,T}]=playlist:all(),
    ?assertEqual(128,T#track.bpm)
end).

real_ecai_ranking_uses_only_hard_matches_test() -> with_root(fun(D) ->
    probe_script(D,"for track do :; done\ncase \"$track\" in\n"
        "*one.flac) printf 'TAG:title=One\\nTAG:artist=Requested\\nTAG:genre=house\\nTAG:bpm=120\\n' ;;\n"
        "*two.flac) printf 'TAG:title=Two\\nTAG:artist=Requested\\nTAG:genre=house\\nTAG:bpm=125\\n' ;;\n"
        "*) printf 'TAG:title=Wrong\\nTAG:artist=Other\\nTAG:genre=ambient\\nTAG:bpm=120\\n' ;;\nesac\n"),
    Paths=[audio(D,N)||N<-["one.flac","two.flac","other.flac"]],
    start_playlist(D),{ok,3}=playlist:add_files(Paths),
    start_dj(D,#{}),
    P=(erm_dj_policy:default())#{preferred_tags=>[<<"ambient">>]},
    ok=erm_dj:set_policy(P),
    {ok,Ranked}=erm_dj_match:recommend(#{artist=><<"Requested">>,tags=>[<<"house">>],
        tempo=>#{min=>119,max=>126}},[],10),
    ?assertEqual([<<"One">>,<<"Two">>],lists:sort([maps:get(title,T)||T<-Ranked])),
    lists:foreach(fun(T) ->
        ?assertEqual(<<"Requested">>,maps:get(artist,T)),
        ?assertEqual(<<"ecai-music-metadata/v1">>,maps:get(algorithm,maps:get(reasons,T)))
    end,Ranked),
    ?assertMatch({error,{no_matching_tracks,_}},erm_dj_match:recommend(#{artist=><<"Absent">>},[],10))
end).

first_request_indexes_configured_library_test() -> with_root(fun(D) ->
    Music=filename:join(D,"music"),ok=file:make_dir(Music),
    _=audio(Music,"new.flac"),
    fake_probe(D,"TAG:title=First request\nTAG:artist=Local Artist\nTAG:genre=ambient\nTAG:TBPM=90\n"),
    start_playlist(D),start_dj(D,#{}),
    Old=application:get_env(erm,media_dirs),
    try
        application:set_env(erm,media_dirs,[Music]),
        {ok,[T]}=erm_dj_match:recommend(#{tags=>[<<"ambient">>],tempo=>90},[],1),
        ?assertEqual(<<"First request">>,maps:get(title,T)),
        ?assertEqual(90,maps:get(bpm,T))
    after restore_env(media_dirs,Old) end
end).

nonempty_saved_playlist_is_refreshed_before_matching_test() -> with_root(fun(D) ->
    Music=filename:join(D,"music"),ok=file:make_dir(Music),
    Existing=audio(Music,"existing.flac"),_=audio(Music,"new.flac"),
    Id=erlang:phash2(Existing,16#7fffffff),
    Snapshot=#{version=>2,order=>[Id],cur=>Id,src_dirs=>[],
        tracks=>[#{id=>Id,path=>Existing,liked=>true,artist=>"Old folder name"}]},
    ok=file:write_file(filename:join(D,"playlist.term"),term_to_binary(Snapshot)),
    fake_probe(D,"TAG:title=Indexed track\nTAG:artist=Actual artist\nTAG:genre=ambient\nTAG:BPM=90\n"),
    application:set_env(erm,media_dirs,[Music]),
    start_playlist(D),start_dj(D,#{}),
    {ok,Tracks}=erm_dj_match:recommend(#{artist=><<"Actual artist">>,
        tags=>[<<"ambient">>],tempo=>90},[],8),
    ?assertEqual(2,length(Tracks)),
    ?assertMatch({ok,#track{id=Id,liked=true}},playlist:current()),
    ?assertMatch(#{audio_tracks:=2,genre_tagged:=2,bpm_tagged:=2},erm_dj_match:diagnostics())
end).

missing_metadata_is_reported_after_scan_test() -> with_root(fun(D) ->
    fake_probe(D,"TAG:artist=Artist\n"),
    Path=audio(D,"untagged.flac"),start_playlist(D),
    {ok,1}=playlist:add_files([Path]),start_dj(D,#{}),
    ?assertMatch({error,{no_matching_tracks,#{audio_tracks:=1,bpm_tagged:=0,
        before_tempo:=1,bpm_tagged_before_tempo:=0}}},
        erm_dj_match:recommend(#{artist=><<"Artist">>,tempo=>120},[],1)),
    ?assertMatch({error,{no_matching_tracks,#{genre_tagged:=0,before_genre:=1,
        genre_tagged_before_genre:=0}}},
        erm_dj_match:recommend(#{tags=>[<<"house">>]},[],1))
end).

diagnostics_does_not_start_dj_or_rescan_test() -> with_root(fun(D) ->
    start_playlist(D),_=playlist:ensure_scanned(),
    Before=playlist:scan_status(),
    ?assertMatch(#{audio_tracks:=0},erm_dj_match:diagnostics()),
    ?assertEqual(undefined,whereis(erm_dj)),
    ?assertEqual(Before,playlist:scan_status())
end).

real_ecai_ranking_preserves_fractional_bpm_test() -> with_root(fun(D) ->
    fake_probe(D,"TAG:title=Fractional\nTAG:bpm=123.5\n"),
    Path=audio(D,"fractional.flac"),start_playlist(D),{ok,1}=playlist:add_files([Path]),
    start_dj(D,#{}),
    {ok,[Ranked]}=erm_dj_match:recommend(#{tempo=>#{min=>123,max=>124}},[],10),
    ?assertEqual(123.5,maps:get(bpm,Ranked)),
    ?assert(maps:is_key(reasons,Ranked)),
    ?assertMatch({error,{no_matching_tracks,_}},erm_dj_match:recommend(#{tempo=>#{min=>124,max=>125}},[],10))
end).

cached_rows_cannot_reenter_as_local_tracks_test() -> with_root(fun(D) ->
    DataDir=filename:join(D,"ecdj"),Cache=filename:join(DataDir,"audio"),
    ok=filelib:ensure_dir(filename:join(Cache,"placeholder")),
    CachedPath=audio(Cache,"cached.flac"),OrphanPath=audio(Cache,"orphan.flac"),
    LocalPath=audio(D,"owned.flac"),
    Source= <<"https://ektoplazm.com/free-music/fixture">>,
    T=#{id=><<"cache">>,title=><<"Cached">>,artist=><<"Artist">>,tags=>[<<"ambient">>],
        local_path=>CachedPath,sha256=><<"fake">>,
        source_url=>Source,license=>#{url=><<"https://creativecommons.org/licenses/by-nc/4.0/">>},
        license_evidence=>#{page_url=>Source,html_sha256=>binary:encode_hex(crypto:hash(sha256,<<"test">>))}},
    write_catalogue(DataDir,[T]),
    start_playlist(D),{ok,3}=playlist:add_files([CachedPath,OrphanPath,LocalPath]),
    start_dj(D,#{commercial=>true}),
    {ok,[Only]}=erm_dj_match:candidates(),
    ?assertEqual(unicode:characters_to_binary(LocalPath),maps:get(path,Only)),
    ?assertEqual(playlist,maps:get(source,Only)),
    [CachedRow]=[R||{_,R=#track{path=P}}<-playlist:all(),P=:=CachedPath],
    ?assertEqual({error,track_changed},erm_dj_match:play(erm_dj_match:from_playlist(CachedRow)))
end).

cache_symlink_alias_cannot_become_local_playback_test() -> with_root(fun(D) ->
    Cache=filename:join([D,"ecdj","audio"]),ok=filelib:ensure_dir(filename:join(Cache,"placeholder")),
    Target=audio(Cache,"cached.flac"),Alias=filename:join(D,"alias.flac"),
    ok=file:make_symlink(Target,Alias),start_playlist(D),{ok,1}=playlist:add_files([Alias]),
    start_dj(D,#{}),
    ?assertEqual({ok,[]},erm_dj_match:candidates()),
    [{_,Row}]=playlist:all(),
    Selection=erm_dj_match:from_playlist(Row),
    ?assertEqual({error,track_changed},erm_dj_match:play(Selection)),
    ?assertEqual({error,track_changed},erm_dj_match:stage(Selection,?MODULE,1,make_ref()))
end).

staging_keeps_playlist_cursor_until_matching_entry_starts_test() -> with_root(fun(D) ->
    First=audio(D,"current.flac"),Second=audio(D,"next.flac"),
    start_playlist(D),{ok,2}=playlist:add_files([First,Second]),
    {ok,A}=playlist:sync_current_path(First),
    [B]=[T || {_,T=#track{path=P}} <- playlist:all(), P=:=Second],
    Selection=erm_dj_match:from_playlist(B),Ref=make_ref(),
    ?assertEqual({ok,Selection,17},erm_dj_match:stage(Selection,?MODULE,12,Ref)),
    Path=unicode:characters_to_binary(Second),
    receive {staged,Ref,[12,Path,local]} -> ok after 0 -> error(missing_command) end,
    ?assertEqual(undefined,get(erm_dj_job_ref)),
    ?assertEqual({ok,A},playlist:current()),
    ?assertEqual({ok,Selection},erm_dj_match:started(Selection)),
    ?assertEqual({ok,B},playlist:current())
end).

legacy_cache_staging_resolves_manifest_and_defers_accounting_test() -> with_root(fun(D) ->
    start_playlist(D),
    DataDir=filename:join(D,"ecdj"), Id=binary:encode_hex(crypto:hash(sha256,<<"next">>)),
    Url= <<"https://ektoplazm.com/free-music/fixture">>,
    Desc=#{id=>Id,media_kind=>full,title=><<"Next">>,artist=><<"Artist">>,tags=>[],
        archive_url=><<"https://ektoplazm.com/files/fixture-MP3.zip">>,source_url=>Url,
        license=>#{url=><<"https://creativecommons.org/licenses/by/4.0/">>},
        license_evidence=>#{page_url=>Url,html_sha256=>Id}},
    Audio= <<255,251,144,100,1,0:2400>>,
    {ok,Media}=erm_dj_media:store_track(Desc,Audio,filename:join(DataDir,"audio"),#{}),
    write_catalogue(DataDir,[Media]),start_dj(D,#{}),
    Row=#{source=>ecdj,id=>Id,path=><<"/bogus.flac">>},Ref=make_ref(),
    {ok,Resolved,17}=erm_dj_match:stage(Row,?MODULE,11,Ref),
    Path=unicode:characters_to_binary(maps:get(local_path,Media)),
    receive {staged,Ref,[11,Path,<<"mp3">>]} -> ok after 0 -> error(missing_command) end,
    ?assertEqual([],playlist:all()),
    ?assertEqual(#{},stored_feedback(DataDir)),
    ?assertEqual({ok,Resolved},erm_dj_match:started(Resolved)),
    ?assertMatch({ok,#track{}},playlist:current()),
    ?assertMatch(#{Id:=#{plays:=1}},stored_feedback(DataDir)),
    ok=file:write_file(Path,<<255,251,144,100,2,0:2400>>),
    ?assertEqual({error,cached_file_changed},erm_dj_match:stage(Row,?MODULE,11,Ref))
end).

command(stage_file,Args,3000) -> self() ! {staged,get(erm_dj_job_ref),Args}, {ok,17}.

stored_feedback(D) ->
    {ok,Bin}=file:read_file(filename:join(D,"catalogue.term")),
    {ecdj_state,1,State}=binary_to_term(Bin,[safe]),maps:get(feedback,State).

stale_local_selection_is_rechecked_before_playback_test() -> with_root(fun(D) ->
    Path=audio(D,"original.flac"),NewPath=audio(D,"replacement.flac"),
    start_playlist(D),{ok,1}=playlist:add_files([Path]),[{_,T}]=playlist:all(),
    Selection=erm_dj_match:from_playlist(T),
    true=ets:insert(playlist,T#track{path=NewPath}),
    ?assertEqual({error,track_changed},erm_dj_match:play(Selection)),
    true=ets:delete(playlist,T#track.id),
    ?assertEqual({error,track_not_in_library},erm_dj_match:play(Selection))
end).

music(Id,Artist,Tags,Bpm)->#{id=>Id,title=>Id,artist=>Artist,tags=>Tags,bpm=>Bpm}.
audio(D,Name)->P=filename:join(D,Name),ok=file:write_file(P,<<"fixture">>),P.
start_playlist(D)->
    application:set_env(erm,playlist_state_file,filename:join(D,"playlist.term")),
    {ok,_}=playlist:start_link(),ok.
start_dj(D,Extra)->
    O=Extra#{data_dir=>filename:join(D,"ecdj")},application:set_env(erm,dj,O),
    {ok,_}=erm_dj:start_link(O),ok.
write_catalogue(D,Tracks)->
    ok=filelib:ensure_dir(filename:join(D,"placeholder")),
    State=#{releases=>#{},tracks=>maps:from_list([{maps:get(id,T),T}||T<-Tracks]),
        feedback=>#{},recent=>[],policy=>undefined},
    file:write_file(filename:join(D,"catalogue.term"),term_to_binary({ecdj_state,1,State})).
fake_probe(D,Text)->probe_script(D,["cat <<'ERM_TAGS'\n",Text,"ERM_TAGS\n"]).
probe_script(D,Script)->
    Bin=filename:join(D,"bin"),ok=file:make_dir(Bin),P=filename:join(Bin,"ffprobe"),
    ok=file:write_file(P,["#!/bin/sh\n",Script]),
    ok=file:change_mode(P,8#700),true=os:putenv("PATH",Bin++":"++os:getenv("PATH","")),ok.
with_root(F)->
    D=filename:join("/tmp","erm-dj-match-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(D),OldPath=os:getenv("PATH"),
    OldDj=application:get_env(erm,dj),OldPlaylist=application:get_env(erm,playlist_state_file),
    OldDirs=application:get_env(erm,media_dirs),OldInterval=application:get_env(erm,playlist_scan_interval_ms),
    application:set_env(erm,media_dirs,[]),application:set_env(erm,playlist_scan_interval_ms,false),
    try F(D)
    after
        stop(erm_dj),stop(playlist),restore_env(dj,OldDj),restore_env(playlist_state_file,OldPlaylist),
        restore_env(media_dirs,OldDirs),restore_env(playlist_scan_interval_ms,OldInterval),
        case OldPath of false->os:unsetenv("PATH");_->os:putenv("PATH",OldPath) end,
        file:del_dir_r(D)
    end.
stop(Name)->case whereis(Name) of undefined->ok;_->gen_server:stop(Name) end.
restore_env(K,undefined)->application:unset_env(erm,K);
restore_env(K,{ok,V})->application:set_env(erm,K,V).
-endif.
