%% SudarFS admission/commitment regressions. The real OTP services and DETS
%% journals run against the existing offline backend; no Kubo or channel is
%% contacted. Synthetic CIDs deliberately exercise the public syntax guard.
-module(sudarfs_tests).
-include_lib("eunit/include/eunit.hrl").

nested_runtime_configuration_test_() ->
    {timeout, 10, fun() ->
        with_services(#{enabled => false}, fun(_Sup, Dir) ->
            Base = [{data_dir, Dir}, {managed_kubo, false}],
            C1 = damage_ipfs_config:normalize(Base ++ [{sudarfs, [
                {enabled, false}, {enabled, true}, {buffer_limit, 7}
            ]}]),
            S1 = maps:get(sudarfs, C1),
            ?assertEqual(false, maps:get(enabled, S1)),
            ?assertEqual(7, maps:get(buffer_limit, S1)),
            ?assertEqual(filename:join(Dir, "sudarfs"), maps:get(data_dir, S1)),
            C2 = damage_ipfs_config:normalize(Base ++ [{sudarfs, #{
                enabled => false, buffer_limit => 7
            }}]),
            ?assertEqual(S1, maps:get(sudarfs, C2)),
            ?assertError({invalid_ipfs_config, {sudarfs, enabled}},
                damage_ipfs_config:normalize(Base ++ [{sudarfs, [{enabled, yes}]}])),
            ?assertError({invalid_ipfs_config, sudarfs},
                damage_ipfs_config:normalize(Base ++ [{sudarfs, [enabled]}])),
            ?assertEqual(#{enabled => false, status => disabled},
                maps:get(sudarfs, damage_ipfs:status()))
        end)
    end}.

