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
cp "$desktop/../greetd/config.toml" "$root/etc/greetd/erm.toml"
cp "$root/etc/greetd/erm.toml" "$share/greetd.toml"
cp "$desktop/../sysconfig/greeter.config" "$desktop/pinephone/session-host.config" "$root/etc/erm/"
touch "$share/pinephone"
echo fixture > "$root/etc/pam.d/greetd"
sed '/^Wants=erm-greetd-switch.service$/d' "$desktop/greetd-erm.conf" > "$share/greetd-erm.conf"
install -Dm644 -t "$root/usr/lib/systemd/user" "$desktop/erm-session.target" "$desktop/pinephone/"*.service
mkdir -p "$release"/{releases/1,erts-1/bin}
echo '1 1' > "$release/releases/start_erl.data"
touch "$release/releases/1/desktop_clean.boot"
for name in "$release"/erts-1/bin/{beam.smp,erlexec,run_erl,to_erl} "$release"/bin/{erm-tty-owner,phone-autostart} \
    "$release/erm-phone" "$root/usr/bin/greetd" "$priv"/{erm_greetd_auth,erm_tty_owner,bin/gtknode4} \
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
for module in erm_pinephone erm_launcher erm_panel erm_panel_metrics; do
    echo fixture > "$priv/../ebin/$module.beam"
done
if dm enable --yes >/dev/null 2>&1; then echo 'Missing keyboard accepted' >&2; exit 1; fi
[[ $(readlink "$alias_path") == /usr/lib/systemd/system/sddm.service ]]
echo fixture > "$priv/../ebin/erm_virtual_keyboard.beam"
(cd "$priv" && sha256sum erm_greetd_auth bin/gtknode4 ../ebin/erm_virtual_keyboard.beam) > "$share/keyboard.sha256"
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
dm check
dm enable --yes
dm enable --yes
dm status | grep -F 'ERM login selected for next boot: yes'
grep -qx 'ExecStart=/usr/bin/greetd --config /etc/greetd/erm.toml' "$root/etc/systemd/system/greetd.service.d/erm.conf"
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
test "$ERM_LAYOUT_PROFILE:$ERM_VIRTUAL_KEYBOARD:$GDK_BACKEND:$GDK_SCALE" = pinephone:1:x11:2
CHECK
"$release/bin/erm-desktop" check
echo 'PinePhone keyboard preflight, next-boot selection and restore passed.'
