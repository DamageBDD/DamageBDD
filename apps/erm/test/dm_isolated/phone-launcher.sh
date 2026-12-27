#!/bin/sh
# Run a fake release with no terminal owner or Xorg. Only a marked release
# and the PAM opt-in together may select the seat helper.
set -eu
root=$2
mkdir -p "$root/bin" "$root/share/erm-desktop" "$root/releases/v" "$root/erts-t/bin" "$root/runtime"
cp "$1" "$root/bin/erm-desktop"
printf 't v\n' >"$root/releases/start_erl.data"
touch "$root/releases/v/desktop_clean.boot" "$root/erts-t/bin/beam.smp"
cat >"$root/bin/erm-phone-display" <<'EOF'
#!/bin/sh
set -eu
[ "$1" = "$EXPECTED_ROLE" ] && [ "$2" = -- ] && [ "$3" = "$BINDIR/erlexec" ] || exit 1
[ "$PWD" = "$HOME" ] && [ "$ERM_DM_DESKTOP_HOME" = "$ROOTDIR" ] || exit 1
case "$HOME" in "$XDG_RUNTIME_DIR/erm-dm/$1."????????) ;; *) exit 1 ;; esac
[ "$(stat -c %a "$HOME")" = 700 ]
[ "$ERM_PHONE_SHARED_X" = 1 ]
[ -z "${ERM_PHONE_HANDOFF:-}${ERM_PHONE_X11_ID:-}${DISPLAY:-}${XAUTHORITY:-}${ERM_DM_TTY_SOCKET:-}" ]
shift 2
export DISPLAY=:0 XAUTHORITY="$HOME/Xauthority"
exec "$@"
EOF
cat >"$root/erts-t/bin/erlexec" <<'EOF'
#!/bin/sh
set -eu
[ "$ERM_LAYOUT_PROFILE" = pinephone ]
[ "${ERM_VIRTUAL_KEYBOARD:-auto}" = "$EXPECTED_KEYBOARD" ]
[ "$DISPLAY" = :0 ] && [ "$XAUTHORITY" = "$HOME/Xauthority" ] || exit 1
case "$*" in *" -run erm_desktop main $EXPECTED_ROLE") ;; *) exit 1 ;; esac
EOF
chmod +x "$root/bin/"* "$root/erts-t/bin/"*
export HOME=$root XDG_RUNTIME_DIR=$root/runtime ERM_PHONE_SHARED_X=1
export DISPLAY=:99 XAUTHORITY=stale ERM_DM_TTY_SOCKET=stale ERM_PHONE_HANDOFF=1 ERM_PHONE_X11_ID=stale
expect_missing() {
    status=0
    "$root/bin/erm-desktop" greeter 2>"$root/error" || status=$?
    [ "$status" = 66 ] && grep -q "$1" "$root/error"
}
expect_missing 'terminal owner'
touch "$root/share/erm-desktop/pinephone"
ERM_PHONE_SHARED_X=0 expect_missing 'terminal owner'
unset ERM_VIRTUAL_KEYBOARD
EXPECTED_ROLE=greeter EXPECTED_KEYBOARD=auto "$root/bin/erm-desktop" greeter </dev/null
for flag in 0 1; do
    for role in greeter session; do
        ERM_VIRTUAL_KEYBOARD=$flag EXPECTED_ROLE=$role EXPECTED_KEYBOARD=$flag \
            "$root/bin/erm-desktop" "$role" </dev/null
    done
done
EXPECTED_ROLE=session EXPECTED_KEYBOARD=auto "$root/bin/erm-desktop" session </dev/null
rm "$root/bin/erm-phone-display"
expect_missing 'phone display helper'
echo 'ok - terminal-free launch requires both the phone release and seat opt-in'
