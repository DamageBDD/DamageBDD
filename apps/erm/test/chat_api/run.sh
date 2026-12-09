#!/bin/sh
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH= cd -- "$here/../.." && pwd)
repo=$(CDPATH= cd -- "$app/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
mkdir "$tmp/ebin"
erlc -Werror -o "$tmp/ebin" "$app/src/erm_chat_api.erl" "$app/test/erm_chat_api_tests.erl"
export ERM_CHAT_API_TEST_EBIN="$tmp/ebin"
export ERM_CHAT_API_TEST_REPO="$repo"
erl +S 2:2 -noshell -pa "$tmp/ebin" -eval '
Repo = os:getenv("ERM_CHAT_API_TEST_REPO"),
Paths = case os:getenv("ERM_CHAT_TEST_DEP_PATH") of
  false -> [];
  Value -> string:lexemes(Value, ":")
end,
Default = [filename:join([Repo, "_build", Profile, "lib", App, "ebin"])
           || Profile <- ["default", "erm"], App <- ["gun", "cowlib", "jsx"]],
code:add_paths(Paths ++ [P || P <- Default, filelib:is_dir(P)]),
Missing = [M || M <- [gun, cow_http, jsx], code:which(M) =:= non_existing],
case Missing of
  [] -> case eunit:test(erm_chat_api_tests, [verbose]) of ok -> halt(0); _ -> halt(1) end;
  _ -> io:format(standard_error, "Missing test dependencies: ~p. Fetch Rebar dependencies or set ERM_CHAT_TEST_DEP_PATH.~n", [Missing]), halt(77)
end.'
