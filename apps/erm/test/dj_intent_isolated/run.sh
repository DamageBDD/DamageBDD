#!/bin/sh
set -eu
ECDJ_APP_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ECDJ_TEST_DIR=$(mktemp -d)
export ECDJ_APP_ROOT ECDJ_TEST_DIR
trap 'rm -rf "$ECDJ_TEST_DIR"' EXIT INT TERM
cp "$ECDJ_APP_ROOT/test/dj_intent_isolated/ecai_ollama_pool.erl.fixture" "$ECDJ_TEST_DIR/ecai_ollama_pool.erl"
"${ERL:-erl}" -noshell ${JSX_EBIN:+-pa "$JSX_EBIN"} -eval '
 App=os:getenv("ECDJ_APP_ROOT"), Tmp=os:getenv("ECDJ_TEST_DIR"),
 Files=[filename:join(Tmp,"ecai_ollama_pool.erl"), filename:join(App,"src/erm_dj_intent.erl"),
        filename:join(App,"src/erm_dj_model.erl"),filename:join(App,"src/erm_chat_api.erl"),
        filename:join(App,"test/dj_intent_isolated/erm_dj_intent_transport_tests.erl")],
 R=[compile:file(F,[{d,erm_isolated},warnings_as_errors,return_errors,return_warnings,{outdir,Tmp}])||F<-Files],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,R) of false->io:format("~p~n",[R]),halt(1);true->ok end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_dj_intent_transport_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
