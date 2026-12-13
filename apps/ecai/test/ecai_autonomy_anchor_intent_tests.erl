-module(ecai_autonomy_anchor_intent_tests).
-include_lib("eunit/include/eunit.hrl").

with_fixture(F) ->
    Root=filename:join("/tmp","ecai-anchor-intents-"++binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(12)))),
    {ok,Root}=ecai_autonomy_store:root(#{state_root=>Root}),
    R=binary:copy(<<"a">>,64),
    NFT=#{network_id=><<"ae-test">>,contract_id=><<"ct-fixture">>,issuer=><<"ak-issuer">>,recipient=><<"ak-owner">>},
    G=#{id=><<"owner">>,revision=>1,scope=>#{nft=>NFT}},
    P=#{release_id=>R,envelope=>#{release_id=>R},directory=>unicode:characters_to_binary(Root)},
    Op=ecai_release_nft:operation_id(NFT#{release_id=>R}),
    put(anchor_fake,#{grant=>G,allowed=>true,trace=>[],failure=>ipfs_unavailable,
        journal_failure=>false,operation_id=>Op,release_id=>R}),
    A=#{state_root=>fun()->{ok,Root} end,
        get_grant=>fun(_)->{ok,maps:get(grant,s())} end,
        check=>fun(_,_,publish_package,_)->
            case maps:get(allowed,s()) of true->{ok,#{}};false->{error,grant_inactive} end end,
        journal=>fun(_,E)->
            case maps:get(journal_failure,s()) of
                true->{error,offline};false->trace({journal,maps:get(type,E)}),{ok,E} end end,
        anchor_package=>fun(_,_,_,_)->
            trace({publish,maps:get(failure,s())}),
            case maps:get(failure,s()) of none->{pending,anchor(submitted)};E->{error,E} end end,
        reconcile=>fun(_)->trace({read,chain}),{ok,anchor(confirmed)} end},
    try F(A,P,G,Root) after erase(anchor_fake),file:del_dir_r(Root) end.
s()->get(anchor_fake).
set(K,V)->put(anchor_fake,(s())#{K=>V}),ok.
trace(E)->set(trace,[E|maps:get(trace,s())]).
trace()->lists:reverse(maps:get(trace,s())).
anchor(Status)->#{status=>Status,operation_id=>maps:get(operation_id,s()),release_id=>maps:get(release_id,s())}.

pre_record_ipfs_failure_survives_and_retries_test() -> with_fixture(fun(A,P,G,_) ->
    ?assertEqual({ok,#{status=>pending,reason=>ipfs_unavailable}},
        ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,A)),
    set(failure,none),
    ?assertEqual({ok,#{checked=>1,pending=>1}},ecai_autonomy_delivery:reconcile_anchors_with(A)),
    ?assertEqual(2,length([ok||{publish,_}<-trace()])),
    ?assertEqual([{journal,nft_anchor_intent},{journal,nft_anchor_attempt}],lists:sublist(trace(),2))
end).

revoked_grant_only_reads_existing_chain_receipt_test() -> with_fixture(fun(A,P,G,_) ->
    {ok,_}=ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,A),
    set(allowed,false),
    ?assertEqual({ok,#{checked=>1,pending=>0}},ecai_autonomy_delivery:reconcile_anchors_with(A)),
    ?assertEqual(1,length([ok||{publish,_}<-trace()])),
    ?assertEqual(1,length([ok||{read,_}<-trace()])),
    ?assertEqual({ok,#{checked=>0,pending=>0}},ecai_autonomy_delivery:reconcile_anchors_with(A))
end).

replacement_grant_cannot_republish_old_intent_test() -> with_fixture(fun(A,P,G,_) ->
    {ok,_}=ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,A),
    set(grant,G#{revision=>2}),
    ReadOnly=A#{reconcile=>fun(_)->trace({read,chain}),{error,anchor_not_found} end},
    ?assertEqual({ok,#{checked=>1,pending=>1}},ecai_autonomy_delivery:reconcile_anchors_with(ReadOnly)),
    ?assertEqual(1,length([ok||{publish,_}<-trace()]))
end).

journal_failure_prevents_first_publication_test() -> with_fixture(fun(A,P,G,_) ->
    set(journal_failure,true),
    ?assertEqual({error,journal_unavailable},ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,A)),
    ?assertEqual([],trace())
end).

failed_retry_journal_preserves_intent_without_publication_test() -> with_fixture(fun(A,P,G,_) ->
    {ok,_}=ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,A),
    set(journal_failure,true),
    ?assertEqual({error,journal_unavailable},ecai_autonomy_delivery:reconcile_anchors_with(A)),
    ?assertEqual(1,length([ok||{publish,_}<-trace()])),
    set(journal_failure,false),set(failure,none),
    ?assertEqual({ok,#{checked=>1,pending=>1}},ecai_autonomy_delivery:reconcile_anchors_with(A))
end).

submitted_is_not_reported_as_confirmed_test() -> with_fixture(fun(A,P,G,_) ->
    set(failure,none),
    ?assertMatch({ok,#{status:=submitted}},ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,A)),
    ?assertEqual({ok,#{checked=>1,pending=>1}},ecai_autonomy_delivery:reconcile_anchors_with(A))
end).

wrong_operation_receipt_never_confirms_test() -> with_fixture(fun(A,P,G,_) ->
    Wrong=A#{anchor_package=>fun(_,_,_,_)->{ok,(anchor(confirmed))#{operation_id=>binary:copy(<<"b">>,64)}} end},
    ?assertEqual({error,anchor_receipt_binding_conflict},ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,Wrong)),
    set(allowed,false),
    ?assertEqual({ok,#{checked=>1,pending=>0}},ecai_autonomy_delivery:reconcile_anchors_with(A))
end).

confirmed_recheck_reads_chain_without_republishing_test() -> with_fixture(fun(A,P,G,_) ->
    Confirm=A#{anchor_package=>fun(_,_,_,_)->trace({publish,confirmed}),{ok,anchor(confirmed)} end},
    ?assertMatch({ok,#{status:=confirmed}},ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,Confirm)),
    ?assertMatch({ok,#{status:=confirmed}},ecai_autonomy_delivery:anchor_with(P,G,<<"workflow">>,Confirm)),
    ?assertEqual(1,length([ok||{publish,_}<-trace()])),
    ?assertEqual(1,length([ok||{read,_}<-trace()]))
end).

reconciliation_is_bounded_and_rotates_pending_intents_test() -> with_fixture(fun(A,P,G,_) ->
    ReadOnly=A#{reconcile=>fun(Op)->trace({read,Op}),{error,anchor_not_found} end},
    [begin
        Release=string:lowercase(binary:encode_hex(crypto:hash(sha256,integer_to_binary(N)))),
        {ok,_}=ecai_autonomy_delivery:anchor_with(P#{release_id=>Release,envelope=>#{release_id=>Release}},
                                                G,integer_to_binary(N),ReadOnly)
     end||N<-lists:seq(1,20)],
    set(allowed,false),set(trace,[]),
    ?assertEqual({ok,#{checked=>16,pending=>20}},ecai_autonomy_delivery:reconcile_anchors_with(ReadOnly)),
    ?assertEqual({ok,#{checked=>16,pending=>20}},ecai_autonomy_delivery:reconcile_anchors_with(ReadOnly)),
    Reads=[Op||{read,Op}<-trace()],
    ?assertEqual(32,length(Reads)),?assertEqual(20,length(lists:usort(Reads)))
end).
