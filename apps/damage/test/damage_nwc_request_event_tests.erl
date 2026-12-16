-module(damage_nwc_request_event_tests).
-include_lib("eunit/include/eunit.hrl").

wallet() -> binary:encode_hex(<<23:256>>, lowercase).

signed(Kind, Tags) ->
    %% Deterministic, test-only Schnorr key and opaque fixture ciphertext.
    SK = <<7:256>>,
    {ok, PK} = nostrlib_schnorr:new_publickey(SK),
    Event = damage_nostr_event:ensure_event_id(#{
        pubkey => binary:encode_hex(PK, lowercase), kind => Kind,
        created_at => 1700000000, tags => Tags, content => <<"ciphertext">>
    }),
    Hash = binary:decode_hex(maps:get(id, Event)),
    {ok, Sig} = nostrlib_schnorr:sign(Hash, SK, <<0:256>>),
    Event#{sig => binary:encode_hex(Sig, lowercase)}.

request() ->
    signed(23194, [[<<"p">>, wallet()], [<<"encryption">>, <<"nip04">>]]).

valid_envelopes_test() ->
    E = request(),
    Wire = jsx:decode(jsx:encode(E), [return_maps]),
    ?assertEqual({ok, E}, damage_nwc_request_event:verify(Wire, wallet())),
    ?assertEqual({ok, E}, damage_nwc_request_event:verify(E, wallet())).

invalid_signature_or_envelope_test() ->
    E = request(),
    P = [<<"p">>, wallet()],
    lists:foreach(fun reject/1, [
        E#{content => <<"changed">>}, E#{id => wallet()},
        E#{sig => binary:encode_hex(<<0:512>>)},
        E#{<<"pubkey">> => wallet()}, maps:remove(created_at, E),
        maps:remove(sig, E), E#{tags => [P, [<<"p">>]]},
        E#{tags => [P, 123]}, undefined
    ]),
    ?assertMatch({error, _}, damage_nwc_request_event:verify(E, undefined)).

wrong_signed_kind_or_recipient_test() ->
    P = [<<"p">>, wallet()],
    Other = [<<"p">>, binary:encode_hex(<<42:256>>, lowercase)],
    lists:foreach(fun reject/1, [
        signed(23195, [P]), signed(23194, []), signed(23194, [Other]),
        signed(23194, [P, Other]), signed(23194, [P, P]),
        signed(23194, [P, [<<"p">>]])
    ]).

unsigned_wrapper_is_ignored_test() ->
    State = {state, undefined, undefined, undefined, wallet(), undefined},
    Wrapper = #{event_id => wallet(), client_pubkey => wallet(), content => <<"bad">>},
    ?assertEqual(ok, damage_nwc_wallet:handle_request_event(Wrapper, State)),
    ?assertEqual(ok, damage_nwc_wallet:handle_request_event(Wrapper#{event => #{}}, State)),
    ?assertEqual(ok, damage_nwc_wallet:handle_event(request(), {state})).

reject(E) ->
    ?assertEqual({error, invalid_request_event}, damage_nwc_request_event:verify(E, wallet())).
