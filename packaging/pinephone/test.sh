#!/usr/bin/env bash
# Exercise the package scripts and OTP checks without an ARM VM or display.
set -euo pipefail
umask 077
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
kit="$src/session"
[[ $EUID != 0 ]] || { echo 'Run these checks as a regular user.' >&2; exit 64; }
# Use the private directory pattern accepted by run-node smoke.
w=$(mktemp -d /tmp/pp.XXXXXXXX)
trap 'rm -rf -- "$w"' EXIT
pass() { echo "ok - $*"; }
reject() {
    if "$@" > "$w/reject" 2>&1; then echo "Unexpected success $*" >&2; exit 1; fi
}
for script in "$src"/*.sh "$kit"/*.sh "$kit/erm-phone" "$src/node/run-node" "$src/node/PKGBUILD"; do bash -n "$script"; done
pass 'shell syntax'
bash "$src/test-strip.sh"
bash "$src/test-autostart.sh"
bash "$src/test-desktop.sh"
if [[ -n ${1:-} ]]; then
    (cd "$1" && git apply --check "$src/phone.patch" "$src/bridge/bridge.patch")
    pass 'phone overlay applies to source'
fi
if [[ $(uname -m) != aarch64 ]]; then
    (cd "$src" && reject bash "$src/build.sh" build)
    grep -q 'AArch64 Linux' "$w/reject"
    pass 'wrong build architecture rejected'
fi
export HOME="$w/phone user" XDG_STATE_HOME="$w/state" XDG_CONFIG_HOME="$w/config" \
    XDG_RUNTIME_DIR="$w/rt" XDG_DATA_HOME="$w/data" XDG_CACHE_HOME="$w/cache"
mkdir -p "$w/bin" "$HOME" "$XDG_RUNTIME_DIR"
cd "$w"
f=$w/erm-phone
mkdir -p "$f"/{releases/0.1.0,erts-17/bin,lib/erm-1/priv}
cp "$kit"/{install.sh,erm-phone,erm-phone.service,erm-phone.desktop,sys.config.template} "$f/"
chmod u+x "$f"/{install.sh,erm-phone}
printf '17 0.1.0' > "$f/releases/start_erl.data"
touch "$f/releases/0.1.0"/{start,start_clean}.boot "$f/erm.png"
echo fixture1 > "$f/BUILD"
bash "$src/node/test_setup.sh"
pass 'owner setup and boot checks'
escript "$src/verify_sources.escript"
pass 'default profile, UI and feature integration'
mkdir "$w/smoke"
escript "$src/verify_sources.escript" smoke "$src/config/sys.config" "$w/quoted \"node\"" "$w/smoke"
reject escript "$src/verify_sources.escript" smoke "$src/config/sys.config" "$f" "$w/smoke"
pass 'isolated smoke configuration refuses to overwrite state'
cat > "$f/erts-17/bin/erlexec" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$@" > "$TEST_LOG"
printf '%s\n' "$HOME" >> "$TEST_LOG"
# Bash can set its own SHELL without exporting it to the native exec-port.
printf 'SHELL=%s\n' "$(printenv SHELL || :)" >> "$TEST_LOG"
[[ -z ${ERL_FLAGS:-} && -z ${DAMAGE_SECRET_KEY:-} ]]
exit "${TEST_DOCTOR_RESULT:-0}"
SH
chmod 700 "$f/erts-17/bin/erlexec"
mkdir -p "$f/lib/erm-1/priv/bin"
for file in "$f"/erts-17/bin/{beam.smp,epmd} "$f"/lib/erm-1/priv/{bin/gtknode4,erm_dpms_nif.so}; do echo fixture > "$file"; done
export TEST_LOG="$w/invocation" TEST_UNITS="$w/units"
mkdir "$w/node"
cp -R "$src/node/run-node" "$f/erts-17" "$f/releases" "$w/node/"
clean_env=(env -i PATH=/usr/bin:/bin LANG=C.UTF-8 TEST_LOG="$TEST_LOG")
for shell in '' 'SHELL=' 'SHELL=/usr/bin/nologin'; do
    "${clean_env[@]}" ${shell:+"$shell"} HOME="$w/state" "$w/node/run-node" smoke "$w"
    grep -Fxq 'SHELL=/bin/bash' "$TEST_LOG"
    grep -Fq '[true,true,false]' "$TEST_LOG"
done
pass 'node exports a command shell with a clean environment or a non-login account'
mkdir -p "$f/lib/erm-1/ebin"
for mod in erm_phone_session erm_phone_bridge; do
    echo fixture > "$f/lib/erm-1/ebin/$mod.beam"
done
reject bash "$kit/package.sh" "$f" "$w/missing-dashboard.run"
grep -q 'erm_phone_dashboard' "$w/reject"
[[ ! -e $w/missing-dashboard.run ]]
echo fixture > "$f/lib/erm-1/ebin/erm_phone_dashboard.beam"
pass 'installer refuses a release without the native dashboard'
bash "$kit/package.sh" "$f" "$w/test.run"
if [[ $(uname -m) != aarch64 ]]; then
    reject bash "$w/test.run"
    grep -q '64-bit PinePhone' "$w/reject"
    pass 'installer rejects wrong architecture'
fi
printf '#!/bin/sh\necho Linux aarch64\n' > "$w/bin/uname"
printf '#!/bin/sh\necho "fixture link check"\n' > "$w/bin/ldd"
cat > "$w/bin/systemctl" <<'SH'
#!/bin/sh
echo "$*" >> "$TEST_UNITS"
case "$*" in
    '--user is-active --quiet erm.service erm-phone.service') exit "${TEST_ACTIVE:-3}" ;;
    '--user --no-reload enable erm.service')
        dir="$XDG_CONFIG_HOME/systemd/user"
        mkdir -p "$dir/graphical-session.target.wants"
        ln -sfn "$dir/erm.service" "$dir/graphical-session.target.wants/erm.service" ;;
    '--user daemon-reload'|'--user --no-pager status erm.service'|'--user stop erm.service') exit 0 ;;
    *) exit 99 ;;
esac
SH
chmod 700 "$w/bin/"*
export PATH="$w/bin:$PATH"
units=$XDG_CONFIG_HOME/systemd/user
wants=$units/graphical-session.target.wants
mkdir -p "$units" "$w/vendor"
export SYSTEMD_UNIT_PATH="$units:$w/vendor"
cp test.run bad.run
printf 'corruption' >> bad.run
reject bash bad.run
grep -q 'Archive verification failed' "$w/reject"
[[ ! -e $HOME/.local/bin/erm-phone ]]
pass 'modified payload refused before installation'
cli=$HOME/.local/bin/erm-phone
mkdir -p "$HOME/.local/bin"
echo 'owned by another package' > "$cli"
reject bash test.run
grep -q 'owned by another package' "$cli"
rm -- "$cli"
pass 'unrelated binary preserved'
for name in erm.service erm-phone.service; do
    echo 'another runtime' > "$units/$name"
    reject bash test.run
    grep -qx 'another runtime' "$units/$name"
    rm "$units/$name"
    ln -s /dev/null "$units/$name"
    reject bash test.run
    [[ $(readlink "$units/$name") == /dev/null ]]
    rm "$units/$name"
done
if command -v systemd-analyze >/dev/null; then
    echo 'desktop runtime' > "$w/vendor/erm.service"
    reject bash test.run
    grep -Fq 'Will not shadow' "$w/reject"
    rm "$w/vendor/erm.service"
fi
pass 'unrelated ERM services and masks preserved'
base=$HOME/.local/opt/erm-phone
export TEST_DOCTOR_RESULT=3
reject bash test.run
[[ ! -e $base/current && ! -e $cli ]]
unset TEST_DOCTOR_RESULT
pass 'failed doctor cannot activate release'
bash test.run
[[ -x $cli && $("$cli" version) == fixture1 ]]
[[ -f $units/erm.service && ! -L $units/erm.service ]]
[[ $(readlink "$units/erm-phone.service") == erm.service && $units/erm-phone.service -ef $units/erm.service ]]
[[ $wants/erm.service -ef $units/erm.service ]]
grep -Fxq 'ExecStart=%h/.local/bin/erm-phone foreground' "$units/erm.service"
"$cli" status
"$cli" stop
grep -Fq "$cli" "$XDG_DATA_HOME/applications/erm-phone.desktop"
if command -v desktop-file-validate >/dev/null; then desktop-file-validate "$XDG_DATA_HOME/applications/erm-phone.desktop"; fi
pass 'installation under home with spaces and desktop entry'
first=$(readlink "$base/current")
bash test.run
[[ $(readlink "$base/current") == "$first" && ! -e $base/previous ]]
pass 'idempotent install'
SHELL= ERL_FLAGS=bad DAMAGE_SECRET_KEY=fixture "$cli" foreground
grep -Fxq 'SHELL=/bin/bash' "$TEST_LOG"
cfg=$XDG_RUNTIME_DIR/erm-phone/sys.config
[[ $(stat -c %a "$cfg") == 600 && $(stat -c %a "$(dirname "$cfg")") == 700 ]]
if grep -Eq '@[A-Z_]+@' "$cfg"; then exit 1; fi
grep -Fq "gtknode4_${UID}@127.0.0.1" "$cfg"
grep -Fq "$XDG_STATE_HOME/erm-phone/runtime/models" "$cfg"
grep -Fq "erm_phone_${UID}@127.0.0.1" "$TEST_LOG"
grep -Fq "$XDG_RUNTIME_DIR/erm-phone/otp" "$TEST_LOG"
grep -Fq '{http_enabled, false}' "$cfg"
grep -Fxq -- '--user --no-reload enable erm.service' "$TEST_UNITS"
if grep -Ev '^--user ' "$TEST_UNITS" || grep -Eq 'damage|ecai' "$TEST_UNITS"; then exit 1; fi
if grep -Eq '(node_admins|phone_owner|erm_bridge|\{damage,|\{ecai,)' "$cfg"; then exit 1; fi
pass 'foreground uses private paths and loopback identity'
cookie=$XDG_RUNTIME_DIR/erm-phone/otp/.erlang.cookie
[[ $(stat -c %a "$cookie") == 400 && $(stat -c %s "$cookie") == 64 && ! -e $HOME/.erlang.cookie ]]
if grep -Fq -f "$cookie" "$TEST_LOG"; then exit 1; fi
pass 'dedicated OTP cookie stays out of launch arguments'
"${clean_env[@]}" HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" PHONE_BUILD_TEST=1 "$cli" smoke
grep -Fxq 'SHELL=/bin/bash' "$TEST_LOG"
grep -Fq '[false,false,true]' "$TEST_LOG"
reject "$cli" init </dev/null
reject env -u DISPLAY -u WAYLAND_DISPLAY "$cli" open home
grep -q 'graphical session' "$w/reject"
pass 'ERM-only smoke and terminal-only initialization'
mkdir -p "$XDG_CONFIG_HOME/erm-phone"
echo keep > "$XDG_CONFIG_HOME/erm-phone/damage.config"
echo fixture2 > "$f/BUILD"
bash "$kit/package.sh" "$f" "$w/two.run"
# Recreate the original installer layout and exercise a real upgrade.
rm "$units/erm-phone.service" "$wants/erm.service"
mv "$units/erm.service" "$units/erm-phone.service"
ln -s "$units/erm-phone.service" "$wants/erm-phone.service"
export TEST_ACTIVE=0
reject bash two.run
[[ $(readlink "$base/current") == "$first" && ! -L $units/erm-phone.service && ! -e $units/erm.service ]]
unset TEST_ACTIVE
pass 'running service protected'
bash two.run
[[ -L $units/erm-phone.service && $units/erm-phone.service -ef $units/erm.service ]]
[[ $wants/erm.service -ef $units/erm.service && ! -L $wants/erm-phone.service ]]
pass 'old phone unit migrated to one login service with a compatibility alias'
[[ $(readlink "$base/previous") == "$first" && $("$cli" version) == fixture2 ]]
grep -qx keep "$XDG_CONFIG_HOME/erm-phone/damage.config"
pass 'upgrade retains previous release and user configuration'
echo changed >> "$base/current/BUILD"
reject bash two.run
grep -q FAILED "$w/reject"
pass 'damaged existing release rejected'
mkdir dist
cp test.run dist/erm-phone-aarch64.run
echo node > dist/damage-pinephone-node.pkg.tar.zst
echo readme > dist/PINEPHONE.md
revision=$(printf 'a%.0s' {1..40})
reject bash "$src/manifest.sh" dist "$revision" 2.0.1
echo dm > dist/erm-pinephone-dm.pkg.tar.zst
bash "$src/manifest.sh" dist "$revision" 2.0.1
escript "$src/verify_sources.escript" manifest dist "$revision"
reject escript "$src/verify_sources.escript" manifest dist "$(printf 'b%.0s' {1..40})"
echo changed >> dist/erm-pinephone-dm.pkg.tar.zst
reject escript "$src/verify_sources.escript" manifest dist "$revision"
(cd dist && reject sha256sum --check SHA256SUMS.pinephone)
echo dm > dist/erm-pinephone-dm.pkg.tar.zst
echo changed >> dist/erm-phone-aarch64.run
reject escript "$src/verify_sources.escript" manifest dist "$revision"
(cd dist && reject sha256sum --check SHA256SUMS.pinephone)
pass 'manifest digests and modified artifact rejection'
echo 'Shell fixture tests passed.'
