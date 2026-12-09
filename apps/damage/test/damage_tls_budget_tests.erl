-module(damage_tls_budget_tests).
-include_lib("eunit/include/eunit.hrl").

exclusive_lease_test() -> with_dir(fun(Dir) ->
    {ok,L}=damage_tls_budget:acquire(Dir),
    ?assertEqual({error,tls_assessment_busy_or_stale_lock},damage_tls_budget:acquire(Dir)),
    ok=damage_tls_budget:release(L),
    {ok,L2}=damage_tls_budget:acquire(Dir),ok=damage_tls_budget:release(L2)
end).

origin_cooldown_persists_after_release_test() -> with_dir(fun(Dir) ->
    {ok,L}=damage_tls_budget:acquire(Dir),
    ok=damage_tls_budget:reserve(L,target(),{8,8,8,8},settings()),
    ok=damage_tls_budget:release(L),
    {ok,L2}=damage_tls_budget:acquire(Dir),
    ?assertEqual({error,origin_or_ip_cooldown},damage_tls_budget:reserve(L2,target(),{1,1,1,1},settings())),
    ok=damage_tls_budget:release(L2)
end).

ip_cooldown_shared_across_origins_test() -> with_dir(fun(Dir) ->
    {ok,L}=damage_tls_budget:acquire(Dir),
    ok=damage_tls_budget:reserve(L,target(),{8,8,8,8},settings()),
    {ok,T2}=damage_tls_scope:parse_target("https://other.example"),
    ?assertEqual({error,origin_or_ip_cooldown},damage_tls_budget:reserve(L,T2,{8,8,8,8},settings())),
    ok=damage_tls_budget:release(L)
end).

