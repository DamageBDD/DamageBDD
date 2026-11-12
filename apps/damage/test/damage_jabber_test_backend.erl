%% TEST ONLY. No production code defaults to this module.
-module(damage_jabber_test_backend).
-export([prepare/4, capabilities/1, retrieve/3, converse/4]).
prepare(_, _, _, _) -> {ok, <<"tx_unsigned_test_fixture">>}.
capabilities(_) -> {ok, #{<<"knowledge_available">> => true,
                         <<"conversation_available">> => true,
                         <<"allowed_index_ids">> => [<<"project">>]}}.
retrieve(_, _, _) -> {ok, []}.
converse(_, _, _, _) -> {error, test_model_not_configured}.
