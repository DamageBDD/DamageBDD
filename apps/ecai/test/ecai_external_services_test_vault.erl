%% TEST DOUBLE ONLY. Production always defaults to the encrypted `secrets` module.
-module(ecai_external_services_test_vault).
-export([reset/0,fail/1,encrypt_store/3,retrieve_decrypt/2,delete_secret/2,sync/0,entries/0]).
-define(KEY,{?MODULE,state}).
reset()->persistent_term:put(?KEY,#{fail=>false,entries=>#{}}),ok.
fail(B)->S=persistent_term:get(?KEY),persistent_term:put(?KEY,S#{fail=>B}),ok.
entries()->maps:get(entries,persistent_term:get(?KEY)).
encrypt_store(node,Ref,Secret)->
    S=persistent_term:get(?KEY),false=maps:get(fail,S),
    persistent_term:put(?KEY,S#{entries=>maps:put(Ref,Secret,maps:get(entries,S))}),ok.
retrieve_decrypt(node,Ref)->case maps:find(Ref,entries()) of {ok,V}->{ok,V};error->error end.
delete_secret(node,Ref)->S=persistent_term:get(?KEY),persistent_term:put(?KEY,S#{entries=>maps:remove(Ref,entries())}),ok.
sync()->ok.
