#!/bin/sh
# Pure Erlang controller/Markdown regressions; native GTK and real HTTP
# suites live in ../chat_native/run.sh and ../chat_api/run.sh respectively.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app=$(CDPATH= cd -- "$here/../.." && pwd)
cd "$app/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
runtime="$tmp/erm-0.1.0"
mkdir -p "$runtime/ebin" "$runtime/priv/chat"
cp "$app/priv/chat/chat.css" "$runtime/priv/chat/chat.css"
cp "$here/erm_chat_test_api.erl.fixture" "$tmp/erm_chat_test_api.erl"
cp "$here/erm_chat_test_backend.erl.fixture" "$tmp/erm_chat_test_backend.erl"
cat > "$runtime/ebin/erm.app" <<'APP'
{application, erm, [{vsn,"0.1.0"}, {modules,[]}, {applications,[kernel,stdlib]}]}.
APP
erlc -Werror -I "$app/include" -o "$runtime/ebin" "$app/src/gtknode4_backend.erl"
erlc -Werror -pa "$runtime/ebin" -I "$app/include" -o "$runtime/ebin" \
    "$app/src/erm_log.erl" "$app/src/gtknode4.erl" "$app/src/gtknode4_fake.erl" \
    "$app/src/gtknode4_sup.erl" "$app/src/gtkgs.erl" "$app/src/gtkgs_motion.erl" \
    "$app/src/erm_chat.erl" "$app/src/erm_chat_api.erl" "$app/src/erm_chat_markdown.erl" \
    "$tmp/erm_chat_test_api.erl" "$tmp/erm_chat_test_backend.erl" \
    "$here/erm_chat_ui_tests.erl" "$here/erm_chat_markdown_tests.erl"
erl +S 2:2 -noshell -pa "$runtime/ebin" -eval '
case eunit:test([erm_chat_ui_tests, erm_chat_markdown_tests], [verbose]) of
    ok -> halt(0); _ -> halt(1)
end.'
