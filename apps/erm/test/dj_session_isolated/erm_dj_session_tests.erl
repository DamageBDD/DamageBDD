-module(erm_dj_session_tests).
-include_lib("eunit/include/eunit.hrl").

-ifndef(erm_isolated).
isolated_test_() -> erm_isolated_runner:suite(?FILE, ?MODULE, "run.sh").
-else.

session_test_()->
    {foreach,fun setup/0,fun cleanup/1,[
        fun idle_start/0,fun requested_music/0,fun owned_eof_advances/0,
        fun repeated_next_finishes_the_same_selection/0,fun failed_download_uses_next_slot/0,fun canceled_fetch_never_plays/0,
        fun failed_download_uses_ranked_backlog/0,fun failed_selection_is_bounded/0,
        fun next_after_failed_batch_tries_fresh_candidates/0,fun fetch_timeout_uses_next_candidate/0,
        fun previous_returns_to_played_track/0,fun previous_does_not_consume_history_on_failure/0,
        fun previous_cancels_pending_next/0,fun no_previous_keeps_current_request/0,
        fun foreign_eof_ignored/0,fun external_stop_stays_stopped/0,
        fun external_pause_cancels_matching/0,fun stale_plan_ignored/0,
        fun disabled_cancels_matching/0,fun no_match_preserves_playback/0,
        fun bad_followup_keeps_auto/0,fun no_match_while_paused/0,fun no_match_with_auto_off/0,
        fun rejected_plan_consumes_held_eof/0,fun eof_during_probe/0,
        fun failed_current_tries_one_alternative/0,fun active_transport/0,
        fun playback_error_no_loop/0,fun explicit_voice/0,fun voice_failure_keeps_the_mix/0,fun voice_cancel/0,fun microphone_levels/0,
        fun eof_during_cancelled_voice_advances/0,fun eof_during_failed_voice_advances/0,
        fun manual_toggle/0,fun stop_cancels_plan/0,fun invalid_request/0,
        fun keep_open_eof_advances/0,fun skip_during_keep_open_pause/0,fun skip_from_paused/0,
        fun external_pause_during_selection_completion/0,fun pause_probe_timeout/0,fun superseded_pause_probe/0,fun manual_pause_holds_eof/0,fun false_eof_ignored/0,fun selection_resumes_paused_player/0,
        fun missing_metadata_explained/0,fun unmatched_ektoplazm_filters/0,fun unavailable_probe_explained/0,fun stale_scan_progress_ignored/0,
        fun model_progress_and_failure/0,fun catalog_stage_and_fetch_title/0,fun source_and_quota_errors/0,fun prepare_errors_explained/0,
        fun cache_mismatch_not_reported_as_scan_failure/0,fun failed_probe_explained/0,fun unavailable_empty_library_explained/0
    ]}.
