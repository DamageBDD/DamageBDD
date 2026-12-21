-module(erm_dj_scan_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.
-include("erm_playlist.hrl").

restored_nonempty_queue_refreshes_and_discovers_test() -> with_root(fun(D) ->
    OldDir=dir(D,"old"),NewDir=dir(D,"new"),
    Old=audio(OldDir,"old.flac"),New=audio(NewDir,"new.flac"),
    Explicit=audio(D,"explicit.flac"),
    fake_probe(D,"TAG:title=Found title\nTAG:artist=Found artist\nTAG:genre=ambient\nTAG:TBPM=90\n",false),
    write_snapshot(D,[#{id=>7,path=>Old,liked=>true,cid=><<"saved-cid">>},
                       #{id=>8,path=>Explicit}],[7,8],7,[OldDir]),
    application:set_env(erm,media_dirs,[NewDir]),start(D),
    ?assertEqual({ok,3},playlist:ensure_scanned()),
    Rows=playlist:all(),
    ?assertEqual([Old,Explicit,New],[T#track.path||{_,T}<-Rows]),
    {ok,T}=playlist:current(),
    ?assertMatch(#track{id=7,liked=true,cid = <<"saved-cid">>,title="Found title",genre="ambient",bpm=90},T),
    ?assertEqual(lists:sort([OldDir,NewDir]),lists:sort(playlist:sources())),
    ?assertMatch(#{phase:=ready,processed:=3,probe_failures:=0,ffprobe_available:=true},playlist:scan_status())
end).

slow_scan_keeps_reads_responsive_and_coalesces_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),_=audio(Music,"one.flac"),
    fake_probe(D,"TAG:title=One\n",true),
    application:set_env(erm,media_dirs,[Music]),start(D),
    wait_file(filename:join(D,"started")),
    {Micros,[]} = timer:tc(fun playlist:all/0),?assert(Micros < 100000),
    ?assertEqual(error,playlist:current()),
    Parent=self(),[spawn(fun()->Parent!{result,playlist:ensure_scanned()} end)||_<-[1,2]],
    timer:sleep(30),ok=file:write_file(filename:join(D,"release"),<<>>),
    ?assertEqual({ok,1},receive {result,R1}->R1 after 3000->timeout end),
    ?assertEqual({ok,1},receive {result,R2}->R2 after 3000->timeout end),
    ?assertEqual(1,probe_count(D))
end).

clear_cancels_inflight_scan_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),_=audio(Music,"one.flac"),fake_probe(D,"TAG:title=One\n",true),
    application:set_env(erm,media_dirs,[Music]),start(D),wait_file(filename:join(D,"started")),
    Parent=self(),spawn(fun()->Parent!{scan_reply,playlist:ensure_scanned()} end),
    timer:sleep(30),ok=playlist:clear(),
    ?assertEqual({error,scan_cancelled},receive {scan_reply,R}->R after 1000->timeout end),
    ok=file:write_file(filename:join(D,"release"),<<>>),timer:sleep(50),
    ?assertEqual([],playlist:all()),?assertMatch(#{phase:=idle},playlist:scan_status())
end).

playlist_crash_cancels_scan_worker_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),_=audio(Music,"one.flac"),fake_probe(D,"",true),
    application:set_env(erm,media_dirs,[Music]),start(D),wait_file(filename:join(D,"started")),
    Owner=whereis(playlist),{monitors,Monitors}=process_info(Owner,monitors),
    [Worker]=[P||{process,P}<-Monitors,is_pid(P)],Mon=erlang:monitor(process,Worker),
    unlink(Owner),exit(Owner,kill),
    ?assertEqual(killed,receive {'DOWN',Mon,process,Worker,R}->R after 1000->timeout end)
end).

live_likes_cid_and_cursor_survive_scan_commit_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),A=audio(Music,"a.flac"),B=audio(Music,"b.flac"),
    fake_probe(D,"TAG:title=Updated\n",true),
    write_snapshot(D,[#{id=>7,path=>A},#{id=>8,path=>B}],[7,8],7,[Music]),
    application:set_env(erm,media_dirs,[]),start(D),wait_file(filename:join(D,"started")),
    ok=playlist:set_current(8),ok=playlist:toggle_like_current(),ok=playlist:update_cid(8,<<"new-cid">>),
    ok=file:write_file(filename:join(D,"release"),<<>>),{ok,2}=playlist:ensure_scanned(),
    {ok,T}=playlist:current(),?assertMatch(#track{id=8,liked=true,cid = <<"new-cid">>,title="Updated"},T),
    ?assertEqual([7,8],[T0#track.id||{_,T0}<-playlist:all()])
end).

untagged_probe_cached_across_rescan_and_restart_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),_=audio(Music,"untagged.flac"),fake_probe(D,"",false),
    application:set_env(erm,media_dirs,[Music]),start(D),{ok,1}=playlist:ensure_scanned(),
    {ok,1}=playlist:rescan_all(),?assertEqual(1,probe_count(D)),
    gen_server:stop(playlist),start(D),{ok,1}=playlist:ensure_scanned(),
    ?assertEqual(1,probe_count(D)),
    [{_,T}]=playlist:all(),?assertEqual(undefined,T#track.bpm),?assertEqual(undefined,T#track.genre)
end).

unavailable_sources_preserve_rows_and_report_test() -> with_root(fun(D) ->
    Missing=filename:join(D,"offline"),P=filename:join(Missing,"song.flac"),
    write_snapshot(D,[#{id=>7,path=>P,genre=>"ambient"}],[7],7,[Missing]),
    start(D),?assertEqual({ok,1},playlist:ensure_scanned()),
    ?assertMatch({ok,#track{id=7,path=P}},playlist:current()),
    ?assertMatch(#{missing_dirs:=[Missing],last_error:={no_media_dirs_available,[Missing]}},playlist:scan_status())
end).

missing_probe_reported_without_discarding_tracks_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),_=audio(Music,"one.flac"),
    true=os:putenv("PATH",dir(D,"empty-bin")),
    application:set_env(erm,media_dirs,[Music]),start(D),{ok,1}=playlist:ensure_scanned(),
    ?assertMatch(#{ffprobe_available:=false,probe_failures:=1,last_error:=ffprobe_not_found},playlist:scan_status())
end).

configured_dirs_changed_during_scan_restart_waiters_test() -> with_root(fun(D) ->
    ADir=dir(D,"a"),BDir=dir(D,"b"),_=audio(ADir,"one.flac"),B=audio(BDir,"two.flac"),
    fake_probe(D,"TAG:title=Changed source\n",true),
    application:set_env(erm,media_dirs,[ADir]),start(D),wait_file(filename:join(D,"started")),
    Parent=self(),spawn(fun()->Parent!{old_waiter,playlist:ensure_scanned()} end),timer:sleep(20),
    application:set_env(erm,media_dirs,[BDir]),
    spawn(fun()->Parent!{new_waiter,playlist:ensure_scanned()} end),timer:sleep(20),
    ok=file:write_file(filename:join(D,"release"),<<>>),
    ?assertEqual({ok,1},receive {old_waiter,R1}->R1 after 3000->timeout end),
    ?assertEqual({ok,1},receive {new_waiter,R2}->R2 after 3000->timeout end),
    ?assertMatch([{_,#track{path=B}}],playlist:all())
end).

installing_ffprobe_invalidates_recent_scan_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),_=audio(Music,"one.flac"),
    true=os:putenv("PATH",dir(D,"empty-bin")),
    application:set_env(erm,media_dirs,[Music]),start(D),{ok,1}=playlist:ensure_scanned(),
    ?assertMatch(#{ffprobe_available:=false},playlist:scan_status()),
    fake_probe(D,"TAG:genre=ambient\nTAG:bpm=90\n",false),
    true=os:putenv("PATH",filename:join(D,"bin")++":/usr/bin:/bin"),
    {ok,1}=playlist:ensure_scanned(),
    ?assertMatch([{_,#track{genre="ambient",bpm=90}}],playlist:all())
end).

periodic_scan_discovers_new_music_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),_=audio(Music,"one.flac"),fake_probe(D,"TAG:title=Music\n",false),
    application:set_env(erm,media_dirs,[Music]),application:set_env(erm,playlist_scan_interval_ms,1000),
    start(D),{ok,1}=playlist:ensure_scanned(),_=audio(Music,"two.flac"),
    wait_tracks(2,150),?assertEqual(2,probe_count(D))
end).

fresh_scan_honours_keep_order_mode_test() -> with_root(fun(D) ->
    Music=dir(D,"music"),A=audio(Music,"a.flac"),B=audio(Music,"b.flac"),fake_probe(D,"",false),
    application:set_env(erm,media_dirs,[Music]),application:set_env(erm,media_playlist_mode,keep_order),
    start(D),{ok,2}=playlist:ensure_scanned(),
    ?assertEqual([A,B],[T#track.path||{_,T}<-playlist:all()])
end).

wait_tracks(_Count,0)->error(periodic_scan_did_not_complete);
wait_tracks(Count,N)->case length(playlist:all()) of Count->ok;_->timer:sleep(10),wait_tracks(Count,N-1) end.

start(D)->application:set_env(erm,playlist_state_file,filename:join(D,"playlist.term")),
    {ok,_}=playlist:start_link(),ok.
dir(D,N)->P=filename:join(D,N),ok=file:make_dir(P),P.
audio(D,N)->P=filename:join(D,N),ok=file:write_file(P,<<"fixture">>),P.
write_snapshot(D,Tracks,Order,Current,Dirs)->
    ok=file:write_file(filename:join(D,"playlist.term"),term_to_binary(
        #{version=>2,tracks=>Tracks,order=>Order,cur=>Current,src_dirs=>Dirs,mode=>keep_order})).
fake_probe(D,Tags,Slow)->
    Bin=dir(D,"bin"),P=filename:join(Bin,"ffprobe"),
    Wait=case Slow of true->["while [ ! -e '",D,"/release' ]; do /bin/sleep 0.01; done\n"];false->[] end,
    ok=file:write_file(P,["#!/bin/sh\nprintf '1\\n' >> '",D,"/count'\n: > '",D,"/started'\n",Wait,
        "/bin/cat <<'TAGS'\n",Tags,"TAGS\n"]),ok=file:change_mode(P,8#700),
    true=os:putenv("PATH",Bin++":"++os:getenv("PATH","")),ok.
probe_count(D)->{ok,B}=file:read_file(filename:join(D,"count")),length(binary:split(B,<<"\n">>,[global]))-1.
wait_file(P)->wait_file(P,200).
wait_file(_P,0)->error(probe_did_not_start);
wait_file(P,N)->case filelib:is_file(P) of true->ok;false->timer:sleep(10),wait_file(P,N-1) end.
with_root(F)->
    D=filename:join("/tmp","erm-scan-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(D),Keys=[playlist_state_file,media_dirs,playlist_scan_interval_ms,media_playlist_mode],
    Old=[{K,application:get_env(erm,K)}||K<-Keys],OldPath=os:getenv("PATH"),
    application:set_env(erm,media_dirs,[]),application:set_env(erm,playlist_scan_interval_ms,false),
    try F(D) after
        case whereis(playlist) of undefined->ok;_->gen_server:stop(playlist) end,
        [case V of undefined->application:unset_env(erm,K);{ok,X}->application:set_env(erm,K,X) end||{K,V}<-Old],
        case OldPath of false->os:unsetenv("PATH");_->os:putenv("PATH",OldPath) end,
        file:del_dir_r(D)
    end.
-endif.
