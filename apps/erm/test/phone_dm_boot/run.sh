#!/usr/bin/env bash
# Exercise the real next-boot transaction exclusively against an offline root.
set -euo pipefail
umask 022
desktop=$(cd "$(dirname "$0")/../../packaging/desktop" && pwd -P)
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
release=$root/opt/erm-user
share=$release/share/erm-desktop
priv=$release/lib/erm-1/priv
units=$root/usr/lib/systemd/system
alias_path=$root/etc/systemd/system/display-manager.service
mkdir -p "$priv/bin" "$priv/../ebin" "$share" "$release/bin" "$units" "$root"/etc/{pam.d,greetd,erm,systemd/system}
install -m755 "$desktop/erm-desktop" "$release/bin/"
# Match the package modes even when Git created the sources with umask 077.
# cp can retain 0600 regardless of the fixture's umask.
install -m644 "$desktop/../greetd/config.toml" "$share/greetd.toml"
install -m644 "$share/greetd.toml" "$root/etc/greetd/erm.toml"
install -m644 -t "$root/etc/erm" "$desktop/../sysconfig/greeter.config" "$desktop/pinephone/session-host.config"
touch "$share/pinephone"
echo fixture > "$root/etc/pam.d/greetd"
install -m644 "$desktop/pinephone/greetd-erm.conf" "$share/greetd-erm.conf"
install -m644 -t "$units" "$desktop/pinephone/system/erm-phone-key-inhibit.service"
install -Dm644 -t "$root/usr/lib/systemd/user" "$desktop/erm-session.target" "$desktop/pinephone/"*.service
mkdir -p "$release"/{releases/1,erts-1/bin}
echo '1 1' > "$release/releases/start_erl.data"
touch "$release/releases/1/desktop_clean.boot"
for name in "$release"/erts-1/bin/{beam.smp,erlexec,run_erl,to_erl} \
    "$release"/bin/{erm-tty-owner,phone-autostart,erm-phone-console,erm-phone-cover} \
    "$release/erm-phone" "$root/usr/bin/"{greetd,systemd-inhibit} "$priv"/{erm_greetd_auth,erm_tty_owner,erm_phone_keys,bin/gtknode4} \
    "$root/usr/lib/erm-greeter/bin/erm_greeter" "$root/usr/lib/erm-session/bin/erm_session"; do
    install -Dm755 /bin/false "$name"
done
for dm in sddm greetd; do
    printf '[Service]\nExecStart=/usr/bin/%s\n[Install]\nAlias=display-manager.service\n' "$dm" > "$units/$dm.service"
done
for target in multi-user graphical; do
    printf '[Unit]\nDescription=fixture\n' > "$units/$target.target"
done
ln -s /usr/lib/systemd/system/sddm.service "$alias_path"
ln -s /usr/lib/systemd/system/multi-user.target "$root/etc/systemd/system/default.target"
dm() { "$desktop/erm-login-manager" --root "$root" "$@"; }
for module in erm_pinephone erm_launcher erm_launcher_catalog erm_launcher_settings erm_panel erm_panel_metrics erm_phone_power erm_phone_power_ui erm_dpms; do
    echo fixture > "$priv/../ebin/$module.beam"
done
if dm enable --yes >/dev/null 2>&1; then echo 'Missing keyboard accepted' >&2; exit 1; fi
[[ $(readlink "$alias_path") == /usr/lib/systemd/system/sddm.service ]]
echo fixture > "$priv/../ebin/erm_virtual_keyboard.beam"
(cd "$priv" && sha256sum erm_greetd_auth bin/gtknode4 ../ebin/erm_virtual_keyboard.beam \
    erm_phone_keys ../ebin/erm_phone_power{,_ui}.beam) > "$share/keyboard.sha256"
cp "$priv/erm_greetd_auth" "$root/clean-helper"
echo stale >> "$priv/erm_greetd_auth"
if dm enable --yes >/dev/null 2>&1; then echo 'Mismatched greeter accepted' >&2; exit 1; fi
[[ $(readlink "$alias_path") == /usr/lib/systemd/system/sddm.service ]]
cp "$root/clean-helper" "$priv/erm_greetd_auth"
panel=$root/usr/lib/systemd/user/erm-pinephone-panel.service
mv "$panel" "$root/disabled"
if dm enable --yes >/dev/null 2>&1; then echo 'Missing phone panel accepted' >&2; exit 1; fi
[[ $(readlink "$alias_path") == /usr/lib/systemd/system/sddm.service ]]
mv "$root/disabled" "$panel"
mv "$units/erm-phone-key-inhibit.service" "$root/disabled"
if dm enable --yes >/dev/null 2>&1; then echo 'Missing logind inhibitor accepted' >&2; exit 1; fi
mv "$root/disabled" "$units/erm-phone-key-inhibit.service"
chmod -x "$priv/erm_phone_keys"
if dm enable --yes >/dev/null 2>&1; then echo 'Missing key helper accepted' >&2; exit 1; fi
chmod +x "$priv/erm_phone_keys"
for helper in "$release"/bin/erm-phone-{console,cover}; do
    chmod -x "$helper"
    if dm check >/dev/null 2>&1; then echo "Missing handoff helper accepted" >&2; exit 1; fi
    chmod +x "$helper"