setup() ->
    erm_dj_session_fixture:reset(),
    {ok,P} = erm_dj_session:start_link((fixture_options())#{prefetch_limit=>0}),
    P.
fixture_options() ->
    M = erm_dj_session_fixture,
    #{intent_module=>M,match_module=>M,player_module=>M,voice_module=>M,observe_player=>false}.
cleanup(P)->gen_server:stop(P),ets:delete(erm_dj_session_fixture).
idle_start()->
    S=erm_dj_session:status(),?assertEqual(idle,maps:get(phase,S)),
    ?assertEqual(false,maps:get(active,S)),?assertEqual(0,count(plays)),
    ?assertEqual(0,count(captures)),?assertEqual(0,count(starts)).
requested_music()->
    play(),S=erm_dj_session:status(),?assertEqual(true,maps:get(active,S)),
    ?assertMatch(#{tags:=[<<"ambient">>]},maps:get(context,S)),
    ?assertMatch(#{title:=<<"a">>},maps:get(current,S)).
owned_eof_advances()->
    play(),ended(count(entry),<<"eof">>),wait(fun()->count(plays)=:=2 end),
    wait_idle(),?assertMatch(#{title:=<<"b">>},maps:get(current,erm_dj_session:status())).
repeated_next_finishes_the_same_selection()->
    catalog_rows(),
    erm_dj_session_fixture:set(delay,200),
    erm_dj_session_fixture:set({delay,<<"one">>},200),
    ok=erm_dj_session:next(),
    #{job:=#{kind:=match,ref:=Matching}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session:next(),
    ?assertMatch(#{job:=#{ref:=Matching}},sys:get_state(erm_dj_session)),
    wait(fun()->count({prepare,<<"one">>})=:=1 end),
    #{job:=#{kind:=prepare,ref:=Preparing}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session:next(),ok=erm_dj_session:next(),
    ?assertMatch(#{job:=#{ref:=Preparing}},sys:get_state(erm_dj_session)),
    wait_idle(),
    ?assertEqual(1,count(plays)),
    ?assertMatch(#{current:=#{id:=<<"one">>},queue:=[#{id:=<<"two">>}|_]},erm_dj_session:status()),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertEqual(2,count(plays)),
    ?assertMatch(#{current:=#{id:=<<"two">>}},erm_dj_session:status()).

%% Run these with the same start_link options used by a configured desktop.
%% The older foreground-only tests above deliberately disable speculation.
prefetch_test_() ->
    [with_options(#{}, fun default_depth_and_native_advance/0),
     with_options(#{queue_depth=>4}, fun() ->
         ?assertMatch(#{prefetch:=#{limit:=3}},erm_dj_session:status())
     end),
     with_options(#{queue_depth=>4,prefetch_limit=>0}, fun disabled_prefetch/0),
     with_options(#{prefetch_limit=>1}, fun refill_local_tail/0),
     with_options(#{prefetch_limit=>3}, fun configured_depth_and_failure/0),
     with_options(#{prefetch_limit=>2}, fun exhausted_prefetch_can_recover/0),
     with_options(#{prefetch_limit=>2}, fun disable_during_lookahead/0),
     with_options(#{prefetch_limit=>1}, fun next_while_preparing/0),
     with_options(#{prefetch_limit=>1}, fun paused_mix_holds_staged_track/0),
     with_options(#{prefetch_limit=>1}, fun failed_staged_open/0),
     with_options(#{prefetch_limit=>1}, fun failed_staged_open_uses_backlog/0),
     with_options(#{prefetch_limit=>1}, fun consecutive_staged_errors_are_bounded/0),
     with_options(#{prefetch_limit=>1}, fun staged_eof_without_native_start/0),
     with_options(#{prefetch_limit=>1}, fun stalled_open_uses_next_once/0),
     with_options(#{prefetch_limit=>2}, fun defer_download_behind_cached_head/0),
     with_options(#{prefetch_limit=>1}, fun stale_watch_cannot_skip/0),
     with_options(#{prefetch_limit=>1}, fun native_transition_during_append/0),
     with_options(#{prefetch_limit=>1}, fun new_request_during_retiring_append/0),
     with_options(#{prefetch_limit=>1}, fun previous_during_retired_start/0),
     with_options(#{prefetch_limit=>1}, fun failed_previous_after_retired_start/0),
     with_options(#{prefetch_limit=>1}, fun cancel_inflight_append/0),
     with_options(#{prefetch_limit=>1}, fun external_next_uses_stage/0),
     with_options(#{prefetch_limit=>1}, fun previous_after_native_transition/0),
     with_options(#{prefetch_limit=>1}, fun external_stop_discards_stage/0),
     with_options(#{prefetch_limit=>1}, fun respect_foreign_playlist/0)].

with_options(Options, Test) ->
    {setup,fun() ->
        erm_dj_session_fixture:reset(),
        Saved = application:get_env(erm,dj_session),
        ok = application:set_env(erm,dj_session,maps:merge(fixture_options(),Options)),
        {ok,Pid} = erm_dj_session:start_link(),
        {Pid,Saved}
    end, fun({Pid,Saved}) ->
        try cleanup(Pid) after
            case Saved of
                undefined -> application:unset_env(erm,dj_session);
                {ok,Previous} -> application:set_env(erm,dj_session,Previous)
            end
        end
    end, fun(_) -> Test end}.

default_depth_and_native_advance() ->
    ranked([<<"one">>,<<"two">>,<<"three">>,<<"four">>,<<"five">>]),
    hold_track(<<"two">>), hold_track(<<"three">>),
    ok = erm_dj_session:next(),
    SecondWorker = preparing(<<"two">>),
    ?assertMatch(#{current:=#{id:=<<"one">>}, busy:=false, prefetch:=#{limit:=2}},
                 erm_dj_session:status()),
    ?assertEqual(undefined,count({prepare,<<"three">>})),
    SecondWorker ! continue_prepare,
    ThirdWorker = preparing(<<"three">>),
    Entry = staged(<<"two">>),
    ?assertEqual(undefined,count({prepare,<<"four">>})),
    ThirdWorker ! continue_prepare,
    wait_ready(2),
    Old = count(entry),
    ok = erm_dj_session_fixture:promote(Entry,<<"eof">>),
    wait(fun() -> current_id() =:= <<"two">> end),
    %% Duplicate/stale events cannot play a second track or trigger a fetch twice.
    ended(Old,<<"eof">>), started(Entry),
    wait_ready(2),
    ?assertEqual(1,count(plays)),
    wait(fun() -> count({started,<<"two">>}) =:= 1 end),
    ?assertEqual(1,count({prepare,<<"two">>})),
    ?assertEqual(1,count({prepare,<<"three">>})),
    ?assertEqual(1,count({prepare,<<"four">>})),
    ?assertEqual(undefined,count({prepare,<<"five">>})),
    ?assertEqual(<<"two">>,current_id()).

disabled_prefetch() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok = erm_dj_session:next(), wait_idle(),
    ?assertMatch(#{prefetch:=#{limit:=0,ready:=0}},erm_dj_session:status()),
    ?assertEqual(undefined,count({prepare,<<"two">>})),
    ?assertEqual(1,length(count(rows))),
    ended(count(entry),<<"eof">>),
    wait(fun()->current_id() =:= <<"two">> end),
    ?assertEqual(2,count(plays)),
    ?assertEqual(1,count({prepare,<<"two">>})).

refill_local_tail() ->
    %% The initial ranked page contains just the current track. Finding its
    %% successor must run before EOF even when the matcher returns local paths.
    Rows = [#{id=>Id,title=>Id,source=>playlist,playlist_id=>Id,path=><<"/local/",Id/binary,".flac">>}
            || Id <- [<<"a">>,<<"b">>,<<"c">>]],
    erm_dj_session_fixture:set(missing,{single,Rows}),
    ok = erm_dj_session:next(), wait_idle(),
    _ = staged(<<"b">>), wait_ready(1),
    ok = erm_dj_session:next(),
    wait(fun() -> current_id() =:= <<"b">> end),
    _ = staged(<<"c">>),
    ?assertEqual(1,count(plays)),
    wait(fun() -> count({started,<<"b">>}) =:= 1 end),
    ?assertEqual(undefined,count({prepare,<<"b">>})).

configured_depth_and_failure() ->
    ranked([<<"one">>,<<"bad">>,<<"two">>,<<"three">>,<<"four">>,<<"five">>]),
    erm_dj_session_fixture:set({fail,<<"bad">>},true),
    ok = erm_dj_session:next(), wait_idle(), wait_ready(3),
    ?assertMatch(#{phase:=playing,current:=#{id:=<<"one">>},
                   prefetch:=#{limit:=3,staged:=#{id:=<<"two">>}}},erm_dj_session:status()),
    lists:foreach(fun(Id) -> ?assertEqual(1,count({prepare,Id})) end,
                  [<<"bad">>,<<"two">>,<<"three">>,<<"four">>]),
    ?assertEqual(undefined,count({prepare,<<"five">>})),
    ?assertEqual(1,count(plays)).

exhausted_prefetch_can_recover() ->
    [First,Second,Third|Untried] = Ids = [integer_to_binary(N) || N <- lists:seq(1,40)],
    ranked(Ids),
    Upcoming = tl(Ids),
    lists:foreach(fun(Id) -> erm_dj_session_fixture:set({fail,Id},true) end, Upcoming),
    ok = erm_dj_session:next(),
    wait(fun() ->
        #{prefetch:=#{state:=State}} = erm_dj_session:status(), State =:= unavailable
    end),
    ok = erm_dj_session:enable(true),
    ?assertMatch(#{phase:=playing,current:=#{id:=First},last_error:=undefined,
                   prefetch:=#{state:=unavailable,ready:=0,error:=quota_exhausted}},
                 erm_dj_session:status()),
    ?assertEqual(1,count(recommend_calls)),
    lists:foreach(fun(Id) -> ?assertEqual(1,count({prepare,Id})) end, [First,Second,Third]),
    lists:foreach(fun(Id) -> ?assertEqual(undefined,count({prepare,Id})) end, Untried),
    lists:foreach(fun(Id) -> erm_dj_session_fixture:set({fail,Id},false) end, Upcoming),
    ok = erm_dj_session:next(),
    wait(fun() -> current_id() =:= Third end),
    wait_ready(2),
    ?assertEqual(2,count(plays)),
    ?assertEqual(2,count({prepare,Third})).

disable_during_lookahead() ->
    ranked([<<"one">>,<<"two">>,<<"three">>,<<"four">>]),
    hold_track(<<"three">>),
    ok = erm_dj_session:next(), wait_idle(),
    ThirdWorker = preparing(<<"three">>),
    Staged = staged(<<"two">>), Current = count(entry),
    ok = erm_dj_session:enable(false),
    ThirdWorker ! continue_prepare,
    wait(fun() -> length(count(rows)) =:= 1 end),
    started(Staged), ended(Current,<<"eof">>), sync(),
    ?assertMatch(#{enabled:=false,queue:=[],prefetch:=#{ready:=0}},erm_dj_session:status()),
    ?assertEqual(Current,count(entry)),
    ?assertEqual(undefined,count({started,<<"two">>})),
    ?assertEqual(undefined,count({prepare,<<"four">>})).

next_while_preparing() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    hold_track(<<"two">>),
    ok = erm_dj_session:next(),
    Worker = preparing(<<"two">>),
    ok = erm_dj_session:next(), ok = erm_dj_session:next(),
    ?assertEqual(<<"one">>,current_id()),
    ?assert(is_process_alive(Worker)),
    Worker ! continue_prepare,
    wait(fun() -> current_id() =:= <<"two">> end),
    _ = staged(<<"three">>),
    ?assertEqual(1,count({prepare,<<"two">>})).

paused_mix_holds_staged_track() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok = erm_dj_session:next(), wait_idle(), wait_ready(1),
    ok = erm_dj_session:request(<<"pause">>), wait_idle(),
    erm_dj_session_fixture:set(eof,true),
    eof_event(), sync(), wait_idle(),
    ?assertMatch(#{phase:=paused,current:=#{id:=<<"one">>}},erm_dj_session:status()),
    ?assertEqual(undefined,count({started,<<"two">>})),
    ?assertEqual(1,count(plays)).

failed_staged_open() ->
    ranked([<<"one">>,<<"two">>]),
    ok = erm_dj_session:next(), wait_idle(), wait_ready(1),
    Stage = staged(<<"two">>),
    ok = erm_dj_session_fixture:start_entry(Stage,<<"eof">>),
    sync(),
    ?assertEqual(undefined,count({started,<<"two">>})),
    ended(Stage,<<"error">>), sync(), wait_idle(),
    ?assertEqual(undefined,count({started,<<"two">>})),
    ?assertEqual(1,count(plays)).

failed_staged_open_uses_backlog() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok=erm_dj_session:next(),wait_ready(1),
    Stage=staged(<<"two">>),
    ok=erm_dj_session_fixture:start_entry(Stage,<<"eof">>),
    ended(Stage,<<"error">>),
    wait(fun()->current_id()=:= <<"three">> end),
    ?assertEqual(undefined,count({started,<<"two">>})),
    ?assertEqual(1,count({prepare,<<"two">>})),
    ?assertEqual(2,count(plays)).

consecutive_staged_errors_are_bounded() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok=erm_dj_session:next(),wait_ready(1),
    Second=staged(<<"two">>),
    ok=erm_dj_session_fixture:promote(Second,<<"error">>),
    _=staged(<<"three">>),
    ended(Second,<<"error">>),sync(),
    ?assertMatch(#{enabled:=false,last_error:=track_playback_failed},
                 erm_dj_session:status()),
    ?assertEqual(undefined,count({started,<<"three">>})).

stalled_open_uses_next_once() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok=erm_dj_session:next(),wait_ready(1),
    Stage=staged(<<"two">>),
    ok=erm_dj_session_fixture:start_entry(Stage,<<"eof">>),
    #{staged:=#{opening:=Token}}=sys:get_state(erm_dj_session),
    whereis(erm_dj_session)!{opening_timeout,Stage,Token},
    wait(fun()->current_id()=:= <<"three">> end),
    whereis(erm_dj_session)!{opening_timeout,Stage,Token},
    sync(),?assertEqual(2,count(plays)),
    ?assertEqual(undefined,count({started,<<"two">>})).

defer_download_behind_cached_head() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    {ranked,[A,B,C]}=count(missing),
    erm_dj_session_fixture:set(missing,{ranked,[A#{cached=>true},B#{cached=>true},C]}),
    ok=erm_dj_session:next(),wait_ready(1),
    ?assertMatch(#{prefetch:=#{state:=ready}},erm_dj_session:status()),
    ?assertEqual(undefined,count({prepare,<<"three">>})),
    ok=erm_dj_session_fixture:promote(staged(<<"two">>),<<"eof">>),
    _=staged(<<"three">>),
    ?assertEqual(1,count({prepare,<<"three">>})).

staged_eof_without_native_start() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok=erm_dj_session:next(),wait_ready(1),
    Old=count(entry),ended(Old,<<"eof">>),ended(Old,<<"eof">>),
    wait(fun()->current_id()=:= <<"two">> end,200),
    ?assertEqual(1,count(plays)),
    ?assertEqual(1,count({prepare,<<"two">>})),
    wait_ready(1),
    ?assertMatch(#{current:=#{id:= <<"two">>},enabled:=true},erm_dj_session:status()).

stale_watch_cannot_skip() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok=erm_dj_session:next(),wait_ready(1),
    Old=count(entry),Id=staged(<<"two">>),
    ended(Old,<<"eof">>),
    #{staged:=#{watch:=Token}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session_fixture:promote(Id,<<"eof">>),wait_ready(1),
    whereis(erm_dj_session)!{stage_eof,Old,Id,Token},sync(),
    ?assertEqual(<<"two">>,current_id()),
    ended(Id,<<"eof">>),
    #{staged:=#{watch:=NextToken,entry:=Next}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session:enable(false),
    whereis(erm_dj_session)!{stage_eof,Id,Next,NextToken},sync(),
    ?assertMatch(#{enabled:=false,current:=#{id:= <<"two">>}},erm_dj_session:status()).

native_transition_during_append() ->
    {Id,Worker} = append_in_progress(),
    ok = erm_dj_session_fixture:promote(Id,<<"eof">>),
    sync(),
    Worker ! continue_stage,
    wait(fun() -> current_id() =:= <<"two">> end),
    wait(fun() -> count({started,<<"two">>}) =:= 1 end),
    ?assertEqual(1,count(plays)).

new_request_during_retiring_append() ->
    {Id,Worker}=append_in_progress(),
    ok=erm_dj_session:request(<<"slow ambient">>),
    ?assertMatch(#{staging:=#{retiring:=true}},sys:get_state(erm_dj_session)),
    %% MPV's append happened, but the session has not received its ID yet.
    %% The observer must wait for that exact ID instead of cancelling the
    %% user's replacement request as an unrelated playback change.
    ok=erm_dj_session_fixture:promote(Id,<<"eof">>),sync(),
    ?assertMatch(#{enabled:=true,busy:=true},erm_dj_session:status()),
    Worker!continue_stage,
    wait(fun()->current_id()=:=<<"three">> end),wait_idle(),
    ?assertMatch(#{phase:=playing,last_error:=undefined,enabled:=true},erm_dj_session:status()),
    ?assertEqual(2,count(plays)).

previous_during_retired_start() ->
    Worker=retired_start_during_previous(),
    ?assertMatch(#{current:=#{id:=<<"three">>},busy:=true,stage:=fetching},erm_dj_session:status()),
    Worker!continue_prepare,wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"one">>},can_previous:=false,last_error:=undefined},erm_dj_session:status()),
    ?assertEqual(2,count(plays)).

failed_previous_after_retired_start() ->
    Worker=retired_start_during_previous(),
    erm_dj_session_fixture:set({fail,<<"one">>},{error,{http_status,404}}),
    Worker!continue_prepare,wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"three">>},can_previous:=true,enabled:=true,
                   last_error:={catalog_fetch,{http_status,404}},queue:=[#{id:=<<"four">>}]},
                 erm_dj_session:status()),
    ?assertEqual(1,count(plays)).

retired_start_during_previous() ->
    ranked([<<"one">>,<<"two">>,<<"three">>,<<"four">>]),
    ok=erm_dj_session:next(),wait_idle(),wait_ready(1),
    ok=erm_dj_session_fixture:promote(staged(<<"two">>),<<"eof">>),
    wait(fun()->current_id()=:=<<"two">> end),wait_ready(1),
    Old=count(entry),Id=staged(<<"three">>),hold_track(<<"one">>),
    %% The native playlist moves first; observer packets are delivered after
    %% the UI's Previous call to reproduce the connection-order race.
    erm_dj_session_fixture:set(rows,[case R of
        #{<<"id">>:=Id}->R#{<<"current">>=>true};
        _->maps:remove(<<"current">>,R)
    end || R<-count(rows)]),
    erm_dj_session_fixture:set(entry,Id),
    ok=erm_dj_session:previous(),Worker=preparing(<<"one">>),
    ended(Old,<<"eof">>),started(Id),event(#{<<"event">>=><<"file-loaded">>}),sync(),
    Worker.

cancel_inflight_append() ->
    {_,Worker} = append_in_progress(),
    ok = erm_dj_session:enable(false),
    Worker ! continue_stage,
    wait(fun() -> length(count(rows)) =:= 1 end),
    ?assertEqual(<<"one">>,current_id()),
    ?assertEqual(undefined,count({started,<<"two">>})).

append_in_progress() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    erm_dj_session_fixture:set({hold_stage,<<"two">>},self()),
    ok = erm_dj_session:next(),
    receive
        {appended,<<"two">>,Id,Worker} -> {Id,Worker}
    after 1000 -> error(missing_native_append)
    end.

external_next_uses_stage() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok = erm_dj_session:next(), wait_idle(), wait_ready(1),
    ok = erm_dj_session_fixture:promote(staged(<<"two">>),<<"stop">>),
    wait(fun() -> current_id() =:= <<"two">> end),
    _ = staged(<<"three">>),
    wait(fun() -> count({started,<<"two">>}) =:= 1 end),
    ?assertEqual(1,count(plays)).

external_stop_discards_stage() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    ok = erm_dj_session:next(), wait_idle(), wait_ready(1),
    ended(count(entry),<<"stop">>),
    wait(fun() -> maps:get(enabled,erm_dj_session:status()) =:= false end),
    wait(fun() -> length(count(rows)) =:= 1 end),
    ?assertEqual(undefined,count({started,<<"two">>})),
    ?assertEqual(undefined,count({prepare,<<"three">>})),
    ?assertEqual(1,count(plays)).

respect_foreign_playlist() ->
    ranked([<<"one">>,<<"two">>,<<"three">>]),
    hold_track(<<"two">>),
    ok = erm_dj_session:next(), wait_idle(),
    Worker = preparing(<<"two">>),
    [Current] = count(rows),
    Foreign = #{<<"id">>=>999,<<"filename">>=><<"/radio.flac">>},
    erm_dj_session_fixture:set(rows,[Current,Foreign]),
    Worker ! continue_prepare,
    wait(fun() -> count({stage_attempt,<<"two">>}) =:= 1 end),
    ?assertEqual([Current,Foreign],count(rows)),
    ok = erm_dj_session_fixture:promote(999,<<"eof">>),
    sync(), wait_idle(),
    ?assertEqual(999,count(entry)),
    ?assertEqual(1,count(plays)).

ranked(Ids) ->
    Rows = [#{id=>Id,source=>ektoplazm_catalog,tags=>[<<"ambient">>],title=>Id,
              artist=><<"Artist">>,score=>17} || Id <- Ids],
    erm_dj_session_fixture:set(missing,{ranked,Rows}).

hold_track(Id) -> erm_dj_session_fixture:set({hold,Id},self()).
preparing(Id) ->
    receive {preparing,Id,P} -> P after 1000 -> error({not_preparing,Id}) end.
staged(Id) ->
    wait(fun() -> lists:any(fun(#{<<"id">>:=Entry}) ->
        case count({staged,Entry}) of #{id:=Id} -> true; _ -> false end
    end, count(rows)) end),
    hd([E || #{<<"id">>:=E} <- count(rows), #{id:=I} <- [count({staged,E})], I =:= Id]).
current_id() ->
    case erm_dj_session:status() of #{current:=#{id:=Id}} -> Id; _ -> undefined end.
wait_ready(N) ->
    wait(fun() -> case erm_dj_session:status() of
        #{prefetch:=#{ready:=N,staged:=#{}}} -> true; _ -> false
    end end).
started(Id) -> event(#{<<"event">>=><<"start-file">>,<<"playlist_entry_id">>=>Id}).
failed_download_uses_next_slot()->
    catalog_rows(),erm_dj_session_fixture:set({fail,<<"one">>},true),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"two">>}},erm_dj_session:status()),
    ?assertEqual(1,count(plays)).

failed_download_uses_ranked_backlog()->
    catalog_rows(),
    lists:foreach(fun(Id)->erm_dj_session_fixture:set({fail,Id},{error,{http_status,404}}) end,
                  [<<"one">>,<<"two">>,<<"three">>]),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertMatch(#{phase:=playing,current:=#{id:=<<"four">>}},erm_dj_session:status()),
    ?assertEqual(1,count(recommend_calls)),
    ?assertEqual(1,count(plays)).

failed_selection_is_bounded()->
    Ids=[integer_to_binary(N)||N<-lists:seq(1,40)],
    Rows=[#{id=>Id,source=>ektoplazm_catalog,score=>1}||Id<-Ids],
    %% Even a backend ignoring the requested result limit cannot cause an
    %% unbounded series of album downloads or wrap around to a failed row.
    erm_dj_session_fixture:set(missing,{rows,Rows}),
    lists:foreach(fun(Id)->erm_dj_session_fixture:set({fail,Id},true) end,Ids),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertMatch(#{phase:=error,last_error:={catalog_fetch,quota_exhausted}},erm_dj_session:status()),
    lists:foreach(fun(Id)->?assertEqual(1,count({prepare,Id})) end,lists:sublist(Ids,8)),
    lists:foreach(fun(Id)->?assertEqual(undefined,count({prepare,Id})) end,lists:nthtail(8,Ids)),
    ?assertEqual(1,count(recommend_calls)),?assertEqual(0,count(plays)).

fetch_timeout_uses_next_candidate()->
    catalog_rows(),hold_track(<<"one">>),
    ok=erm_dj_session:next(),Worker=preparing(<<"one">>),
    #{job:=#{ref:=Ref}}=sys:get_state(erm_dj_session),
    whereis(erm_dj_session)!{job_timeout,Ref},wait_idle(),
    ?assertNot(is_process_alive(Worker)),
    ?assertEqual(<<"two">>,current_id()),?assertEqual(1,count(plays)).

next_after_failed_batch_tries_fresh_candidates()->
    Ids=[integer_to_binary(N)||N<-lists:seq(1,12)],ranked(Ids),
    lists:foreach(fun(Id)->erm_dj_session_fixture:set({fail,Id},true) end,lists:sublist(Ids,8)),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertMatch(#{phase:=error},erm_dj_session:status()),
    ?assertEqual(undefined,count({prepare,<<"9">>})),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertEqual(<<"9">>,current_id()),
    lists:foreach(fun(Id)->?assertEqual(1,count({prepare,Id})) end,lists:sublist(Ids,8)),
    ?assertEqual(2,count(recommend_calls)),?assertEqual(1,count(plays)).

previous_returns_to_played_track()->
    play(),?assertMatch(#{can_previous:=false},erm_dj_session:status()),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertEqual(<<"b">>,current_id()),?assertMatch(#{can_previous:=true},erm_dj_session:status()),
    ok=erm_dj_session:previous(),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"a">>},can_previous:=false,queue:=[#{id:=<<"b">>}]},
                 erm_dj_session:status()),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"b">>},can_previous:=true},erm_dj_session:status()),
    ?assertEqual(4,count(plays)).

previous_does_not_consume_history_on_failure()->
    catalog_rows(),ok=erm_dj_session:next(),wait_idle(),
    ok=erm_dj_session:next(),wait_idle(),hold_track(<<"one">>),
    erm_dj_session_fixture:set({fail,<<"one">>},{error,{http_status,404}}),
    ok=erm_dj_session:previous(),Worker=preparing(<<"one">>),
    #{job:=#{ref:=Ref}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session:previous(),ok=erm_dj_session:previous(),
    ?assertMatch(#{job:=#{ref:=Ref}},sys:get_state(erm_dj_session)),
    ?assertEqual(<<"two">>,current_id()),?assertEqual(2,count(plays)),
    Worker!continue_prepare,wait_idle(),
    ?assertMatch(#{enabled:=true,current:=#{id:=<<"two">>},can_previous:=true,
                   last_error:={catalog_fetch,{http_status,404}}},erm_dj_session:status()),
    erm_dj_session_fixture:set({fail,<<"one">>},false),
    erm_dj_session_fixture:set({hold,<<"one">>},undefined),
    ok=erm_dj_session:previous(),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"one">>},can_previous:=false},erm_dj_session:status()),
    ?assertEqual(3,count(plays)).

previous_cancels_pending_next()->
    catalog_rows(),ok=erm_dj_session:next(),wait_idle(),
    ok=erm_dj_session:next(),wait_idle(),hold_track(<<"three">>),
    ok=erm_dj_session:next(),Worker=preparing(<<"three">>),
    ok=erm_dj_session:previous(),wait_idle(),
    ?assertNot(is_process_alive(Worker)),
    ?assertMatch(#{current:=#{id:=<<"one">>},queue:=[#{id:=<<"two">>},#{id:=<<"three">>}|_]},
                 erm_dj_session:status()),
    erm_dj_session_fixture:set({hold,<<"three">>},undefined),
    ok=erm_dj_session:next(),wait_idle(),?assertEqual(<<"two">>,current_id()),
    ok=erm_dj_session:next(),wait_idle(),?assertEqual(<<"three">>,current_id()),
    ?assertEqual(5,count(plays)).

no_previous_keeps_current_request()->
    catalog_rows(),hold_track(<<"one">>),
    ok=erm_dj_session:next(),Worker=preparing(<<"one">>),
    #{job:=#{ref:=Ref}}=sys:get_state(erm_dj_session),
    ?assertEqual({error,no_previous_track},erm_dj_session:previous()),
    ?assertMatch(#{job:=#{ref:=Ref}},sys:get_state(erm_dj_session)),
    Worker!continue_prepare,wait_idle(),?assertEqual(<<"one">>,current_id()).

previous_after_native_transition()->
    ranked([<<"one">>,<<"two">>,<<"three">>,<<"four">>]),
    ok=erm_dj_session:next(),wait_idle(),wait_ready(1),
    ok=erm_dj_session_fixture:promote(staged(<<"two">>),<<"eof">>),
    wait(fun()->current_id()=:=<<"two">> end),wait_ready(1),
    ok=erm_dj_session:previous(),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"one">>},can_previous:=false},erm_dj_session:status()),
    wait_ready(1),ok=erm_dj_session:next(),
    wait(fun()->current_id()=:=<<"two">> end),wait_ready(1),
    ?assertEqual(2,count(plays)),
    ?assertMatch(#{can_previous:=true},erm_dj_session:status()).

canceled_fetch_never_plays()->
    catalog_rows(),erm_dj_session_fixture:set({delay,<<"one">>},250),
    ok=erm_dj_session:next(),wait(fun()->count({prepare,<<"one">>})=:=1 end),
    ok=erm_dj_session:enable(false),timer:sleep(280),
    ?assertEqual(0,count(plays)),?assertEqual([],maps:get(queue,erm_dj_session:status())).
catalog_rows()->
    Rows=[#{id=>Id,source=>ektoplazm_catalog,tags=>[<<"ambient">>],title=>Id,
            artist=><<"Artist">>,score=>17}||Id<-[<<"one">>,<<"two">>,<<"three">>,<<"four">>]],
    erm_dj_session_fixture:set(missing,{rows,Rows}).
foreign_eof_ignored()->
    play(),ended(999,<<"eof">>),sync(),?assertEqual(1,count(plays)).
external_stop_stays_stopped()->
    play(),Id=count(entry),ended(Id,<<"stop">>),sync(),
    ?assertEqual(false,maps:get(active,erm_dj_session:status())),
    ended(Id,<<"eof">>),sync(),?assertEqual(1,count(plays)).
external_pause_cancels_matching()->
    play(),erm_dj_session_fixture:set(delay,300),ok=erm_dj_session:next(),
    event(#{<<"event">>=><<"property-change">>,<<"name">>=><<"pause">>,<<"data">>=>true}),
    sync(),timer:sleep(330),?assertEqual(1,count(plays)),
    ?assertEqual(paused,maps:get(phase,erm_dj_session:status())).
stale_plan_ignored()->
    ok=erm_dj_session:request(<<"slow request">>),
    #{job:=#{ref:=Ref}}=sys:get_state(erm_dj_session),
    ok=erm_dj_session:request(<<"jazz">>),wait_idle(),
    whereis(erm_dj_session)!{dj_result,Ref,{ok,#{action=>select,context=>#{tags=>[<<"bad">>]}}}},
    whereis(erm_dj_session)!{intent_phase,Ref,ollama},
    sync(),?assertEqual(1,count(plays)),
    ?assertMatch(#{context:=#{tags:=[<<"jazz">>]},stage:=playing,planner:=local},erm_dj_session:status()).
disabled_cancels_matching()->
    play(),erm_dj_session_fixture:set(delay,300),ok=erm_dj_session:next(),
    ok=erm_dj_session:enable(false),timer:sleep(330),
    ?assertEqual(1,count(plays)),?assertEqual(false,maps:get(active,erm_dj_session:status())).
no_match_preserves_playback()->
    play(),erm_dj_session_fixture:set(missing,true),ok=erm_dj_session:request(<<"unknown">>),
    wait_idle(),?assertEqual(1,count(plays)),
    ?assertEqual(no_matching_music,maps:get(last_error,erm_dj_session:status())).
missing_metadata_explained()->
    D=#{audio_tracks=>2,bpm_tagged=>0,request=>#{tempo=>120},
        before_tempo=>2,bpm_tagged_before_tempo=>0,scan=>#{ffprobe_available=>true}},
    R={no_matching_tracks,D},erm_dj_session_fixture:set(missing,{error,R}),
    ok=erm_dj_session:next(),wait_idle(),S=erm_dj_session:status(),
    ?assertEqual(R,maps:get(last_error,S)),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"no BPM tags">>)),
    ?assertEqual(0,count(starts)),?assertEqual(0,count(plays)).
unmatched_ektoplazm_filters()->
    Message=fun(Filters)->
        R={no_matching_tracks,#{request=>Filters#{source=>ektoplazm}}},
        erm_dj_session_fixture:set(missing,{error,R}),
        ok=erm_dj_session:next(),wait_idle(),
        #{message:=Text,last_error:=R}=erm_dj_session:status(),
        Text
    end,
    ?assertEqual(<<"No playable Ektoplazm tracks match progessive.">>,
                 Message(#{tags=>[<<"progessive">>]})),
    ?assertEqual(<<"No playable Ektoplazm tracks match morning and progressive by Code Therapy at 120 to 130 BPM.">>,
                 Message(#{tags=>[<<"morning">>,<<"progressive">>],artist=><<"Code Therapy">>,
                           tempo=>#{min=>120,max=>130}})),
    ?assertEqual(<<"No playable Ektoplazm tracks match psy dub around 125 BPM.">>,
                 Message(#{tags=>[<<"psy",16#2028/utf8,"dub">>],tempo=>125})),
    Long=binary:copy(<<"é"/utf8>>,64),
    Short=Message(#{tags=>[Long,Long,Long]}),
    ?assert(string:length(Short)<160),
    ?assertEqual(<<"…"/utf8>>,string:slice(Short,string:length(Short)-1)).
unavailable_probe_explained()->
    D=#{audio_tracks=>2,local_audio_tracks=>2,scan=>#{ffprobe_available=>false}},
    erm_dj_session_fixture:set(missing,{error,{no_matching_tracks,D}}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"ffprobe is unavailable">>)).
cache_mismatch_not_reported_as_scan_failure()->
    D=#{audio_tracks=>2,local_audio_tracks=>0,genre_tagged=>2,bpm_tagged=>2,
        scan=>#{ffprobe_available=>false,probe_failures=>1,
            last_error=>{no_media_dirs_available,["/offline"]}}},
    erm_dj_session_fixture:set(missing,{error,{no_matching_tracks,D}}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"2 audio tracks available">>)).
failed_probe_explained()->
    D=#{audio_tracks=>2,local_audio_tracks=>2,request=>#{tempo=>120},
        before_tempo=>2,bpm_tagged_before_tempo=>0,
        scan=>#{ffprobe_available=>true,probe_failures=>2,last_error=>ffprobe_timeout}},
    erm_dj_session_fixture:set(missing,{error,{no_matching_tracks,D}}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"Tags could not be read">>)).
unavailable_empty_library_explained()->
    D=#{audio_tracks=>0,scan=>#{last_error=>{no_media_dirs_available,["/offline"]}}},
    erm_dj_session_fixture:set(missing,{error,{empty_library,D}}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"Music folders are unavailable">>)).
stale_scan_progress_ignored()->
    erm_dj_session_fixture:set(delay,300),ok=erm_dj_session:next(),
    #{job:=#{ref:=Ref}}=sys:get_state(erm_dj_session),
    wait(fun()->maps:get(message,erm_dj_session:status())=:=<<"Checking your music library…"/utf8>> end),
    ok=erm_dj_session:enable(false),Before=erm_dj_session:status(),
    whereis(erm_dj_session)!{match_phase,Ref,matching},sync(),
    ?assertEqual(Before,erm_dj_session:status()),?assertEqual(0,count(plays)).
model_progress_and_failure()->
    ok=erm_dj_session:request(<<"model request">>),
    wait(fun()->maps:get(stage,erm_dj_session:status())=:=ecai end),
    ?assertMatch(#{phase:=thinking,planner:=ecai},erm_dj_session:status()),
    Pid=count(model_worker),Pid!try_ollama,
    wait(fun()->maps:get(stage,erm_dj_session:status())=:=ollama end),
    Reason={intent_unavailable,{ollama,model_unavailable}},
    Pid!{model_plan,{error,Reason}},wait_idle(),
    S=erm_dj_session:status(),
    ?assertMatch(#{stage:=error,planner:=ollama,last_error:=Reason},S),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"Ollama could not load">>)),
    ?assertEqual(0,count(plays)).
catalog_stage_and_fetch_title()->
    catalog_rows(),erm_dj_session_fixture:set(delay,150),
    erm_dj_session_fixture:set({delay,<<"one">>},150),
    ok=erm_dj_session:request(<<"model request">>),
    wait(fun()->is_pid(count(model_worker)) end),
    count(model_worker)!{model_plan,{ok,#{action=>select,context=>#{source=>ektoplazm}}}},
    wait(fun()->maps:get(stage,erm_dj_session:status())=:=catalog end),
    wait(fun()->maps:get(stage,erm_dj_session:status())=:=fetching end),
    S=erm_dj_session:status(),
    ?assertMatch(#{preparing:=#{title:=<<"one">>},planner:=ecai},S),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"one">>)),
    wait_idle(),?assertMatch(#{stage:=playing,preparing:=undefined},erm_dj_session:status()).
source_and_quota_errors()->
    R={empty_library,#{request=>#{source=>ektoplazm}}},
    erm_dj_session_fixture:set(missing,{error,R}),
    ok=erm_dj_session:next(),wait_idle(),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,erm_dj_session:status()),<<"Ektoplazm">>)),
    catalog_rows(),
    lists:foreach(fun(Id)->erm_dj_session_fixture:set({fail,Id},true) end,[<<"one">>,<<"two">>,<<"three">>,<<"four">>]),
    ok=erm_dj_session:next(),wait_idle(),
    S=erm_dj_session:status(),?assertMatch(#{last_error:={catalog_fetch,quota_exhausted}},S),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"quota">>)).

prepare_errors_explained()->
    lists:foreach(fun({Reason,Hint})->
        Rows=[#{id=><<"failure">>,source=>ektoplazm_catalog,score=>1}],
        erm_dj_session_fixture:set(missing,{rows,Rows}),
        erm_dj_session_fixture:set({fail,<<"failure">>},{error,Reason}),
        ok=erm_dj_session:next(),wait_idle(),
        #{last_error:={catalog_fetch,Reason},message:=Message}=erm_dj_session:status(),
        ?assertNotEqual(nomatch,binary:match(Message,Hint))
    end,[{{http_status,404},<<"HTTP 404">>},
          {archive_track_not_found,<<"not found in the downloaded album">>},
          {protected_cache_changed,<<"changed while it was in use">>},
          {timeout,<<"timed out">>},
          {size_limit_exceeded,<<"download size limit">>},
          {{transport,closed},<<"connection failed">>},
          {archive_too_large,<<"archive size limit">>}]).
bad_followup_keeps_auto()->
    ranked([<<"one">>,<<"two">>]),play(),
    ok=erm_dj_session:request(<<"bad">>),wait_idle(),
    ?assertMatch(#{enabled:=true,last_error:=unclear_request,queue:=[#{id:= <<"two">>}]},
                 erm_dj_session:status()),
    ended(count(entry),<<"eof">>),wait_idle(),
    ?assertEqual(<<"two">>,current_id()).

no_match_while_paused()->
    ranked([<<"one">>,<<"two">>]),play(),
    ok=erm_dj_session:request(<<"pause">>),wait_idle(),
    erm_dj_session_fixture:set(missing,true),
    ok=erm_dj_session:request(<<"unknown">>),wait_idle(),
    ended(count(entry),<<"eof">>),sync(),
    ?assertEqual(1,count(plays)),?assertEqual(true,count(pause)).

no_match_with_auto_off()->
    play(),ok=erm_dj_session:enable(false),
    erm_dj_session_fixture:set(missing,true),
    ok=erm_dj_session:request(<<"unknown">>),wait_idle(),
    ended(count(entry),<<"eof">>),sync(),
    ?assertMatch(#{enabled:=false},erm_dj_session:status()),?assertEqual(1,count(plays)).

rejected_plan_consumes_held_eof()->
    ranked([<<"one">>,<<"two">>]),play(),
    ok=erm_dj_session:request(<<"model request">>),
    wait(fun()->is_pid(count(model_worker)) end),
    ended(count(entry),<<"eof">>),sync(),
    Worker=count(model_worker),Worker!{model_plan,{error,{intent_unavailable,{ecai,timeout}}}},
    wait_idle(),?assertEqual(<<"two">>,current_id()),?assertEqual(2,count(plays)).

eof_during_probe()->
    ranked([<<"one">>,<<"two">>]),play(),
    erm_dj_session_fixture:set(eof_read_delay,80),
    eof_event(),ended(count(entry),<<"eof">>),wait_idle(),
    ?assertEqual(<<"two">>,current_id()),?assertEqual(2,count(plays)).

failed_current_tries_one_alternative()->
    ranked([<<"one">>,<<"two">>,<<"three">>]),play(),
    ended(count(entry),<<"error">>),wait_idle(),
    ?assertEqual(<<"two">>,current_id()),
    ended(count(entry),<<"error">>),wait_idle(),
    ?assertMatch(#{enabled:=false,last_error:=track_playback_failed},erm_dj_session:status()),
    ?assertEqual(2,count(plays)).

active_transport()->
    ?assertEqual(idle,erm_dj_session:transport_if_active(next)),
    ?assertEqual(0,count(starts)),
    ok=erm_dj_session:request(<<"model request">>),
    wait(fun()->is_pid(count(model_worker)) end),
    ok=erm_dj_session:transport_if_active(stop),wait_idle(),
    ?assertMatch(#{enabled:=false,busy:=false},erm_dj_session:status()),
    ?assertEqual(0,count(plays)).

playback_error_no_loop()->
    play(),ended(count(entry),<<"error">>),sync(),
    ?assertEqual(false,maps:get(active,erm_dj_session:status())),?assertEqual(1,count(plays)).
explicit_voice()->
    ?assertEqual(0,count(captures)),ok=erm_dj_session:listen(),wait_idle(),
    ?assertEqual(1,count(captures)),?assertEqual(1,count(plays)).
voice_failure_keeps_the_mix()->
    catalog_rows(),ok=erm_dj_session:next(),wait_idle(),
    Reason={whisper_model_not_found,"/missing/model.bin"},
    erm_dj_session_fixture:set(voice_failure,Reason),
    ok=erm_dj_session:listen(),wait_idle(),
    S=erm_dj_session:status(),
    ?assertMatch(#{last_error:=Reason,enabled:=true,current:=#{id:=<<"one">>},queue:=[#{id:=<<"two">>}|_]},S),
    ?assertNotEqual(nomatch,binary:match(maps:get(message,S),<<"Voice settings">>)),
    ended(count(entry),<<"eof">>),wait(fun()->count(plays)=:=2 end),wait_idle(),
    ?assertMatch(#{current:=#{id:=<<"two">>}},erm_dj_session:status()).
voice_cancel()->
    erm_dj_session_fixture:set(voice_delay,1000),ok=erm_dj_session:listen(),
    wait(fun()->count(captures)=:=1 end),ok=erm_dj_session:cancel_listen(),
    timer:sleep(20),?assertEqual(0,count(plays)),?assertEqual(false,maps:get(busy,erm_dj_session:status())).

eof_during_cancelled_voice_advances()->
    play(),erm_dj_session_fixture:set(voice_delay,4000),
    ok=erm_dj_session:listen(),wait(fun()->count(captures)=:=1 end),
    ended(count(entry),<<"eof">>),sync(),
    ?assertEqual(1,count(plays)),
    ok=erm_dj_session:cancel_listen(),wait_idle(),
    ?assertEqual(<<"b">>,current_id()),?assertEqual(2,count(plays)).

eof_during_failed_voice_advances()->
    play(),erm_dj_session_fixture:set(voice_delay,50),
    erm_dj_session_fixture:set(voice_failure,no_speech),
    ok=erm_dj_session:listen(),wait(fun()->count(captures)=:=1 end),
    ended(count(entry),<<"eof">>),wait_idle(),
    ?assertEqual(<<"b">>,current_id()),?assertEqual(2,count(plays)).
microphone_levels()->
    true=register(erm_mpv,self()),
    try
        erm_dj_session_fixture:set(meter_observer,self()),
        erm_dj_session_fixture:set(voice_delay,4000),
        ok=erm_dj_session:listen(),
        {Phase,Meter}=receive {voice_callbacks,P,M}->{P,M} after 1000->error(no_capture) end,
        #{mic_ref:=Ref,mic_level:=+0.0}=erm_dj_session:status(),
        Meter(0.7),
        receive {dj_mic_level,Ref,0.7}->ok after 1000->error(no_level) end,
        ?assertMatch(#{mic_level:=0.7},erm_dj_session:status()),
        Phase(transcribing),
        receive {dj_mic_level,Ref,+0.0}->ok after 1000->error(no_clear) end,
        Meter(1.0),
        ?assertMatch(#{mic_ref:=undefined,mic_level:=+0.0},erm_dj_session:status()),
        ok=erm_dj_session:cancel_listen(),
        ok=erm_dj_session:listen(),
        NextMeter=receive {voice_callbacks,_,M2}->M2 after 1000->error(no_capture) end,
        #{mic_ref:=NextRef}=erm_dj_session:status(),?assertNotEqual(Ref,NextRef),
        Meter(1.0),
        ?assertMatch(#{mic_level:=+0.0},erm_dj_session:status()),
        NextMeter(0.8),
        receive {dj_mic_level,NextRef,0.8}->ok after 1000->error(no_level) end,
        ok=erm_dj_session:request(<<"ambient">>),
        receive {dj_mic_level,NextRef,+0.0}->ok after 1000->error(no_clear) end,
        ?assertMatch(#{mic_ref:=undefined,mic_level:=+0.0},erm_dj_session:status()),
        wait_idle()
    after unregister(erm_mpv) end.
manual_toggle()->
    ok=erm_dj_session:toggle(),wait_idle(),?assertEqual(1,count(plays)),
    ok=erm_dj_session:toggle(),wait_idle(),?assertEqual(true,count(pause)),
    ?assertEqual(paused,maps:get(phase,erm_dj_session:status())),
    ok=erm_dj_session:toggle(),wait_idle(),?assertEqual(false,count(pause)).
stop_cancels_plan()->
    play(),ok=erm_dj_session:request(<<"slow request">>),
    ok=erm_dj_session:request(<<"stop">>),wait_idle(),timer:sleep(520),
    ?assertEqual(1,count(plays)),?assertEqual(false,maps:get(active,erm_dj_session:status())).
invalid_request()->
    ?assertEqual({error,empty_request},erm_dj_session:request(<<" ">>)),
    ?assertEqual({error,request_too_long},erm_dj_session:request(binary:copy(<<"a">>,2001))),
    ?assertEqual(0,count(plays)).
keep_open_eof_advances()->
    play(),erm_dj_session_fixture:set(eof,true),
    event(#{<<"event">>=><<"property-change">>,<<"name">>=><<"pause">>,<<"data">>=>true}),
    eof_event(),wait(fun()->count(plays)=:=2 end),wait_idle().
skip_during_keep_open_pause()->
    catalog_rows(),ok=erm_dj_session:next(),wait_idle(),
    erm_dj_session_fixture:set({delay,<<"two">>},120),
    ok=erm_dj_session:next(),
    erm_dj_session_fixture:set(eof,true),
    pause_event(true),eof_event(),wait_idle(),
    ?assertEqual(2,count(plays)),
    ?assertMatch(#{current:=#{id:=<<"two">>},phase:=playing},erm_dj_session:status()).

skip_from_paused()->
    play(),pause_event(true),sync(),
    erm_dj_session_fixture:set(delay,100),ok=erm_dj_session:next(),
    pause_event(true),wait_idle(),
    ?assertEqual(2,count(plays)),
    ?assertEqual(playing,maps:get(phase,erm_dj_session:status())).

external_pause_during_selection_completion()->
    play(),erm_dj_session_fixture:set(delay,50),
    erm_dj_session_fixture:set(eof_read_delay,150),
    ok=erm_dj_session:next(),pause_event(true),wait_idle(),
    ?assertEqual(1,count(plays)),
    ?assertEqual(paused,maps:get(phase,erm_dj_session:status())).

pause_probe_timeout()->
    play(),erm_dj_session_fixture:set(delay,40),
    erm_dj_session_fixture:set(eof,true),erm_dj_session_fixture:set(eof_read_delay,5000),
    ok=erm_dj_session:next(),pause_event(true),
    wait(fun()->maps:get(phase,erm_dj_session:status())=:=paused end,250),
    ?assertEqual(1,count(plays)),?assertEqual(false,maps:get(busy,erm_dj_session:status())).

superseded_pause_probe()->
    play(),erm_dj_session_fixture:set(delay,40),
    erm_dj_session_fixture:set(eof_read_delay,1000),
    ok=erm_dj_session:next(),pause_event(true),
    wait(fun()->case sys:get_state(erm_dj_session) of
        #{job:=#{held_result:=_}}->true; _->false end end),
    #{job:=#{pause_probe:={Token,Pid,_}}}=sys:get_state(erm_dj_session),
    pause_event(false),wait_idle(),
    whereis(erm_dj_session)!{pause_probe,Token,pause},sync(),
    ?assertNot(is_process_alive(Pid)),?assertEqual(2,count(plays)),
    ?assertEqual(playing,maps:get(phase,erm_dj_session:status())).

pause_event(Paused)->event(#{<<"event">>=><<"property-change">>,<<"name">>=><<"pause">>,<<"data">>=>Paused}).
manual_pause_holds_eof()->
    play(),ok=erm_dj_session:request(<<"pause">>),wait_idle(),
    erm_dj_session_fixture:set(eof,true),eof_event(),sync(),
    ?assertEqual(1,count(plays)),?assertEqual(paused,maps:get(phase,erm_dj_session:status())).
selection_resumes_paused_player()->
    erm_dj_session_fixture:set(pause,true),play(),?assertEqual(false,count(pause)).
false_eof_ignored()->
    play(),eof_event(),wait_idle(),?assertEqual(1,count(plays)).
eof_event()->event(#{<<"event">>=><<"property-change">>,<<"name">>=><<"eof-reached">>,<<"data">>=>true}).
socket_observer_test_()->
    Probe="/tmp/erm-dj-probe-"++integer_to_list(erlang:unique_integer([positive]))++".sock",
    case gen_tcp:listen(0,[{ifaddr,{local,Probe}},binary,{active,false}]) of
        {ok,L}->gen_tcp:close(L),file:delete(Probe),
            {setup,fun setup/0,fun cleanup/1,fun(_)->fun real_socket_observer/0 end};
        {error,eperm}->io:format("DJ socket observer fixture skipped: host denies Unix socket binding.~n"),[];
        {error,eacces}->io:format("DJ socket observer fixture skipped: host denies Unix socket binding.~n"),[];
        E->error({observer_socket_probe,E})
    end.
real_socket_observer()->
    Path="/tmp/erm-dj-test-"++integer_to_list(erlang:unique_integer([positive]))++".sock",
    {ok,L}=gen_tcp:listen(0,[{ifaddr,{local,Path}},binary,{active,false},{packet,line}]),
    try
        Parent=self(),
        spawn_link(fun()->{ok,Sock}=gen_tcp:accept(L,2000),
            ok=gen_tcp:controlling_process(Sock,Parent),Parent!{accepted,Sock} end),
        erm_dj_session_fixture:set(socket_path,Path),
        sys:replace_state(erm_dj_session,fun(S)->S#{opts:=(maps:get(opts,S))#{observe_player=>true}} end),
        ok=erm_dj_session:request(<<"ambient">>),
        Sock=receive {accepted,Socket}->Socket after 2000->error(no_observer) end,
        try
            {ok,L1}=gen_tcp:recv(Sock,0,2000),{ok,L2}=gen_tcp:recv(Sock,0,2000),
            ?assertMatch(#{<<"command">>:=[<<"observe_property">>,_,<<"pause">>]},jsx:decode(L1,[return_maps])),
            ?assertMatch(#{<<"command">>:=[<<"observe_property">>,_,<<"eof-reached">>]},jsx:decode(L2,[return_maps])),
            wait_idle(),?assertEqual(1,count(plays)),
            erm_dj_session_fixture:set(eof,true),
            E=#{<<"event">>=><<"property-change">>,<<"name">>=><<"eof-reached">>,<<"data">>=>true},
            ok=gen_tcp:send(Sock,[jsx:encode(E),<<"\n">>]),
            wait(fun()->count(plays)=:=2 end),wait_idle()
        after gen_tcp:close(Sock) end
    after gen_tcp:close(L),file:delete(Path) end.
play()->ok=erm_dj_session:request(<<"ambient">>),wait_idle(),?assertEqual(1,count(plays)).
count(K)->erm_dj_session_fixture:get(K).
ended(Id,R)->event(#{<<"event">>=><<"end-file">>,<<"playlist_entry_id">>=>Id,<<"reason">>=>R}).
event(E)->whereis(erm_dj_session)!{dj_mpv_event,E}.
sync()->_=sys:get_state(erm_dj_session),ok.
wait_idle()->wait(fun()->maps:get(busy,erm_dj_session:status())=:=false end).
wait(F)->wait(F,100).
wait(F,0)->?assert(F());
wait(F,N)->case F() of true->ok;false->timer:sleep(10),wait(F,N-1) end.
-endif.