facade_tracks_uploads_once_test_() ->
    {timeout, 15, fun() ->
        with_services(#{}, fun(_Sup, _Dir) ->
            Data = {data, <<"payload">>, <<"report.txt">>},
            File = {file, "/fake/input/receipt.json"},
            Direct = {data, <<"direct">>, <<"direct.txt">>},
            Directory = {directory, "/fake/input/album"},
            DataRaw = response(<<"report.txt">>, cid(1)),
            FileRaw = response(<<"receipt.json">>, cid(2)),
            DirectRaw = response(<<"direct.txt">>, cid(3)),
            DirectoryRows = [
                row(<<"album/track.ogg">>, cid(4)),
                row(<<"album">>, cid(5))
            ],
            DirectoryRaw = {ok, DirectoryRows},
            ok = damage_ipfs_review_backend:rules(#{
                {add, Data} => DataRaw,
                {add, File} => FileRaw,
                {add, Direct} => DirectRaw,
                {add, Directory} => DirectoryRaw
            }),
            %% A live subtree's configuration wins over later env edits.
            application:set_env(damage, ipfs_runtime, [{sudarfs, [{enabled, false}]}]),
            ?assertEqual(DataRaw, damage_ipfs:add(Data)),
            {ok, R1} = sudarfs:receipt(sudarfs, 1),
            ?assertMatch(#{id := 1, status := recorded, durability := local}, R1),
            ?assertEqual(cid(1), maps:get(cid, R1)),
            ?assertEqual(element(2, DataRaw), maps:get(raw, R1)),
            ?assertMatch({ok, #{desired := pinned}}, damage_ipfs:pin_status(cid(1))),
            Meta = #{source => <<"sudarfs regression">>},
            {ok, R2} = damage_ipfs:add(File, Meta),
            ?assertEqual(2, maps:get(id, R2)),
            ?assertEqual(Meta, maps:get(metadata, R2)),
            ?assertEqual(element(2, FileRaw), maps:get(raw, R2)),
            %% Direct put must use the same transport without re-entering
            %% the facade observer. Concurrency=1 makes recursion observable.
            {ok, R3} = sudarfs:put(sudarfs, Direct, #{}),
            ?assertEqual(3, maps:get(id, R3)),
            ?assertEqual(DirectoryRaw, damage_ipfs:add(Directory)),
            {ok, R4} = sudarfs:receipt(sudarfs, 4),
            ?assertEqual(cid(5), maps:get(cid, R4)),
            ?assertEqual([cid(4), cid(5)], maps:get(cids, R4)),
            ?assertEqual(DirectoryRows, maps:get(raw, R4)),
            ?assertMatch({ok, #{desired := pinned}}, damage_ipfs:pin_status(cid(5))),
            ?assertEqual({error, not_found}, damage_ipfs:pin_status(cid(4))),
            ?assertEqual([{add, Data}, {add, File}, {add, Direct}, {add, Directory}], add_calls()),
            ?assertMatch(#{recorded_count := 4, pending_count := 4}, sudarfs:state(sudarfs)),
            {ok, Manifest} = sudarfs:commit_now(sudarfs),
            ?assertEqual([cid(1), cid(2), cid(3), cid(5)], maps:get(cids, Manifest)),
            ?assertEqual(4, maps:get(count, Manifest))
        end)
    end}.

directory_root_name_compatibility_test_() ->
    {timeout, 15, fun() ->
        with_services(#{}, fun(_Sup, _Dir) ->
            Path = <<"/var/lib/damage/runs/run1">>,
            Relative = <<"var/lib/damage/runs/run1">>,
            UnicodePath = unicode:characters_to_binary(
                "/var/lib/damage/runs/" ++ [16#03BB] ++ " dataset%20"
            ),
            Cases = [
                {Path, Relative},
                {Path, binary_to_list(Relative)},
                {Path, <<"./var/lib/damage/runs/run1">>},
                {Path, <<"/var//lib/damage/runs/run1/.">>},
                {Path, <<"./var//lib/damage/runs/run1/./">>},
                {Path, <<"run1/">>},
                {<<"/var//lib/damage/runs/run1/.">>, Relative},
                {UnicodePath, unicode:characters_to_list(UnicodePath)}
            ],
            lists:foreach(fun({RequestedPath, ReturnedRootName}) ->
                %% Real add results can include ancestors after the root.
                %% A nested child with the same basename must not be selected
                %% by stripping every returned name down to its basename.
                Rows = [
                    row(<<"var/lib/damage/runs/run1/report.html">>, cid(1)),
                    row(ReturnedRootName, cid(2)),
                    row(<<"var/lib/damage/runs/run1/nested/run1">>, cid(3)),
                    row(<<"sub/run1">>, cid(7)),
                    row(<<"var">>, cid(4)),
                    row(<<"">>, cid(5))
                ],
                {ok, Receipt} = sudarfs:record_add(
                    sudarfs, {directory, RequestedPath}, {ok, Rows}, #{}
                ),
                ?assertEqual(cid(2), maps:get(cid, Receipt)),
                ?assertEqual(Rows, maps:get(raw, Receipt)),
                ?assertEqual([cid(1), cid(2), cid(3), cid(7), cid(4), cid(5)],
                    maps:get(cids, Receipt))
            end, Cases),
            Count = length(Cases),
            ?assertMatch(#{recorded_count := Count, pending_count := Count}, sudarfs:state(sudarfs)),
            ConflictingAliases = {ok, [
                row(Relative, cid(2)),
                row(<<"./var//lib/damage/runs/run1/.">>, cid(6))
            ]},
            ?assertMatch({error, {partial_success, #{phase := validation, reason := ambiguous_root}}},
                sudarfs:record_add(sudarfs, {directory, Path}, ConflictingAliases, #{})),
            ConflictingBasenameAlias = {ok, [
                row(Relative, cid(2)), row(<<"run1">>, cid(6))
            ]},
            ?assertMatch({error, {partial_success, #{phase := validation, reason := ambiguous_root}}},
                sudarfs:record_add(sudarfs, {directory, Path}, ConflictingBasenameAlias, #{})),
            ChildAndWrapperOnly = {ok, [
                row(<<"var/lib/damage/runs/run1/nested/run1">>, cid(3)),
                row(<<"sub/run1">>, cid(7)),
                row(<<"var">>, cid(4)),
                row(<<"">>, cid(5))
            ]},
            ?assertMatch({error, {partial_success, #{phase := validation, reason := root_not_found}}},
                sudarfs:record_add(sudarfs, {directory, Path}, ChildAndWrapperOnly, #{})),
            ?assertMatch(#{recorded_count := Count, pending_count := Count}, sudarfs:state(sudarfs)),
            ?assertEqual({error, not_found}, damage_ipfs:pin_status(cid(3))),
            ?assertEqual({error, not_found}, damage_ipfs:pin_status(cid(7))),
            ?assertEqual({error, not_found}, damage_ipfs:pin_status(cid(6)))
        end)
    end}.

anonymous_put_uses_untracked_transport_test_() ->
    {timeout, 10, fun() ->
        with_services(#{enabled => false}, fun(_Sup, Dir) ->
            Opts = #{data_dir => filename:join(Dir, "manual"), commit_interval_ms => 0},
            {ok, Tracker} = sudarfs:start_link(Opts),
            unlink(Tracker),
            try
                Spec = {data, <<"direct">>, <<"direct.txt">>},
                Raw = response(<<"direct.txt">>, cid(1)),
                ok = damage_ipfs_review_backend:rules(#{{add, Spec} => Raw}),
                {ok, Receipt} = sudarfs:put(Tracker, Spec, #{source => direct}),
                ?assertMatch(#{id := 1, status := recorded, durability := local}, Receipt),
                ?assertEqual(element(2, Raw), maps:get(raw, Receipt)),
                ?assertEqual([{add, Spec}], add_calls()),
                ?assertEqual(undefined, whereis(sudarfs)),
                ?assertMatch(#{recorded_count := 1, pending_count := 1}, sudarfs:state(Tracker))
            after
                stop(Tracker)
            end
        end)
    end}.

journal_has_one_owner_and_reopens_after_stop_test_() ->
    {timeout, 15, fun() ->
        with_services(#{}, fun(Sup, Dir) ->
            Spec = {data, <<"retained">>, <<"retained.txt">>},
            Raw = response(<<"retained.txt">>, cid(1)),
            {ok, Receipt} = sudarfs:record_add(sudarfs, Spec, Raw, #{}),
            Owner = whereis(sudarfs),
            Opts = #{data_dir => filename:join(Dir, "sudarfs"), commit_interval_ms => 0},
            Collision = isolated_start(Opts),
            stop_unexpected_start(Collision),
            ?assertEqual({error, journal_already_open}, Collision),
            ?assert(is_process_alive(Owner)),
            ?assertEqual(Owner, whereis(sudarfs)),
            ?assertEqual({ok, Receipt}, sudarfs:receipt(Owner, 1)),
            {ok, Manifest} = sudarfs:commit_now(Owner),
            ok = supervisor:terminate_child(Sup, sudarfs),
            %% The lock must be released with the owner, not retained by
            %% the caller or by a durable/global registration leak.
            {ok, Reopened} = isolated_start(Opts),
            try
                ?assertEqual({ok, Receipt}, sudarfs:receipt(Reopened, 1)),
                ?assertEqual({ok, Manifest}, sudarfs:manifest(Reopened, latest)),
                {ok, Next} = sudarfs:record_add(Reopened, Spec, Raw, #{after_restart => true}),
                ?assertEqual(2, maps:get(id, Next))
            after
                stop(Reopened)
            end
        end)
    end}.

bounded_metadata_and_raw_response_test_() ->
    {timeout, 10, fun() ->
        with_services(#{max_metadata_bytes => 64, max_record_bytes => 4096}, fun(_Sup, _Dir) ->
            Spec = {data, <<"a">>, <<"a">>},
            Raw = response(<<"a">>, cid(1)),
            TooMuchMeta = #{payload => binary:copy(<<"x">>, 128)},
            ?assertMatch({error, {partial_success, #{phase := validation}}},
                sudarfs:record_add(sudarfs, Spec, Raw, TooMuchMeta)),
            HugeRaw = {ok, [(row(<<"a">>, cid(1)))#{
                <<"extra">> => binary:copy(<<"x">>, 8192)
            }]},
            ?assertMatch({error, {partial_success, #{phase := validation}}},
                sudarfs:record_add(sudarfs, Spec, HugeRaw, #{})),
            ?assertMatch(#{recorded_count := 0, pending_count := 0}, sudarfs:state(sudarfs)),
            ?assertEqual({error, not_found}, damage_ipfs:pin_status(cid(1))),
            ?assertMatch({ok, #{id := 1}}, sudarfs:record_add(sudarfs, Spec, Raw, #{small => true}))
        end)
    end}.

journal_byte_budget_rejects_without_issuing_receipt_test_() ->
    {timeout, 15, fun() ->
        with_services(#{max_record_bytes => 4096, max_journal_bytes => 16384, max_entries => 100},
            fun(_Sup, _Dir) ->
                Meta = #{payload => binary:copy(<<"x">>, 1024)},
                {Accepted, FailedCid, Error} = fill_byte_budget(1, 20, Meta),
                ?assert(Accepted > 0),
                ?assert(Accepted < 20),
                ?assertMatch({error, {partial_success, #{phase := admission}}}, Error),
                ?assertEqual(Accepted, maps:get(recorded_count, sudarfs:state(sudarfs))),
                ?assertEqual({error, not_found}, damage_ipfs:pin_status(FailedCid)),
                %% Reservation for the immutable manifest must allow already
                %% acknowledged entries to commit even when admission is full.
                ?assertMatch({ok, #{count := Accepted}}, sudarfs:commit_now(sudarfs))
            end)
    end}.

corrupt_journal_fails_closed_without_reset_test_() ->
    {timeout, 15, fun() ->
        with_services(#{}, fun(Sup, Dir) ->
            Spec = {data, <<"retained">>, <<"retained.txt">>},
            Raw = response(<<"retained.txt">>, cid(1)),
            {ok, Receipt} = sudarfs:record_add(sudarfs, Spec, Raw, #{}),
            ok = supervisor:terminate_child(Sup, sudarfs),
            JournalDir = filename:join(Dir, "sudarfs"),
            JournalFile = filename:join(JournalDir, "sudarfs.dets"),
            BadKey = {invalid_sudarfs_schema, 1},
            BadRecord = {BadKey, <<"unknown journal record">>},
            with_journal(JournalFile, fun(Tab) ->
                ok = dets:insert(Tab, BadRecord),
                ok = dets:sync(Tab)
            end),
            Opts = #{data_dir => JournalDir, commit_interval_ms => 0},
            Rejected = isolated_start(Opts),
            stop_unexpected_start(Rejected),
            ?assertMatch({error, {journal_recovery_failed, _, _}}, Rejected),
            %% Failed recovery must leave evidence intact. Remove only the
            %% deliberately injected invalid record using the real DETS API.
            with_journal(JournalFile, fun(Tab) ->
                ?assertEqual([BadRecord], dets:lookup(Tab, BadKey)),
                ok = dets:delete(Tab, BadKey),
                ok = dets:sync(Tab)
            end),
            {ok, Reopened} = isolated_start(Opts),
            try
                ?assertEqual({ok, Receipt}, sudarfs:receipt(Reopened, 1)),
                ?assertMatch(#{recorded_count := 1, pending_count := 1}, sudarfs:state(Reopened))
            after
                stop(Reopened)
            end
        end)
    end}.

malformed_and_ambiguous_results_preserve_journal_test_() ->
    {timeout, 10, fun() ->
        with_services(#{}, fun(_Sup, _Dir) ->
            Spec = {data, <<"known">>, <<"known.txt">>},
            Raw = response(<<"known.txt">>, cid(1)),
            {ok, Original} = sudarfs:record_add(sudarfs, Spec, Raw, #{}),
            BadResponses = [
                {ok, []},
                {ok, #{unexpected => true}},
                {ok, [#{<<"Name">> => <<"known.txt">>}]},
                {ok, [row(<<"known.txt">>, <<"invalid/cid">>)]},
                {ok, [row(<<"known.txt">>, cid(2)), malformed]}
            ],
            lists:foreach(
                fun(Bad) ->
                    ?assertMatch({error, _}, sudarfs:record_add(sudarfs, Spec, Bad, #{}))
                end,
                BadResponses
            ),
            Directory = {directory, "/fake/album"},
            MissingRoot = {ok, [row(<<"album/child">>, cid(2))]},
            AmbiguousRoot = {ok, [row(<<"album">>, cid(2)), row(<<"album">>, cid(3))]},
            ?assertMatch({error, _}, sudarfs:record_add(sudarfs, Directory, MissingRoot, #{})),
            ?assertMatch({error, _}, sudarfs:record_add(sudarfs, Directory, AmbiguousRoot, #{})),
            ?assertMatch({error, _}, sudarfs:record_add(sudarfs, Spec, Raw, not_a_map)),
            ?assert(is_process_alive(whereis(sudarfs))),
            ?assertEqual({ok, Original}, sudarfs:receipt(sudarfs, 1)),
            ?assertMatch(#{recorded_count := 1, pending_count := 1}, sudarfs:state(sudarfs)),
            %% Ordinary upload errors preserve their original shape and do
            %% not become journal successes through either facade API.
            ok = damage_ipfs_review_backend:rules(#{{add, Spec} => {error, offline}}),
            ?assertEqual({error, offline}, damage_ipfs:add(Spec)),
            ?assertEqual({error, offline}, damage_ipfs:add(Spec, #{})),
            ?assertMatch(#{recorded_count := 1}, sudarfs:state(sudarfs))
        end)
    end}.

durable_receipts_manifests_and_unpin_test_() ->
    {timeout, 15, fun() ->
        with_services(#{}, fun(_Sup, _Dir) ->
            A = {data, <<"a">>, <<"a">>},
            B = {data, <<"b">>, <<"b">>},
            C = {data, <<"c">>, <<"c">>},
            {ok, R1} = sudarfs:record_add(sudarfs, A, response(<<"a">>, cid(1)), #{v => 1}),
            {ok, R2} = sudarfs:record_add(sudarfs, B, response(<<"b">>, cid(2)), #{v => 2}),
            {ok, M1} = sudarfs:commit_now(sudarfs),
            ?assertMatch(#{
                manifest_id := 1, entry_ids := [1, 2], count := 2,
                status := local_commitment, durability := local,
                anchor_status := not_configured,
                root_format := <<"sudarfs-cid-list-v1">>
            }, M1),
            %% Independent SHA-256 test vector for domain || uint64 count ||
            %% uint32 length-prefixed root CIDs; no production hash helper.
            ExpectedRoot = binary:decode_hex(
                <<"D12EAED0FD22D982AD1C68723EE04F2775A701C136C0C2A6F3484047AF64AA99">>
            ),
            ?assertEqual(ExpectedRoot, maps:get(root, M1)),
            ?assertEqual({ok, M1}, sudarfs:manifest(sudarfs, latest)),
            {ok, R3} = sudarfs:record_add(sudarfs, C, response(<<"c">>, cid(3)), #{}),
            {ok, #{revision := UnpinRevision}} = damage_ipfs:unpin_async(cid(1)),
            OldTracker = whereis(sudarfs),
            Client = whereis(damage_ipfs_client),
            Store = whereis(damage_ipfs_store),
            Ref = erlang:monitor(process, OldTracker),
            exit(OldTracker, kill),
            receive {'DOWN', Ref, process, OldTracker, _} -> ok after 2000 -> error(no_tracker_down) end,
            await(fun() -> is_new_pid(sudarfs, OldTracker) end),
            ?assertEqual(Client, whereis(damage_ipfs_client)),
            ?assertEqual(Store, whereis(damage_ipfs_store)),
            ?assertEqual({ok, R1}, sudarfs:receipt(sudarfs, 1)),
            ?assertEqual({ok, R2}, sudarfs:receipt(sudarfs, 2)),
            ?assertEqual({ok, R3}, sudarfs:receipt(sudarfs, 3)),
            ?assertEqual({ok, M1}, sudarfs:manifest(sudarfs, 1)),
            ?assertMatch(#{recorded_count := 3, pending_count := 1, manifest_count := 1},
                sudarfs:state(sudarfs)),
            %% Recovery must not recreate a pin intent the operator later
            %% replaced with an explicit unpin.
            ?assertMatch({ok, #{desired := unpinned, revision := UnpinRevision}},
                damage_ipfs:pin_status(cid(1))),
            {ok, M2} = sudarfs:commit_now(sudarfs),
            ?assertEqual([3], maps:get(entry_ids, M2)),
            ?assertEqual([cid(3)], maps:get(cids, M2)),
            ?assertEqual({error, empty_buffer}, sudarfs:commit_now(sudarfs)),
            ?assertEqual({ok, M1}, sudarfs:manifest(sudarfs, 1))
        end)
    end}.

capacity_reports_uploaded_but_unrecorded_test_() ->
    {timeout, 10, fun() ->
        with_services(#{max_entries => 1}, fun(_Sup, _Dir) ->
            A = {data, <<"a">>, <<"a">>},
            B = {data, <<"b">>, <<"b">>},
            RawA = response(<<"a">>, cid(1)),
            RawB = response(<<"b">>, cid(2)),
            ok = damage_ipfs_review_backend:rules(#{{add, A} => RawA, {add, B} => RawB}),
            ?assertMatch({ok, #{id := 1}}, damage_ipfs:add(A, #{})),
            ?assertMatch({error, {sudarfs_record_failed, #{upload_result := RawB}}},
                damage_ipfs:add(B, #{})),
            %% Legacy callers still get the backend's success, while the
            %% strict API above explicitly reports failed durable admission.
            ?assertEqual(RawB, damage_ipfs:add(B)),
            ?assertMatch(#{recorded_count := 1, pending_count := 1}, sudarfs:state(sudarfs)),
            ?assertEqual({error, not_found}, damage_ipfs:pin_status(cid(2))),
            ?assertMatch({ok, #{count := 1}}, sudarfs:commit_now(sudarfs)),
            %% Retained audit history counts toward the bound after commit.
            ?assertMatch({error, {sudarfs_record_failed, #{upload_result := RawB}}},
                damage_ipfs:add(B, #{})),
            ?assertEqual(4, length(add_calls())),
            CallsBefore = add_calls(),
            ?assertEqual({error, invalid_metadata}, damage_ipfs:add(A, not_a_map)),
            ?assertEqual(CallsBefore, add_calls())
        end)
    end}.

retention_failure_cannot_issue_durable_receipt_test_() ->
    {timeout, 10, fun() ->
        with_services(#{}, fun(Sup, _Dir) ->
            Spec = {data, <<"a">>, <<"a">>},
            Raw = response(<<"a">>, cid(1)),
            ok = damage_ipfs_review_backend:rules(#{{add, Spec} => Raw}),
            %% Public supervisor control provides a real missing dependency
            %% without modifying production code or replacing persistence.
            ok = supervisor:terminate_child(Sup, damage_ipfs_store),
            ?assertMatch({error, {sudarfs_record_failed, #{upload_result := Raw}}},
                damage_ipfs:add(Spec, #{})),
            ?assertMatch(#{recorded_count := 0, pending_count := 0}, sudarfs:state(sudarfs)),
            ?assertEqual({error, not_found}, sudarfs:receipt(sudarfs, 1)),
            {ok, _} = supervisor:restart_child(Sup, damage_ipfs_store),
            ?assertMatch({ok, #{id := 1}}, damage_ipfs:add(Spec, #{}))
        end)
    end}.

disabled_tracker_preserves_legacy_api_test_() ->
    {timeout, 10, fun() ->
        with_services(#{enabled => false}, fun(_Sup, _Dir) ->
            ?assertEqual(undefined, whereis(sudarfs)),
            Spec = {data, <<"untracked">>, <<"a">>},
            Raw = response(<<"a">>, cid(1)),
            ok = damage_ipfs_review_backend:rules(#{{add, Spec} => Raw}),
            %% The active supervisor is disabled even if the env changes.
            application:set_env(damage, ipfs_runtime, [{sudarfs, [{enabled, true}]}]),
            ?assertEqual(Raw, damage_ipfs:add(Spec)),
            ?assertMatch({error, {sudarfs_record_failed, #{reason := disabled, upload_result := Raw}}},
                damage_ipfs:add(Spec, #{})),
            ?assertEqual([{add, Spec}, {add, Spec}], add_calls()),
            ?assertEqual({error, not_found}, damage_ipfs:pin_status(cid(1)))
        end)
    end}.

temporarily_missing_tracker_reports_partial_success_test_() ->
    {timeout, 10, fun() ->
        with_services(#{}, fun(Sup, _Dir) ->
            Spec = {data, <<"a">>, <<"a">>},
            Raw = response(<<"a">>, cid(1)),
            ok = damage_ipfs_review_backend:rules(#{{add, Spec} => Raw}),
            ok = supervisor:terminate_child(Sup, sudarfs),
            ?assertEqual(Raw, damage_ipfs:add(Spec)),
            ?assertMatch({error, {sudarfs_record_failed, #{reason := not_started, upload_result := Raw}}},
                damage_ipfs:add(Spec, #{})),
            ?assertEqual({error, not_started}, maps:get(sudarfs, damage_ipfs:status())),
            {ok, _} = supervisor:restart_child(Sup, sudarfs),
            ?assertMatch({ok, #{id := 1}}, damage_ipfs:add(Spec, #{}))
        end)
    end}.

legacy_channel_is_never_self_acknowledged_test_() ->
    {timeout, 10, fun() ->
        Parent = self(),
        Channel = spawn(fun() ->
            receive Message -> Parent ! {unexpected_channel_call, Message} end
        end),
        try
            with_services(#{channel => Channel, ct => <<"ct_test">>}, fun(_Sup, _Dir) ->
                Spec = {data, <<"a">>, <<"a">>},
                {ok, _} = sudarfs:record_add(sudarfs, Spec, response(<<"a">>, cid(1)), #{}),
                {ok, Manifest} = sudarfs:commit_now(sudarfs),
                ?assertEqual(local_commitment, maps:get(status, Manifest)),
                ?assertEqual(unsupported_channel_protocol, maps:get(anchor_status, Manifest)),
                ?assertNot(maps:is_key(round, Manifest)),
                ?assertNot(maps:is_key(state_hash, Manifest)),
                receive
                    {unexpected_channel_call, Message} -> error({channel_was_called, Message})
                after 50 -> ok
                end
            end)
        after
            exit(Channel, kill)
        end
    end}.

indexing_is_bounded_and_does_not_block_storage_test_() ->
    {timeout, 15, fun() ->
        Parent = self(),
        Tag = make_ref(),
        IndexFun = fun(Cid, _Meta) ->
            Parent ! {Tag, started, self(), Cid},
            receive finish -> ok end
        end,
        with_services(#{index_fun => IndexFun, index_queue_limit => 1, index_timeout_ms => 2000},
            fun(_Sup, _Dir) ->
                A = {data, <<"a">>, <<"a">>},
                B = {data, <<"b">>, <<"b">>},
                C = {data, <<"c">>, <<"c">>},
                {ok, _} = sudarfs:record_add(sudarfs, A, response(<<"a">>, cid(1)), #{}),
                Worker1 = receive
                    {Tag, started, W1, _} -> W1
                after 1000 -> error(index_not_started)
                end,
                {ok, _} = sudarfs:record_add(sudarfs, B, response(<<"b">>, cid(2)), #{}),
                {ok, _} = sudarfs:record_add(sudarfs, C, response(<<"c">>, cid(3)), #{}),
                ?assertMatch(#{recorded_count := 3, indexing := #{running := true, queued := 1, dropped := 1}},
                    sudarfs:state(sudarfs)),
                Worker1 ! finish,
                Worker2 = receive
                    {Tag, started, W2, _} -> W2
                after 1000 -> error(queued_index_not_started)
                end,
                ?assertNotEqual(Worker1, Worker2),
                await(fun() ->
                    Index = maps:get(indexing, sudarfs:state(sudarfs)),
                    maps:get(timeouts, Index) =:= 1
                end),
                await(fun() -> not is_process_alive(Worker2) end),
                ?assertMatch(#{recorded_count := 3, pending_count := 3,
                    indexing := #{running := false, queued := 0, completed := 1, failed := 1,
                        dropped := 1, timeouts := 1}}, sudarfs:state(sudarfs)),
                ?assertMatch({ok, #{count := 3}}, sudarfs:commit_now(sudarfs))
            end)
    end}.

automatic_local_commit_test_() ->
    {timeout, 10, fun() ->
        with_services(#{buffer_limit => 2, batch_size => 1}, fun(_Sup, _Dir) ->
            A = {data, <<"a">>, <<"a">>},
            B = {data, <<"b">>, <<"b">>},
            {ok, _} = sudarfs:record_add(sudarfs, A, response(<<"a">>, cid(1)), #{}),
            {ok, _} = sudarfs:record_add(sudarfs, B, response(<<"b">>, cid(2)), #{}),
            await(fun() -> maps:get(manifest_count, sudarfs:state(sudarfs)) >= 1 end),
            {ok, First} = sudarfs:manifest(sudarfs, 1),
            ?assertEqual([1], maps:get(entry_ids, First)),
            ?assertEqual(local_commitment, maps:get(status, First)),
            ?assertEqual(not_configured, maps:get(anchor_status, First))
        end),
        with_services(#{commit_interval_ms => 50}, fun(_Sup, _Dir) ->
            Spec = {data, <<"a">>, <<"a">>},
            {ok, _} = sudarfs:record_add(sudarfs, Spec, response(<<"a">>, cid(1)), #{}),
            await(fun() -> maps:get(manifest_count, sudarfs:state(sudarfs)) =:= 1 end),
            ?assertMatch(#{pending_count := 0}, sudarfs:state(sudarfs))
        end)
    end}.

with_services(Overrides, Fun) ->
    {ok, _} = application:ensure_all_started(crypto),
    Dir = temp_dir(),
    Keys = [ipfs_runtime, state_dir, ipfs_managed],
    Saved = [{K, application:get_env(damage, K)} || K <- Keys],
    try
        application:set_env(damage, state_dir, filename:join(Dir, "state")),
        application:set_env(damage, ipfs_managed, false),
        Tracker = maps:merge(#{enabled => true, buffer_limit => 0, commit_interval_ms => 0}, Overrides),
        Opts = [
            {backend, damage_ipfs_review_backend},
            {managed_kubo, false},
            {ipfs_api, "http://127.0.0.1:1"},
            {data_dir, Dir},
            {client_concurrency, 1},
            {request_timeout_ms, 1000},
            {loop_timeout_ms, 5000},
            {pin_poll_ms, 60000},
            {health_interval_ms, 60000},
            {reconcile_interval_ms, 60000},
            {peer_interval_ms, 60000},
            {sudarfs, Tracker}
        ],
        application:set_env(damage, ipfs_runtime, Opts),
        {ok, Backend} = damage_ipfs_review_backend:start_link(),
        unlink(Backend),
        try
            {ok, Sup} = damage_ipfs_sup:start_link(Opts),
            unlink(Sup),
            try Fun(Sup, Dir) after stop(Sup) end
        after
            stop(Backend)
        end
    after
        [restore_env(K, V) || {K, V} <- Saved],
        _ = file:del_dir_r(Dir)
    end.

restore_env(Key, undefined) -> application:unset_env(damage, Key);
restore_env(Key, {ok, Value}) -> application:set_env(damage, Key, Value).

temp_dir() ->
    Base = case os:getenv("TMPDIR") of false -> "/tmp"; Value -> Value end,
    Suffix = binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12))),
    Dir = filename:join(Base, "sudarfs-eunit-" ++ Suffix),
    ok = file:make_dir(Dir),
    Dir.

row(Name, Cid) -> #{<<"Name">> => Name, <<"Hash">> => Cid, <<"Size">> => <<"12">>}.
response(Name, Cid) -> {ok, [row(Name, Cid)]}.

cid(N) -> <<"b", (binary:copy(<<($a + N)>>, 32))/binary>>.

add_calls() -> [Request || {add, _} = Request <- damage_ipfs_review_backend:calls()].

fill_byte_budget(N, Maximum, _Meta) when N > Maximum ->
    error(journal_byte_budget_was_not_enforced);
fill_byte_budget(N, Maximum, Meta) ->
    Cid = cid(N),
    Spec = {data, <<"bounded">>, <<"bounded.txt">>},
    Raw = response(<<"bounded.txt">>, Cid),
    case sudarfs:record_add(sudarfs, Spec, Raw, Meta) of
        {ok, _Receipt} -> fill_byte_budget(N + 1, Maximum, Meta);
        {error, _} = Error -> {N - 1, Cid, Error}
    end.

with_journal(Path, Fun) ->
    {ok, Tab} = dets:open_file(sudarfs_eunit_mutation, [{file, Path}, {type, set}]),
    try Fun(Tab) after ok = dets:close(Tab) end.

%% Keep expected startup-failure EXIT signals away from EUnit's test process.
isolated_start(Opts) ->
    Parent = self(),
    Tag = make_ref(),
    {Starter, Monitor} = spawn_monitor(fun() ->
        process_flag(trap_exit, true),
        Result = sudarfs:start_link(Opts),
        case Result of {ok, Server} -> unlink(Server); _ -> ok end,
        Parent ! {Tag, Result}
    end),
    receive
        {Tag, Result} ->
            receive
                {'DOWN', Monitor, process, Starter, normal} -> Result;
                {'DOWN', Monitor, process, Starter, Reason} -> error({start_helper_failed, Reason})
            after 2000 -> error(start_helper_did_not_exit)
            end;
        {'DOWN', Monitor, process, Starter, Reason} -> error({start_helper_failed, Reason})
    after 5000 -> error(start_helper_timeout)
    end.

stop_unexpected_start({ok, Server}) -> stop(Server);
stop_unexpected_start(_) -> ok.

is_new_pid(Name, Previous) ->
    case whereis(Name) of P when is_pid(P), P =/= Previous -> true; _ -> false end.

await(Predicate) -> await(Predicate, erlang:monotonic_time(millisecond) + 5000).
await(Predicate, Deadline) ->
    case Predicate() of
        true -> ok;
        false ->
            case erlang:monotonic_time(millisecond) < Deadline of
                true -> timer:sleep(10), await(Predicate, Deadline);
                false -> error(await_timeout)
            end
    end.

stop(Pid) ->
    case is_process_alive(Pid) of
        false -> ok;
        true ->
            try gen_server:stop(Pid, normal, 5000)
            catch exit:_ -> ok
            end
    end.
