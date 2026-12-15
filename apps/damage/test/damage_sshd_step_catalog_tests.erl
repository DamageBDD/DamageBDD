-module(damage_sshd_step_catalog_tests).
-include_lib("eunit/include/eunit.hrl").

ssh_assertion_catalog_keywords_test() ->
    Catalog = ssh_catalog(),
    Cases = [
        <<"the SSH Fail2ban journal filter and ban policy must be active">>,
        <<"the SSH policy file must select filter \"sshd[mode=aggressive]\"">>,
        <<"the SSH jail must read the journal for unit \"sshd.service\" or process \"sshd-session\"">>,
        <<"the SSH jail must ban after \"5\" matching failures from one IP within \"600\" seconds for \"3600\" seconds">>,
        <<"the SSH jail must use the \"nftables\" ban action">>,
        <<"the installed SSH filter must count \"invalid user\"">>,
        <<"the installed SSH filter must ignore \"successful public-key login\"">>
    ],
    lists:foreach(fun(Text) ->
        ?assertEqual([<<"Then">>, <<"And">>], admitted_keywords(Catalog, Text))
    end, Cases),
    ?assertEqual([<<"When">>], admitted_keywords(Catalog, <<"I activate the local SSH Fail2ban policy">>)),
    ?assertEqual([], admitted_keywords(Catalog, <<"an unrelated SSH assertion">>)).

daily_feature_validates_test() ->
    Path = filename:join([code:priv_dir(damage), "features", "verification", "sshd-fail2ban.feature"]),
    {ok, Feature} = file:read_file(Path),
    ?assertMatch(#{valid := true, step_count := 12, diagnostics := []},
        damage_bdd_validator:validate(Feature, ssh_catalog())).

ssh_catalog() ->
    M = steps_fail2ban_sshd,
    {M, Beam, _} = code:get_object_code(M),
    {ok, {M, Md5}} = beam_lib:md5(Beam),
    {ok, {M, [{abstract_code, {raw_abstract_v1, Forms}}]}} =
        beam_lib:chunks(Beam, [abstract_code]),
    #{steps => damage_bdd_catalog:from_forms(atom_to_binary(M, utf8), Md5, Forms)}.

admitted_keywords(Catalog, Text) ->
    Parts = damage_step_tokenizer:tokenize(Text),
    [K || K <- [<<"Given">>, <<"When">>, <<"Then">>, <<"And">>, <<"But">>],
          damage_bdd_catalog:matches(Catalog, K, Parts) =/= []].
