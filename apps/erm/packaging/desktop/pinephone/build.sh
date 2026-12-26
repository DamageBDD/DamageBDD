#!/usr/bin/env bash
# Add a system greeter to the trusted, signed-off phone release without ever
# using a login's mutable ~/.local tree as privileged or pre-login code.
set -euo pipefail
umask 022
die() { echo "ERM PinePhone DM: $*" >&2; exit 1; }
[[ $# == 1 && -f $1 ]] || die 'Usage: build.sh pinephone PATH/erm-phone-aarch64.run'
[[ $EUID != 0 && $(uname -sm) == 'Linux aarch64' ]] || die 'Build unprivileged on Linux aarch64.'
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
erm=$(cd "$kit/../../.." && pwd -P)
output=$PWD
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
pkg=$work/payload
release=$pkg/opt/erm-user
share=$release/share/erm-desktop

# Read the data tail of the self-extractor without invoking the installer.
line=$(LC_ALL=C awk '/^__PHONE_ARCHIVE__$/ { print NR + 1; exit }' "$1")
[[ $line =~ ^[0-9]+$ ]] || die 'Not an ERM phone installer.'
tail -n +"$line" -- "$1" > "$work/session.tar.zst"
digest=$(sha256sum "$work/session.tar.zst" | cut -d' ' -f1)
head -n "$((line - 1))" -- "$1" | grep -Fq "'$digest'" || die 'Installer checksum failure.'
tar --zstd --no-same-owner -C "$work" -xf "$work/session.tar.zst" erm-phone
cd "$work/erm-phone"
[[ -z $(find . ! -type d ! -type f -print -quit) ]] || die 'Invalid release file type.'
sha256sum -c --quiet MANIFEST.sha256
find . -type f ! -path ./MANIFEST.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum |
    cmp - MANIFEST.sha256 || die 'Unexpected release files.'
read -r erts vsn extra < releases/start_erl.data || :
[[ $erts =~ ^[0-9]+([.][0-9]+)*$ && $vsn =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ && -z $extra ]] ||
    die 'Invalid release version.'
header=$(od -An -tx1 -N20 "erts-$erts/bin/beam.smp" | tr -d '[:space:]')
[[ ${header:0:14} == 7f454c46020101 && ${header:36:4} == b700 ]] ||
    die 'Expected an AArch64 release.'
[[ $(erl -boot no_dot_erlang -noshell -eval 'io:format("~s",[hd(string:split(erlang:system_info(version),"."))]),halt().') == "${erts%%.*}" ]] ||
    die 'Build using the same major Erlang version as the phone release.'
mkdir -p "$release/bin" "$share"
mv "erts-$erts" lib releases BUILD sys.config.template "$release/"
# Use a separate unit so a private older installer cannot shadow the new
# renderer or start a second ERM. Leave personal releases untouched.
sed 's/^unit=erm\(-phone\)\?\.service$/unit=erm-pinephone.service/' erm-phone > "$release/erm-phone"
grep -qx 'unit=erm-pinephone.service' "$release/erm-phone" || die 'Unsupported ERM launcher.'
chmod 0755 "$release/erm-phone"
cd "$release"
set -- lib/erm-*/ebin
[[ $# == 1 && -s $1/erm.app && -s $1/erm_pinephone.beam ]] || die 'Missing phone ERM application.'
ebin=$release/$1
priv=${ebin%/ebin}/priv
# The standalone packager may also receive an installer from before the
# touchscreen desktop. Keep the launcher, panel and login helpers in sync.
erlc -o "$ebin" "$erm/src/gtknode4_backend.erl"
erlc -pa "$ebin" -I "$erm/src" -o "$ebin" \
    "$erm/src/"{erm_desktop,erm_display,erm_dm*,erm_log,erm_askpass,erm_virtual_keyboard,gtkgs,gtkgs_motion,gtknode4,gtknode4_port,gtknode4_sup}.erl \
    "$erm/src/"{erm_panel*,erm_launcher*,erm_gtk_session,erm_theme,erm_appmenu,erm_menu*,erm_window_layout}.erl \
    "$erm/src/"{erm_dpms,erm_phone_power,erm_phone_power_ui,erm_dialer,erm_modem}.erl \
    "$erm/../../packaging/pinephone/ui/erm_pinephone.erl"
install -Dm644 "$erm/priv/menu.css" "$priv/menu.css"
install -Dm644 "$erm/../../packaging/pinephone/ui/pinephone.layout.config" "$priv/layouts/pinephone.layout.config"
cp -R "$erm/c_src" "$work/c_src"
cc -std=c11 -O2 -Wall -Wextra "$work/c_src/erm_phone_keys.c" -o "$priv/erm_phone_keys" \
    $(pkg-config --cflags --libs x11)
make -B -C "$work/c_src" -f Makefile.dm TARGET="$priv/erm_greetd_auth" TTY_TARGET="$priv/erm_tty_owner"
make -B -C "$work/c_src/gtknode4" SHUMATE_LIBS= SHUMATE_CFLAGS= PRIV_BIN="$priv/bin" all
(cd "$priv" && sha256sum erm_greetd_auth bin/gtknode4 ../ebin/erm_virtual_keyboard.beam \
    erm_phone_keys ../ebin/erm_phone_power{,_ui}.beam) \
    > "$share/keyboard.sha256"
install -m755 "$priv/erm_tty_owner" bin/erm-tty-owner
install -m755 "$kit/../erm-desktop" "$kit/../erm-login-manager" "$kit/phone-autostart" bin/
# Accept only a clean boot script without user startup hooks.
erl -boot no_dot_erlang -noshell -eval '
    [Dir,Ebin] = init:get_plain_arguments(),
    lists:foreach(fun(M) ->
        {ok,{M,_}} = beam_lib:chunks(filename:join(Ebin,atom_to_list(M) ++ ".beam"),[exports])
    end,[erm_pinephone,erm_cli,erm_cli_server,erm_cli_apps,erm_virtual_keyboard,erm_dm_ui,
         erm_dpms,erm_phone_power,erm_phone_power_ui,erm_dialer,erm_modem,
         erm_launcher,erm_launcher_catalog,erm_launcher_settings,erm_gtk_session,erm_theme,erm_appmenu,erm_menu,erm_menu_exec,
         erm_menu_model,erm_menu_session,erm_menu_view,erm_menu_x11,erm_panel,erm_panel_sup,
         erm_panel_wifi,erm_panel_wifi_ui,erm_panel_wifi_nm,erm_panel_wifi_scan,
         erm_panel_keyboard,erm_panel_view,erm_panel_metrics,erm_panel_x11,erm_panel_x11_wire]),
    {ok,B} = file:read_file(filename:join(Dir,"start_clean.boot")),
    {script,_,Ops} = binary_to_term(B),
    false = lists:member({apply,{c,erlangrc,[]}},Ops),
    [kernel,stdlib] = [A || {apply,{application,F,[A|_]}} <- Ops, F=:=start_boot orelse F=:=start],
    ok = file:write_file(filename:join(Dir,"desktop_clean.boot"),B), halt().' -extra "releases/$vsn" "$ebin"
touch "$share/pinephone"
install -m644 "$kit/../../greetd/config.toml" "$share/greetd.toml"
# One VT only. The optional desktop switch service is deliberately absent.
install -m644 "$kit/greetd-erm.conf" "$share/greetd-erm.conf"
install -Dm644 -t "$pkg/usr/lib/systemd/system" "$kit/system/erm-phone-key-inhibit.service"
install -Dm755 "$kit/erm-phone-boot" "$pkg/usr/bin/erm-phone-boot"
bash "$kit/splash/build.sh" "$pkg"
bash "$kit/seat/build.sh" "$pkg"
install -Dm755 bin/erm-login-manager "$pkg/usr/bin/erm-dm"
for role in greeter session; do
    install -Dm755 "$kit/../erm_$role" "$pkg/usr/lib/erm-$role/bin/erm_$role"
done
for dir in sysusers tmpfiles; do
    head -1 "$kit/../erm-greeter.$dir" > "$work/$dir"
    install -Dm644 "$work/$dir" "$pkg/usr/lib/$dir.d/erm-greeter.conf"
done
install -Dm644 "$share/greetd.toml" "$pkg/etc/greetd/erm.toml"
install -Dm644 "$kit/../../sysconfig/greeter.config" "$pkg/etc/erm/greeter.config"
# Opt both clean greeter and authenticated ERM into the same renderer policy.
for config in "$pkg/etc/erm/greeter.config" sys.config.template; do
    if ! grep -Fq '{virtual_keyboard,' "$config"; then
        sed -i '/^[[:space:]]*{erm, \[$/a\        {virtual_keyboard, true},' "$config"
    fi
    grep -Fq '{virtual_keyboard, true}' "$config" || die 'Unsupported ERM keyboard profile.'
done
install -Dm644 "$kit/session-host.config" "$pkg/etc/erm/session-host.config"
install -Dm644 -t "$pkg/usr/lib/systemd/user" "$kit/../erm-session.target" "$kit/"*.service
find . -type d -exec chmod 0755 {} +
find . -type f -perm /111 -exec chmod 0755 {} +
find . -type f ! -perm /111 -exec chmod 0644 {} +
bin/erm-desktop check-release
cd "$work"
cp "$kit/phone.install" .
sed "s/@VERSION@/${vsn//-/.}/" "$kit/PKGBUILD" > PKGBUILD
PKGDEST="$output" PKGEXT=.pkg.tar.zst makepkg --nodeps --clean
