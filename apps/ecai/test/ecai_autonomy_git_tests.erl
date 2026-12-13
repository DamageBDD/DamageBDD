-module(ecai_autonomy_git_tests).
-include_lib("eunit/include/eunit.hrl").

protected_authority_test() ->
    Paths=[<<"apps/ecai/src/ecai_autonomy_policy.erl">>,
           <<"apps/damage/src/damage_nwc_wallet.erl">>,
           <<"rebar.config">>,<<".github/workflows/deploy.yml">>,
           <<"apps/ecai/priv/contracts/release_nft.aes">>,<<"../outside">>],
    [?assert(ecai_autonomy_git:protected_path(P,[])) || P<-Paths],
    ?assertNot(ecai_autonomy_git:protected_path(<<"apps/ecai/src/ecai_tokenizer.erl">>,[])),
    ?assert(ecai_autonomy_git:protected_path(<<"apps/ecai/src/ecai_tokenizer.erl">>,[<<"apps/ecai/src">>])).

ref_scope_test() ->
    ?assert(ecai_autonomy_git:valid_ref(<<"refs/heads/ecai/reviews/123abc">>)),
    [?assertNot(ecai_autonomy_git:valid_ref(R)) ||
        R<-[<<"main">>,<<"refs/tags/v1">>,<<"refs/heads/x..y">>,
            <<"refs/heads/x;cmd">>,<<"refs/heads/x.lock">>,<<"refs/heads/x/">>]].

not_configured_test() ->
    application:unset_env(ecai,autonomy_git),
    ?assertEqual({error,autonomy_git_not_configured},ecai_autonomy_git:run(#{},#{},<<"w">>)).