done
dm check
chmod 600 "$share/greetd-erm.conf"
if dm enable --yes >/dev/null 2>&1; then echo 'Private greetd override accepted' >&2; exit 1; fi
[[ $(readlink "$alias_path") == /usr/lib/systemd/system/sddm.service ]]
chmod 644 "$share/greetd-erm.conf"
dm enable --yes
dm enable --yes
dm status | grep -F 'ERM login selected for next boot: yes'
grep -qx 'ExecStart=/usr/bin/greetd --config /etc/greetd/erm.toml' "$root/etc/systemd/system/greetd.service.d/erm.conf"
grep -qx 'Wants=erm-phone-key-inhibit.service' "$root/etc/systemd/system/greetd.service.d/erm.conf"
override=$root/etc/systemd/system/greetd.service.d/erm.conf
grep -Fxq 'Conflicts=getty@tty1.service' "$override"
grep -Fxq 'StandardOutput=journal' "$override"
grep -Fxq 'StandardError=journal' "$override"
grep -Fxq 'ExecStartPre=-/opt/erm-user/bin/erm-phone-console prepare' "$override"
grep -Fxq 'ExecStopPost=-/opt/erm-user/bin/erm-phone-console restore' "$override"
grep -Fq -- '--what=handle-power-key' "$units/erm-phone-key-inhibit.service"
dm status | grep -Fx 'ERM Xorg mode for next boot: separate'
cp "$override" "$root/before-shared"
refuse_shared() {
    if dm enable --shared-xorg --yes >"$root/rejected" 2>&1; then
        echo 'Invalid shared seat accepted' >&2
        exit 1
    fi
    cmp "$override" "$root/before-shared"
}
refuse_shared
seat=$desktop/pinephone/seat
install -Dm755 /bin/false "$root/usr/lib/Xorg"
for name in seat display; do install -Dm755 /bin/false "$release/bin/erm-phone-$name"; done
install -Dm644 -t "$share/seat" "$seat"/{greetd.toml,greetd-erm.conf,pam_env.conf}
install -Dm644 -t "$units" "$desktop/pinephone/system/erm-phone-seat.service"
install -Dm644 "$seat/erm-seat.sysusers" "$root/usr/lib/sysusers.d/erm-seat.conf"
for role in greeter user; do
    install -Dm644 "$seat/erm-phone-$role.pam" "$root/usr/lib/pam.d/erm-phone-$role"
done
(cd "$root" && sha256sum opt/erm-user/bin/erm-phone-{seat,display} \
    opt/erm-user/share/erm-desktop/seat/{greetd.toml,greetd-erm.conf,pam_env.conf} \
    usr/lib/{pam.d/erm-phone-{greeter,user},sysusers.d/erm-seat.conf,systemd/system/erm-phone-seat.service}) \
    > "$share/seat/seat.sha256"
touch "$root/etc/pam.d/erm-phone-user"
refuse_shared
rm "$root/etc/pam.d/erm-phone-user"
mv "$release/bin/erm-phone-display" "$root/disabled"
refuse_shared
mv "$root/disabled" "$release/bin/erm-phone-display"
dm check --shared-xorg
cmp "$override" "$root/before-shared"
dm enable --shared-xorg --yes
dm enable --yes
dm status | grep -Fx 'ERM Xorg mode for next boot: shared'
grep -Fxq 'StandardInput=null' "$override"
grep -Fxq 'ExecStart=/usr/bin/greetd --config /opt/erm-user/share/erm-desktop/seat/greetd.toml' "$override"
grep -Fxq 'vt = "none"' "$share/seat/greetd.toml"
grep -Fxq 'TTYPath=/dev/tty1' "$units/erm-phone-seat.service"
dm enable --separate-xorg --yes
cmp "$override" "$root/before-shared"
dm enable --shared-xorg --yes
echo 'ok - shared Xorg integrity, selection, persistence and separate-server recovery'
dm restore --yes
[[ $(readlink "$alias_path") == /usr/lib/systemd/system/sddm.service ]]
[[ $(systemctl --root "$root" get-default) == multi-user.target ]]
[[ ! -e $root/etc/systemd/system/greetd.service.d/erm.conf ]]
# No package upgrade should reselect ERM after an explicit restore.
. "$desktop/pinephone/phone.install"
[[ $(declare -f post_upgrade) != *'enable --yes'* ]]
# Exercise release flag propagation without running a display or PAM.
cat > "$release/erts-1/bin/erlexec" <<'CHECK'
#!/bin/sh
test "$ERM_LAYOUT_PROFILE:${ERM_VIRTUAL_KEYBOARD:-auto}:$GDK_BACKEND:$GDK_SCALE" = pinephone:auto:x11:2
CHECK
(unset ERM_VIRTUAL_KEYBOARD; "$release/bin/erm-desktop" check)
# Exercise the first-boot handoff against a private /run and a fake broker.
mkdir -m 700 "$root/runtime" "$root/splash"
sed -i -e 's|/run/erm-phone-splash/consumed|"$TEST_ROOT/splash/consumed"|' \
       -e 's|/dev/tty1|"$TEST_ROOT/tty1"|g' \
       -e 's|/usr/bin/systemd-cat|"$TEST_ROOT/systemd-cat"|g' \
       -e 's|-S /run/systemd/journal/stdout|-f /run/systemd/journal/stdout|' \
       -e 's|/run/systemd/journal/stdout|"$TEST_ROOT/journal-ready"|g' \
       "$release/bin/erm-desktop"
