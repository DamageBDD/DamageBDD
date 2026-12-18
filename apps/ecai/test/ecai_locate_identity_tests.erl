-module(ecai_locate_identity_tests).
-include_lib("eunit/include/eunit.hrl").

invalid_test() ->
    ?assertEqual({error, invalid_identity}, ecai_locate_identity:resolve(#{})),
    ?assertEqual({error, invalid_sha256}, ecai_locate_identity:from_sha256(<<"bad">>)),
    ?assertEqual({error, invalid_sha256},
                 ecai_locate_identity:from_sha256(binary:copy(<<"z">>, 64))).

%% Some desktop/test builds intentionally ship without the ECAI NIF.
native_test_() ->
    case code:priv_dir(ecai) of
        {error, _} -> [];
        Dir ->
            case filelib:is_regular(filename:join(Dir, "ecai.so")) of
                true -> {timeout, 30, fun vector/0};
                false -> []
            end
    end.

vector() ->
    Expected = #{<<"domain">> => <<"ECAI-LOCATE:CONTENT-SHA256:V1">>,
        <<"sha256">> => <<"edeaaff3f1774ad2888673770c6d64097e391bc362d7d6fb34982ddf0efd18cb">>,
        <<"x_le">> => <<"72f32671ec429453ca7347333d1071fe5dad908d12548d068b86499e0141f151">>,
        <<"y_le">> => <<"409293e7deca0e7d10b2beb6cbb440a96a0f05df7f48cb67d718e3b3dcee203e">>,
        <<"counter">> => 0},
    ?assertEqual({ok, Expected}, ecai_locate_identity:from_sha256(maps:get(<<"sha256">>, Expected))),
    ?assertEqual({error, identity_mismatch}, ecai_locate_identity:resolve(Expected#{<<"counter">> := 1})),
    File = filename:join("/tmp", "ecai-id-" ++
        binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(16)))),
    try
        lists:foreach(fun(Bytes) ->
            ok = file:write_file(File, Bytes),
            {ok, Id} = ecai_locate:identity(File),
            Sha = binary:encode_hex(crypto:hash(sha256, Bytes), lowercase),
            ?assertEqual({ok, Id}, ecai_locate_identity:from_sha256(Sha))
        end, [<<>>, <<"abc\n">>, <<0,1,0,255>>, binary:copy(<<"a">>, 1048583)])
    after
        file:delete(File)
    end.
