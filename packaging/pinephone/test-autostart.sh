#!/usr/bin/env bash
# Isolate graphical-login preferences from any real desktop or systemd manager.
set -euo pipefail
[[ $EUID != 0 ]] || { echo 'Run these tests as a regular user.' >&2; exit 64; }
umask 077
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
tmp=$(mktemp -d /tmp/erm-autostart.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
unset DISPLAY WAYLAND_DISPLAY DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR
export HOME="$tmp/phone user" XDG_CONFIG_HOME="$tmp/user settings"
cli=$HOME/.local/bin/erm-phone
base=$HOME/.local/opt/erm-phone
dir=$XDG_CONFIG_HOME/autostart
entry=$dir/erm-phone.desktop
mkdir -p -- "$HOME/.local/bin" "$base/releases/"{one,two}
for release in one two; do
    install -m 700 "$src/session/erm-phone" "$base/releases/$release/erm-phone"
done
ln -s releases/one "$base/current"
ln -s "$base/current/erm-phone" "$cli"
reject() {
    if "$cli" autostart "$@" > "$tmp/error" 2>&1; then
        echo "Unexpected success for autostart $*" >&2
        exit 1
    fi
}

reject
reject enable extra
reject unknown
[[ $("$cli" autostart status) == disabled ]]
[[ $("$cli" autostart disable) == disabled && ! -e $dir ]]
[[ $("$cli" autostart enable) == enabled ]]
[[ -f $entry && ! -L $entry && $(stat -c %a "$entry") == 600 ]]
grep -Fxq "Exec=\"$cli\" open home" "$entry"
if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$entry"; fi
inode=$(stat -c %i "$entry")
ln -sfnT releases/two "$base/current"
[[ $("$cli" autostart status) == enabled ]]
[[ $("$cli" autostart enable) == enabled && $(stat -c %i "$entry") == "$inode" ]]
[[ ! -e $XDG_CONFIG_HOME/systemd ]]
echo 'ok - ERM Home opt-in works without a display and survives release switches'

echo 'Hidden=true' >> "$entry"
reject enable
reject disable
grep -Fxq 'Hidden=true' "$entry"
echo 'Another launcher' > "$entry"
reject enable
reject disable
grep -Fxq 'Another launcher' "$entry"
mv "$entry" "$tmp/unrelated"
ln -s "$tmp/unrelated" "$entry"
reject enable
reject disable
[[ -L $entry ]]
grep -Fxq 'Another launcher' "$tmp/unrelated"
rm "$tmp/unrelated"
reject enable
reject disable
[[ -L $entry ]]
rm "$entry"
rmdir "$dir"
ln -s "$tmp" "$dir"
reject enable
[[ ! -e $tmp/erm-phone.desktop ]]
echo 'ok - edited entries, unrelated files and symlinks are preserved'

export XDG_CONFIG_HOME=relative
reject enable
unset XDG_CONFIG_HOME
[[ $("$cli" autostart enable) == enabled ]]
[[ -f $HOME/.config/autostart/erm-phone.desktop ]]
[[ $("$cli" autostart disable) == disabled ]]
[[ ! -e $HOME/.config/autostart/erm-phone.desktop ]]
[[ $("$cli" autostart disable) == disabled ]]
echo 'ok - default XDG location and repeated opt-out'