cat > "$release/bin/erm-tty-owner" <<'CHECK'
#!/bin/sh
set -eu
test "${ERM_PHONE_HANDOFF:-no}" = "$HANDOFF"
case "$* " in
    *" main greeter "*)
        test "$DISPLAY" = :0
        test "${#ERM_PHONE_X11_ID}" = 8
        test "$XAUTHORITY" = "$XDG_RUNTIME_DIR/erm-greeter-x11-$ERM_PHONE_X11_ID/Xauthority" ;;
    *) test -z "${ERM_PHONE_X11_ID:-}" ;;
esac
CHECK
export TEST_ROOT=$root XDG_RUNTIME_DIR=$root/runtime ERM_DM_XORG_EXECUTABLE=/bin/false ERM_PHONE_HANDOFF=1
HANDOFF=1 "$release/bin/erm-desktop" greeter
HANDOFF=no "$release/bin/erm-desktop" session
HANDOFF=no "$release/bin/erm-desktop" greeter
echo 'PinePhone keyboard preflight, next-boot selection and restore passed.'

# Emulate greetd with a real controlling PTY. Only the private copy treats
# that PTY as tty1. No terminal or journal on the host is modified.
cat > "$root/systemd-cat" <<'CHECK'
#!/bin/sh
set -eu
test "$1" = "--identifier=erm-phone-$ROLE"
test "$2" = --level-prefix=no
test "$3" = --
shift 3
exec "$@" >>"$TEST_ROOT/$ROLE.journal" 2>&1
CHECK
chmod 755 "$root/systemd-cat"
cat >> "$release/bin/erm-tty-owner" <<'CHECK'
test -t 0
test -t 0 </dev/tty
test "$1" = --host
echo "$ROLE stdout"
echo "$ROLE stderr" >&2
CHECK
export LAUNCHER=$release/bin/erm-desktop HANDOFF=no
run_pty() {
    export ROLE=$1
    SHELL=/bin/sh script -qec 'exec "$LAUNCHER" "$ROLE"' /dev/null </dev/null > "$root/visible"
}
ln -s /proc/self/fd/0 "$root/tty1"
touch "$root/journal-ready"
cat > "$release/bin/erm-phone-console" <<'CHECK'
#!/bin/sh
test "$1" = draw && test -t 0 && printf 'artwork'
CHECK
printf 'artwork' > "$root/quiet"
rmdir "$root/splash/consumed"
for role in greeter session greeter; do
    rm -f "$root/$role.journal"
    if [[ ! -d $root/splash/consumed ]]; then HANDOFF=1; else HANDOFF=no; fi
    run_pty "$role"
    cmp "$root/quiet" "$root/visible"
    printf '%s stdout\n%s stderr\n' "$role" "$role" | cmp - "$root/$role.journal"
done
rm "$root/journal-ready"
run_pty session
cmp "$root/quiet" "$root/visible"
printf 'session stdout\nsession stderr\n' | cmp - "$root/runtime"/erm-dm/session.*/host.log
[[ $(stat -c %a "$root/runtime"/erm-dm/session.*/host.log) == 600 ]]
# Even a failed console renderer cannot prevent the next session.
touch "$root/journal-ready"
rm -f "$root/session.journal"
cp /bin/false "$release/bin/erm-phone-console"
run_pty session
[[ ! -s $root/visible ]]
printf 'session stdout\nsession stderr\n' | cmp - "$root/session.journal"
cp /bin/echo "$release/bin/erm-phone-console"
# A PTY other than the selected VT must keep normal diagnostics and cursor.
rm "$root/tty1"
touch "$root/tty1" "$root/journal-ready"
run_pty session
printf 'session stdout\r\nsession stderr\r\n' | cmp - "$root/visible"
echo 'ok - quiet greeter, login and logout, controlling terminal, journal fallback and unrelated PTY'