legacy_python_stamp_honored_test() -> with_dir(fun(Dir) ->
    Path=origin_stamp(Dir),
    Now=integer_to_binary(erlang:system_time(second)),
    ok=file:write_file(Path,<<Now/binary,".5">>),ok=file:change_mode(Path,8#600),
    {ok,L}=damage_tls_budget:acquire(Dir),
    ?assertEqual({error,origin_or_ip_cooldown},damage_tls_budget:reserve(L,target(),{8,8,8,8},settings())),
    ok=damage_tls_budget:release(L)
end).

legacy_expired_stamp_upgraded_test() -> with_dir(fun(Dir) ->
    Path=origin_stamp(Dir),
    Old=integer_to_binary(erlang:system_time(second)-1000),
    ok=file:write_file(Path,<<Old/binary,".0">>),ok=file:change_mode(Path,8#600),
    {ok,L}=damage_tls_budget:acquire(Dir),
    ok=damage_tls_budget:reserve(L,target(),{8,8,8,8},settings()),
    {ok,Data}=file:read_file(Path),?assertMatch(<<"v2:",_/binary>>,Data),
    ok=damage_tls_budget:release(L)
end).

corrupt_cooldown_fails_closed_test() -> with_dir(fun(Dir) ->
    Path=origin_stamp(Dir),ok=file:write_file(Path,<<"v2:123:bad-checksum\n">>),
    ok=file:change_mode(Path,8#600),{ok,L}=damage_tls_budget:acquire(Dir),
    ?assertEqual({error,invalid_tls_cooldown_checksum},damage_tls_budget:reserve(L,target(),{8,8,8,8},settings())),
    ok=damage_tls_budget:release(L)
end).

empty_cooldown_fails_closed_test() -> with_dir(fun(Dir) ->
    Path=origin_stamp(Dir),ok=file:write_file(Path,<<>>),ok=file:change_mode(Path,8#600),
    {ok,L}=damage_tls_budget:acquire(Dir),
    ?assertEqual({error,invalid_tls_cooldown_state},damage_tls_budget:reserve(L,target(),{8,8,8,8},settings())),
    ok=damage_tls_budget:release(L)
end).

future_timestamp_fails_closed_test() -> with_dir(fun(Dir) ->
    Path=origin_stamp(Dir),ok=file:write_file(Path,integer_to_binary(erlang:system_time(second)+86400)),
    ok=file:change_mode(Path,8#600),{ok,L}=damage_tls_budget:acquire(Dir),
    ?assertEqual({error,origin_or_ip_cooldown},damage_tls_budget:reserve(L,target(),{8,8,8,8},settings())),
    ok=damage_tls_budget:release(L)
end).

stamp_symlink_rejected_test() -> with_dir(fun(Dir) ->
    Other=filename:join(Dir,"other"),ok=file:write_file(Other,<<"1">>),
    ok=file:make_symlink(Other,origin_stamp(Dir)),{ok,L}=damage_tls_budget:acquire(Dir),
    ?assertMatch({error,_},damage_tls_budget:reserve(L,target(),{8,8,8,8},settings())),
    {ok,<<"1">>}=file:read_file(Other),ok=damage_tls_budget:release(L)
end).

shared_directory_permissions_rejected_test() -> with_dir(fun(Dir) ->
    ok=file:change_mode(Dir,8#755),
    ?assertEqual({error,unsafe_or_missing_tls_lock_directory},damage_tls_budget:acquire(Dir)),
    ok=file:change_mode(Dir,8#700)
end).

lease_token_not_owned_cannot_release_test() -> with_dir(fun(Dir) ->
    {ok,L}=damage_tls_budget:acquire(Dir),
    ?assertEqual({error,tls_mutex_ownership_lost},damage_tls_budget:release(L#{token=><<"wrong">>})),
    ?assertMatch({error,_},damage_tls_budget:acquire(Dir)),ok=damage_tls_budget:release(L)
end).

stale_mutex_never_stolen_test() -> with_dir(fun(Dir) ->
    %% Simulate a VM/guard crash: caller state is lost, directory remains.
    {ok,L}=damage_tls_budget:acquire(Dir),
    ?assertEqual({error,tls_assessment_busy_or_stale_lock},damage_tls_budget:acquire(Dir)),
    %% Test cleanup holds the original token; production recovery is manual.
    ok=damage_tls_budget:release(L)
end).

concurrent_contenders_test() -> with_dir(fun(Dir) ->
    Parent=self(),Tag=make_ref(),
    Pids=[spawn(fun() ->
        R=damage_tls_budget:acquire(Dir),Parent!{Tag,self(),R},
        receive stop -> case R of {ok,L}->damage_tls_budget:release(L);_->ok end end
    end) || _ <- lists:seq(1,8)],
    Results=[receive {Tag,P,R}->{P,R} after 3000->error(contender_timeout) end || _ <- Pids],
    ?assertEqual(1,length([ok || {_,{ok,_}}<-Results])),
    Mons=[{P,erlang:monitor(process,P)} || P<-Pids],
    [P!stop || P<-Pids],
    [receive {'DOWN',M,process,P,_}->ok after 3000->error(contender_cleanup_timeout) end || {P,M}<-Mons]
end).

%% Exercise the guard cancellation transitions without test-only network bypasses.
guard_deadline_kills_worker_test() ->
    W=spawn(fun()->receive never->ok end end),M=erlang:monitor(process,W),R=make_ref(),
    {noreply,#{active:=A}}=damage_tls_guard:handle_info({deadline,R},
        #{active=>#{ref=>R,worker=>W}}),
    ?assertEqual(true,maps:get(cancelled,A)),
    ?assertEqual({error,tls_collector_deadline},maps:get(result,A)),
    receive {'DOWN',M,process,W,killed}->ok after 1000->error(worker_not_cancelled) end.

guard_caller_death_kills_worker_test() ->
    W=spawn(fun()->receive never->ok end end),M=erlang:monitor(process,W),CM=make_ref(),
    {noreply,#{active:=A}}=damage_tls_guard:handle_info({'DOWN',CM,process,self(),normal},
        #{active=>#{caller_mon=>CM,worker=>W,from=>{self(),make_ref()}}}),
    ?assertEqual(undefined,maps:get(from,A)),
    receive {'DOWN',M,process,W,killed}->ok after 1000->error(worker_not_cancelled) end.

guard_late_result_cannot_override_timeout_test() ->
    R=make_ref(),A=#{ref=>R,cancelled=>true,result=>{error,tls_collector_deadline}},
    ?assertEqual({noreply,#{active=>A}},damage_tls_guard:handle_info(
        {assessment_result,R,{ok,#{}}},#{active=>A})).

guard_releases_only_after_down_test() -> with_dir(fun(Dir) ->
    {ok,L}=damage_tls_budget:acquire(Dir),R=make_ref(),W=spawn(fun()->receive stop->ok end end),
    WM=erlang:monitor(process,W),CM=erlang:monitor(process,self()),
    Timer=erlang:send_after(60000,self(),unused),ReplyTag=make_ref(),
    A=#{ref=>R,worker=>W,mon=>WM,caller_mon=>CM,timer=>Timer,from=>{self(),ReplyTag},lease=>L,
        result=>{error,tls_collector_worker_exited}},
    {noreply,S}=damage_tls_guard:handle_info({assessment_result,R,{ok,#{}}},#{active=>A}),
    ?assertMatch({error,_},damage_tls_budget:acquire(Dir)),
    W!stop,
    receive {'DOWN',WM,process,W,normal}->ok after 1000->error(worker_did_not_stop) end,
    ?assertEqual({noreply,#{active=>undefined}},damage_tls_guard:handle_info({'DOWN',WM,process,W,normal},S)),
    receive {ReplyTag,{ok,#{}}}->ok after 1000->error(no_guard_reply) end,
    {ok,L2}=damage_tls_budget:acquire(Dir),ok=damage_tls_budget:release(L2)
end).

settings() -> [{cooldown_seconds, 600}].
target() -> {ok,T}=damage_tls_scope:parse_target("https://fixture.example"),T.
origin_stamp(Dir) -> damage_tls_budget:stamp_path(Dir,<<"origin:https://fixture.example">>).
with_dir(Fun) ->
    {ok,_}=application:ensure_all_started(crypto),
    Root=case os:getenv("TMPDIR") of false->"/tmp";P->P end,
    Name="damage-tls-test-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Dir=filename:join(Root,Name),ok=file:make_dir(Dir),ok=file:change_mode(Dir,8#700),
    try Fun(Dir) after file:del_dir_r(Dir) end.
