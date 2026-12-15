-module(damage_schedule_legacy_recovery_tests).
-include_lib("eunit/include/eunit.hrl").

-define(OWNER, <<"ak_fixture_owner">>).
-define(VAULT, <<"ct_fixture_original">>).
-define(PREV1, <<"ct_fixture_previous1">>).
-define(PREV2, <<"ct_fixture_previous2">>).
-define(SCOPE, [?VAULT, ?PREV1, ?PREV2]).
-define(A, <<"sv2_0123456789abcdef0123456789abcdef">>).
-define(B, <<"sv2_fedcba9876543210fedcba9876543210">>).
-define(ACK, original_vault_and_no_outstanding_signature_or_submission).
-define(TABLE, damage_schedule_v2_store).

two_holds_and_idempotent_recovery_test() ->
    with_orphans(fun() ->
        {OpKey, Original} = op(?A),
        [{_, Draft}] = dets:lookup(?TABLE, draft_key(?A)),
        {ok, Terminal} = archive(?A),
        ?assertMatch(#{status := failed, error := <<"legacy_draft_archived_absent">>,
            result := #{status := archived, vault := ?VAULT, checked_vaults := ?SCOPE}}, Terminal),
        ?assert(meck:called(damage_schedule_legacy_check, absent_in_vaults, [?OWNER, ?A, ?SCOPE])),
        ?assertMatch([{_, #{operation := Original, draft := Draft, vault := ?VAULT, checked_vaults := ?SCOPE}}],
            dets:lookup(?TABLE, archive_key(?A))),
        ?assertEqual([], dets:lookup(?TABLE, draft_key(?A))),
        ?assertMatch([{OpKey, #{status := failed}}], dets:lookup(?TABLE, OpKey)),
        ?assertMatch({_, #{status := reconciliation_required}}, op(?B)),
        ?assertEqual({error, schedule_execution_in_progress}, damage_schedule_v2:preview(?OWNER, #{})),
        {ok, _} = archive(?B),
        restart(),
        Before = snapshot(),
        ?assertMatch({error, _}, archive(?A, [?VAULT,?PREV1])),
        ?assertEqual({ok, Terminal}, archive(?A, [?VAULT,?PREV2,?PREV1])),
        ?assertEqual(Before, snapshot()),
        ?assertEqual({error, feature_required}, damage_schedule_v2:preview(?OWNER, #{})),
        ?assertEqual({ok, []}, damage_schedule_v2:list(?OWNER))
    end).

interrupted_archive_resumes_test() ->
    with_orphans(fun() ->
        lists:foreach(fun(Id) ->
            {Key, Original} = op(Id),
            [Draft] = dets:lookup(?TABLE, draft_key(Id)),
            {ok, _} = archive(Id),
            Archive = dets:lookup(?TABLE, archive_key(Id)),
            %% Reproduce the two synced prefixes before the terminal op update.
            ok = dets:insert(?TABLE, {Key, Original}),
            case Id of
                ?A -> ok = dets:insert(?TABLE, Draft);
                ?B -> ok
            end,
            restart(),
            Before = snapshot(),
            ?assertMatch({error, _}, archive(Id, ?VAULT)),
            ?assertEqual(Before, snapshot()),
            {ok, #{status := failed}} = archive(Id),
            ?assertEqual(Archive, dets:lookup(?TABLE, archive_key(Id))),
            ?assertEqual([], dets:lookup(?TABLE, draft_key(Id)))
        end, [?A, ?B])
    end).

uncertain_chain_or_changed_vault_preserves_all_records_test() ->
    with_orphans(fun() ->
        Before = snapshot(),
        ?assertMatch({error, _}, damage_schedule_v2:archive_absent_legacy(?OWNER, ?A, ?VAULT, missing)),
        lists:foreach(fun(Reason) ->
            ok = meck:expect(damage_schedule_legacy_check, absent_in_vaults,
                fun(?OWNER, ?A, ?SCOPE) -> {error, {Reason, ?PREV1}} end),
            ?assertMatch({error, _}, archive(?A)),
            ?assertEqual(Before, snapshot())
        end, [schedule_exists_on_chain, vault_read_inconclusive]),
        ok = meck:expect(damage_schedule_legacy_check, absent_in_vaults, fun(_, _, _) -> ok end),
        ok = meck:expect(damage_schedule_v2_contract, contract_address, fun() -> {ok, <<"ct_changed">>} end),
        ?assertMatch({error, _}, archive(?A)),
        ?assertEqual(Before, snapshot())
    end).

conflicting_records_preserve_hold_test() ->
    with_orphans(fun() ->
        {OpKey, Original} = op(?A),
        [{DraftKey, Draft}] = dets:lookup(?TABLE, draft_key(?A)),
        lists:foreach(fun({Key, Value}) ->
            Prior = dets:lookup(?TABLE, Key),
            ok = dets:insert(?TABLE, {Key,Value}),
            Before = snapshot(),
            ?assertMatch({error,_}, archive(?A)),
            ?assertEqual(Before, snapshot()),
            ok = dets:delete(?TABLE, Key),
            ok = dets:insert(?TABLE, Prior)
        end, [{OpKey, Original#{stage => fund_schedule}},
              {DraftKey, Draft#{owner => <<"ak_other">>}},
              {DraftKey, Draft#{status => active}},
              {{schedule, ?A}, Draft},
              {{pending_action, ?OWNER, ?A}, #{action => cancel}},
              {archive_key(?A), #{unexpected => conflict}}])
    end).

archive(Id) -> archive(Id, ?SCOPE).
archive(Id, Vaults) -> damage_schedule_v2:archive_absent_legacy(?OWNER, Id, Vaults, ?ACK).
draft_key(Id) -> {draft, ?OWNER, Id}.
archive_key(Id) -> {legacy_create_archive, ?OWNER, Id}.
op(Id) ->
    {ok, OpId, _} = damage_schedule_v2_operation:identity(?OWNER, legacy_create, #{schedule_id=>Id}),
    [Row] = dets:lookup(?TABLE, {operation, ?OWNER, OpId}),
    Row.

snapshot() -> lists:sort(dets:foldl(fun(Row, Acc) -> [Row|Acc] end, [], ?TABLE)).
start() ->
    {ok, Pid} = damage_schedule_v2:start_link(),
    unlink(Pid).
restart() ->
    ok = gen_server:stop(damage_schedule_v2),
    start().

with_orphans(Test) ->
    ?assertEqual(undefined, whereis(damage_schedule_v2)),
    ?assertEqual(undefined, dets:info(?TABLE)),
    Previous = application:get_env(damage, schedule_v2_data_dir),
    Base = os:getenv("TMPDIR", "/tmp"),
    Dir = filename:join(Base, "damage_legacy_recovery_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    Mods = [damage_schedule_legacy_check, damage_schedule_v2_contract],
    try
        ok = application:set_env(damage, schedule_v2_data_dir, Dir),
        ok = meck:new(Mods, [no_link, non_strict]),
        ok = meck:expect(damage_schedule_legacy_check, absent_in_vaults, fun(?OWNER, _, _) -> ok end),
        ok = meck:expect(damage_schedule_v2_contract, contract_address, fun() -> {ok,?VAULT} end),
        start(),
        ok = dets:insert(?TABLE, [{draft_key(Id), #{owner => ?OWNER, id => Id, status => pending,
            feature => <<"Feature: retained in archive">>, funded => 12345, created_at => 1}}
            || Id <- [?A, ?B]]),
        restart(),
        Test()
    after
        case whereis(damage_schedule_v2) of undefined -> ok; Pid -> gen_server:stop(Pid) end,
        meck:unload(Mods),
        case Previous of
            undefined -> application:unset_env(damage, schedule_v2_data_dir);
            {ok, Value} -> application:set_env(damage, schedule_v2_data_dir, Value)
        end,
        file:del_dir_r(Dir)
    end.
