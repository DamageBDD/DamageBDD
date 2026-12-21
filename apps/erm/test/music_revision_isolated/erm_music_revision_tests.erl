-module(erm_music_revision_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.
-include("erm_playlist.hrl").

queue_changes_leave_music_revision_stable_test() -> with_root(fun(D) ->
    P = audio(D,"one.flac"), Q = audio(D,"two.flac"),
    true = register(erm_music_index,self()),
    start(D), {ok,2} = playlist:add_files([P,Q]),
    Revision = playlist:music_revision(),
    ?assertMatch({Pid,N} when is_pid(Pid) andalso is_integer(N) andalso N > 0,Revision),
    {Revision,Rows} = playlist:music_snapshot(),
    ?assertEqual(lists:sort([P,Q]),lists:sort([T#track.path || T <- Rows])),
    drain(),
    ok = playlist:shuffle(),
    ok = playlist:set_current((hd(Rows))#track.id),
    ok = playlist:toggle_like_current(),
    ok = playlist:update_cid((hd(Rows))#track.id,<<"cid">>),
    {ok,_} = playlist:sync_current_path(P),
    ?assertEqual(Revision,playlist:music_revision()),
    receive catalogue_changed -> error(unexpected_catalogue_invalidation) after 0 -> ok end,
    ok = playlist:clear(),
    Changed = playlist:music_revision(),
    ?assertEqual(element(2,Revision)+1,element(2,Changed)),
    ?assertEqual({Changed,[]},playlist:music_snapshot()),
    receive catalogue_changed -> ok after 1000 -> error(missing_catalogue_notification) end
end).

membership_scans_and_restart_update_revision_test() -> with_root(fun(D) ->
    Music = filename:join(D,"music"), ok = file:make_dir(Music),
    P = audio(Music,"one.flac"), _Q = audio(Music,"two.flac"),
    start(D),
    R0 = playlist:music_revision(),
    {ok,1} = playlist:add_files([P]), R1 = changed(R0),
    {ok,2} = playlist:add_files(Music,true), R2 = changed(R1),
    {ok,1} = playlist:sync_from_paths([P],P), R3 = changed(R2),
    application:set_env(erm,media_dirs,[Music]),
    {ok,2} = playlist:load_default(keep_order), R4 = changed(R3),
    {ok,2} = playlist:rescan_all(), R5 = changed(R4),
    %% Unchanged tags still need an availability refresh after a completed scan.
    {ok,2} = playlist:rescan_all(), _R6 = changed(R5),
    Owner = whereis(playlist), ok = gen_server:stop(playlist),
    start(D), {NewOwner,_} = playlist:music_revision(),
    ?assertNotEqual(Owner,NewOwner)
end).

changed({Pid,N}) ->
    R = playlist:music_revision(), ?assertEqual({Pid,N+1},R), R.
start(D) ->
    application:set_env(erm,playlist_state_file,filename:join(D,"playlist.term")),
    {ok,_} = playlist:start_link(), {ok,_} = playlist:ensure_scanned(), ok.
audio(D,N) -> P=filename:join(D,N),ok=file:write_file(P,<<"fixture">>),P.
drain() -> receive catalogue_changed -> drain() after 0 -> ok end.
with_root(F) ->
    D=filename:join("/tmp","erm-music-revision-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(D), Bin=filename:join(D,"empty-bin"),ok=file:make_dir(Bin),
    Keys=[playlist_state_file,media_dirs,playlist_scan_interval_ms],
    Old=[{K,application:get_env(erm,K)} || K <- Keys], OldPath=os:getenv("PATH"),
    application:set_env(erm,media_dirs,[]),application:set_env(erm,playlist_scan_interval_ms,false),
    true=os:putenv("PATH",Bin),
    try F(D) after
        case whereis(playlist) of undefined -> ok; _ -> gen_server:stop(playlist) end,
        case whereis(erm_music_index) of Pid when Pid =:= self() -> unregister(erm_music_index); _ -> ok end,
        [case V of undefined->application:unset_env(erm,K);{ok,X}->application:set_env(erm,K,X) end || {K,V} <- Old],
        case OldPath of false -> os:unsetenv("PATH"); _ -> os:putenv("PATH",OldPath) end,
        file:del_dir_r(D)
    end.
-endif.
