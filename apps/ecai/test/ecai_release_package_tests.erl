-module(ecai_release_package_tests).
-include_lib("eunit/include/eunit.hrl").

keys() -> crypto:generate_key(eddsa,ed25519).
sealed() ->
    {Pub,Priv}=keys(), {ok,E}=ecai_release_package:create(ecai_release_package:example()),
    {ok,S}=ecai_release_package:sign(E,<<"owner-release-key">>,Priv),
    {S,#{<<"owner-release-key">>=>Pub}}.

canonical_signature_vector_test() ->
    %% Public fixture seed, never a deployment key. Locks the encoding contract.
    Seed=list_to_binary(lists:seq(0,31)),
    {ok,E}=ecai_release_package:create(ecai_release_package:example()),
    ?assertEqual(<<"7eb55703598249814a3aaf8cb42dd064349462dd1e8f45ece6c781be1d3481c8">>,maps:get(release_id,E)),
    {ok,S}=ecai_release_package:sign(E,<<"owner-release-key">>,Seed),
    [Signature]=maps:get(signatures,S),
    ?assertEqual(<<"9flzxGMc4fyFBZw0z+ph5cmEqwHaiRsBTcygE3AdigXuVTrrOU+D9FHuAbQl2oQ5mqvTwSvrRjW6bYdD4cdUBg==">>,
                 maps:get(<<"signature">>,Signature)).

signature_and_canonical_roundtrip_test() ->
    {E,Trust}=sealed(), {ok,B}=ecai_release_package:export(E),
    {ok,Imported}=ecai_release_package:import(B),
    ?assertEqual(E,Imported), ?assertMatch({ok,_},ecai_release_package:verify(Imported,Trust)),
    ?assertEqual(<<"{\"a\":1,\"z\":[2,3]}">>,
                 ecai_release_package:canonical(#{<<"z">>=>[2,3],<<"a">>=>1})).

tampered_release_rejected_test() ->
    {E,Trust}=sealed(), M=maps:get(manifest,E),
    Changed=E#{manifest=>M#{<<"version">>=><<"forged">>}},
    ?assertEqual({error,digest_mismatch},ecai_release_package:verify(Changed,Trust)),
    ?assertEqual({error,untrusted_publisher},ecai_release_package:verify(E,#{})),
    {Pub,_}=keys(),
    ?assertEqual({error,invalid_signature},ecai_release_package:verify(E,#{<<"owner-release-key">>=>Pub})).

rehashed_manifest_still_requires_signature_test() ->
    {E,Trust}=sealed(), M=maps:get(manifest,E),
    {ok,Changed}=ecai_release_package:create(M#{<<"version">>=><<"forged">>}),
    ?assertEqual({error,invalid_signature},ecai_release_package:verify(
        Changed#{signatures=>maps:get(signatures,E)},Trust)).

ambiguous_json_and_unsafe_files_test() ->
    ?assertEqual({error,duplicate_key},ecai_release_package:import(<<"{\"schema\":1,\"schema\":2}">>)),
    M=ecai_release_package:example(), [A]=maps:get(artifacts,M),
    ?assertEqual({error,unsafe_artifact_name},ecai_release_package:create(M#{artifacts=>[A#{name=><<"../bin/evil">>}]})),
    ?assertEqual({error,unexpected_or_missing_field},ecai_release_package:create(M#{secret=><<"no">>})).

failed_and_missing_checks_test() ->
    M=ecai_release_package:example(), B=maps:get(build,M), [C|_]=maps:get(checks,B),
    ?assertEqual({error,checks_not_passed},ecai_release_package:create(M#{build=>B#{checks=>[C#{status=><<"skipped">>}]}})),
    ?assertEqual({error,missing_required_checks},ecai_release_package:create(M#{build=>B#{checks=>[C]}})).

directory_verification_and_corruption_test() ->
    Dir=filename:join("/tmp","ecai-package-"++integer_to_list(erlang:unique_integer([positive]))),
    ok=file:make_dir(Dir), File=filename:join(Dir,"damage.tar.gz"),
    try
        ok=file:write_file(File,<<"release artifact bytes">>),
        ok=file:write_file(filename:join(Dir,"release-manual.md"),<<"example">>),
        {ok,D}=ecai_release_package:digest_file(File),
        M0=ecai_release_package:example(), [A0]=maps:get(artifacts,M0),
        M=M0#{artifacts=>[maps:merge(A0,D)]},
        {Pub,Priv}=keys(), {ok,E}=ecai_release_package:create(M),
        {ok,S}=ecai_release_package:sign(E,<<"owner-release-key">>,Priv),
        {ok,Json}=ecai_release_package:export(S),ok=file:write_file(filename:join(Dir,"release.json"),Json),
        Trust=#{<<"owner-release-key">>=>Pub},
        Runtime=#{os=><<"linux">>,arch=><<"x86_64">>,otp=><<"28">>,nif_abi=><<"2.17">>,data_schema=>1,config_schema=>1},
        ?assertMatch({ok,#{release_id:=_}},ecai_release_package:verify_directory(Dir,Trust,Runtime)),
        ?assertEqual({error,incompatible_runtime},ecai_release_package:verify_directory(Dir,Trust,Runtime#{otp=><<"27">>})),
        ok=file:write_file(File,<<"corrupt artifact bytes">>),
        ?assertMatch({error,_},ecai_release_package:verify_directory(Dir,Trust,Runtime)),
        ok=file:delete(File),ok=file:make_symlink("release.json",File),
        ?assertMatch({error,_},ecai_release_package:verify_directory(Dir,Trust,Runtime))
    after file:del_dir_r(Dir) end.
