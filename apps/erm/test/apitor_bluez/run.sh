#!/bin/sh
# Standalone Linux test. BlueZ, polkit and systemd all run as private mocks.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/apitor-test.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
export HOME="$tmp"
unset DBUS_SESSION_BUS_ADDRESS DBUS_STARTER_ADDRESS DBUS_STARTER_BUS_TYPE
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$tmp/no-system-bus"
# shellcheck disable=SC2046
"${CC:-cc}" -std=c11 -Wall -Wextra -Werror -DERM_APITOR_TEST \
    "$here/../../c_src/apitor/erm_apitor.c" $(pkg-config --cflags --libs gio-2.0) \
    -o "$tmp/test-helper"
case "${ERM_APITOR_TEST_BUS:-unix}" in
    unix) listen='unix:tmpdir=/tmp'; auth=EXTERNAL ;;
    # Optional alternative for sandboxes without AF_UNIX. Authenticate as the
    # test account, bind loopback only and let dbus-daemon choose a free port.
    tcp) listen='tcp:host=127.0.0.1,port=0,family=ipv4'; auth=DBUS_COOKIE_SHA1 ;;
    *) echo 'Set ERM_APITOR_TEST_BUS to unix or tcp' >&2; exit 2 ;;
esac
# No activation directories. The fixtures own all three service names.
cat > "$tmp/session.conf" <<EOF_DBUS
<busconfig>
  <type>session</type><listen>$listen</listen><auth>$auth</auth>
  <policy context="default">
    <allow user="*"/><allow own="*"/><allow send_destination="*"/><allow receive_sender="*"/>
  </policy>
</busconfig>
EOF_DBUS
dbus-run-session --config-file="$tmp/session.conf" -- \
    "${PYTHON:-/usr/bin/python3}" -I "$here/mock_bluez.py" "$tmp/test-helper" "$@"
