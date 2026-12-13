#!/bin/sh
set -eu
ERM_WX_TEST_APP=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ERM_WX_TEST_TMP=$(mktemp -d)
export ERM_WX_TEST_APP ERM_WX_TEST_TMP
trap 'rm -rf "$ERM_WX_TEST_TMP"' EXIT INT TERM
mkdir "$ERM_WX_TEST_TMP/fixture"
cp "$ERM_WX_TEST_APP/test/wx_cleanup_isolated/wx.erl.fixture" "$ERM_WX_TEST_TMP/fixture/wx.erl"
"${ERL:-erl}" -noshell -eval '
 App=os:getenv("ERM_WX_TEST_APP"), Tmp=os:getenv("ERM_WX_TEST_TMP"),
 Files=[filename:join(App,"src/erm_otp_compat.erl"),
        filename:join(App,"src/erm_app.erl"),
        filename:join(App,"test/wx_cleanup_isolated/erm_wx_cleanup_tests.erl")],
 Options=[warnings_as_errors,return_errors,return_warnings,{outdir,Tmp}],
 Results=[compile:file(F,Options)||F<-Files] ++
   [compile:file(filename:join([Tmp,"fixture","wx.erl"]),
      [warnings_as_errors,return_errors,return_warnings,{outdir,filename:join(Tmp,"fixture")}])],
 case lists:all(fun({ok,_,[]})->true;(_)->false end,Results) of
   true->ok;false->io:format("~p~n",[Results]),halt(1) end,
 true=code:add_patha(Tmp),
 case eunit:test(erm_wx_cleanup_tests,[verbose]) of ok->halt(0);_->halt(1) end.'
