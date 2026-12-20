#!/usr/bin/env bash
# Exercise the real build.sh in disposable Git clones. Stand-ins for the ARM
# tools record compilation, verification, boot and package boundaries.
set -euo pipefail
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
w=$(mktemp -d /tmp/phone-cache.XXXXXXXX)
trap 'rm -rf -- "$w"' EXIT
unset "${!GIT_@}" PHONE_COMMIT PHONE_OUT PHONE_RELEASE ERM_BUILD_OTP_ROOT ERM_BUILD_REBAR3 EXPECTED BAD_COMMIT
export HOME="$w" PATH="$w/bin:/usr/bin:/bin" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export PHONE_CACHE_DIR="$w/cache" PHONE_CACHE_IMAGE=sha256:$(printf 'a%.0s' {1..64})
export XDG_CACHE_HOME="$w/scratch"
mkdir -p "$w"/{repo,bin,cache,usr/include,usr/lib}
touch "$w"/usr/include/{erl_nif,ei}.h "$w"/usr/lib/libei.a
echo clean > "$w/bin/start_clean.boot"
cd "$w/repo"
git init -q
p=packaging/pinephone
mkdir -p "$p"/{bridge,node,ui,session,config,setup} apps/{damage,ecai,erm}/c_src \
    apps/erm/{src,priv/icons,packaging/userspace} apps/damage/{src,priv/templates/ui/dashboard} apps/ecai/src
cp "$kit"/{build.sh,cache.sh,manifest.sh} "$p/"
mkdir -p apps/erm/packaging/desktop/pinephone
cp "$kit/../../apps/erm/packaging/desktop/erm-desktop" apps/erm/packaging/desktop/
cp "$kit/../../apps/erm/packaging/desktop/pinephone/greetd-erm.conf" apps/erm/packaging/desktop/pinephone/
cp -R "$kit/../../apps/erm/packaging/desktop/pinephone/"{build.sh,PKGBUILD,phone.install,*.service,system,splash,seat,erm-phone-boot} \
    apps/erm/packaging/desktop/pinephone/
cp "$kit"/config/sys.config "$p/config/"
touch rebar.config rebar.lock apps/damage/src/secrets.erl
touch apps/damage/src/damage.app.src apps/erm/src/erm.app.src apps/ecai/src/ecai.app.src \
    apps/damage/priv/templates/ui/dashboard/node_unlock_modal.mustache apps/erm/priv/icons/erm.png \
    apps/ecai/c_src/ecai_nif.c apps/erm/c_src/erm_dpms_nif.c apps/damage/c_src/secrets_pqc_oqs_nif.c \
    "$p"/ui/{erm_pinephone.erl,erm_phone_dashboard.erl,pinephone.layout.config,test.mustache} \
    "$p"/bridge/{erm_phone_bridge,erm_phone_session,damage_phone_dashboard}.erl \
    "$p"/node/{damage-pinephone-node.service,damage-pinephone.conf,PKGBUILD,test_setup.sh} \
    "$p"/session/{install.sh,erm-phone.desktop,erm-phone.service,sys.config.template} "$p"/README.md
echo fixture > "$p/README.md"
echo fixture > "$p/setup/damage_phone_setup.erl"
echo fixture > "$p/ui/erm_phone_dashboard.erl"
echo fixture > "$p/bridge/damage_phone_dashboard.erl"
cp "$kit/node/damage-phone-setup" "$p/node/"
mkdir -p apps/erm/c_src/gtknode4
touch apps/erm/c_src/gtknode4/Makefile
for patch in phone bridge/bridge; do
    f=${patch##*/}
    printf '%s\n' '--- /dev/null' "+++ b/$f" '@@ -0,0 +1 @@' "+$f" > "$p/$patch.patch"
done
for cmd in make rebar3 erlc; do printf '#!/bin/sh\nexit 0\n' > "$w/bin/$cmd"; done
# The cached ARM builder provides Composite through libxcb.
cat > "$w/bin/pkg-config" <<'SH'
#!/bin/sh
case " $* " in
    *" xcomposite "*) echo 'xcomposite.pc unavailable' >&2; exit 1 ;;
    *" xcb-composite "*) test -z "$MISSING_XCB_COMPOSITE" || exit 1 ;;
esac
SH
printf '#!/bin/sh\necho Linux aarch64\n' > "$w/bin/uname"
printf '#!/bin/sh\necho aarch64-linux-gnu\n' > "$w/bin/cc"
printf '#!/bin/sh\necho "$HOME"\n' > "$w/bin/erl"
cat > "$w/bin/escript" <<'SH'
#!/bin/sh
case "$1" in
    */verify_sources.escript|*/strip_scripts.escript) exit 0 ;;
    */verify.escript) echo "verify $3" ;;
    */smoke.escript) echo 'Phone bridge, role, setup, unlock and HTTP denial tests passed.' ;;
    *) exit 47 ;;
esac
SH
cat > apps/erm/packaging/userspace/rebar3.sh <<'SH'
set -eu
echo "compile $5"
if [[ ! -f _build/default/lib/probe ]]; then
    mkdir -p _build/default/lib
    echo 'fetch dependencies'
    cp rebar.lock _build/default/lib/probe
fi
cmp _build/default/lib/probe rebar.lock
r=_build/prod/rel/$5
mkdir -p "$r"/{erts-16/bin,lib/damage-1/priv,lib/cowboy_swagger-1/priv,releases/"$PHONE_VERSION"}
mkdir -p "$r/lib/damage-1/ebin"
cp apps/damage/src/damage_phone_setup.erl "$r/lib/damage-1/ebin/damage_phone_setup.beam"
cp apps/damage/src/damage_phone_dashboard.erl "$r/lib/damage-1/ebin/damage_phone_dashboard.beam"
echo start > "$r/releases/$PHONE_VERSION/start.boot"
SH
cat > "$p/node/run-node" <<'SH'
#!/bin/sh
echo 'node v1'
exit 23
SH
cat > "$p/session/erm-phone" <<'SH'
#!/bin/sh
if [ "$1" = smoke ]; then echo 'ERM boot smoke passed.'; fi
SH
cat > "$w/bin/makepkg" <<'SH'
#!/bin/bash
set -eu
echo 'packaging'
cd payload
if [[ ${STALE_PHONE_SETUP:-} == 1 ]]; then echo 'legacy' > usr/bin/damage-phone-setup; fi
printf 'pkgname = damage-pinephone-node\narch = aarch64\npkgver = %s-1\n' "${PHONE_VERSION//-/.}" > .PKGINFO
tar -cf "$PKGDEST/damage-pinephone-node-1-aarch64.pkg.tar.zst" .PKGINFO usr opt etc
SH
printf 'echo installer > "$2"\n' > "$p/session/package.sh"
cat > apps/erm/packaging/desktop/build.sh <<'SH'
set -eu
[[ $# == 2 && $1 == pinephone && $(cat "$2") == installer ]]
echo 'packaging ERM DM'
kit="$(dirname "$0")/pinephone"
version=${PHONE_VERSION//-/.}
case ${BAD_DM:-} in
    missing) exit 0 ;;
    stale) version=previous ;;
esac
printf 'pkgname = erm-pinephone-dm\narch = aarch64\npkgver = %s-1\n' "$version" > .PKGINFO
cp "$kit/phone.install" .INSTALL
mkdir -p usr/{bin,lib/systemd/user,lib/erm-greeter/bin,lib/erm-session/bin} etc/greetd opt/erm-user/{bin,lib/erm-1/ebin}
touch usr/bin/erm-dm etc/greetd/erm.toml opt/erm-user/erm-phone opt/erm-user/bin/phone-autostart
touch opt/erm-user/bin/erm-phone-{console,cover}
touch opt/erm-user/bin/erm-phone-{seat,display}
mkdir -p opt/erm-user/share/erm-desktop/seat usr/lib/{pam.d,sysusers.d,systemd/system}
cp "$kit"/seat/{greetd.toml,greetd-erm.conf,pam_env.conf} opt/erm-user/share/erm-desktop/seat/
cp "$kit"/system/erm-phone-seat.service usr/lib/systemd/system/
cp "$kit"/seat/erm-seat.sysusers usr/lib/sysusers.d/erm-seat.conf
for role in greeter user; do cp "$kit/seat/erm-phone-$role.pam" "usr/lib/pam.d/erm-phone-$role"; done
if [[ ${BAD_DM:-} == seat ]]; then echo stale >> opt/erm-user/share/erm-desktop/seat/greetd.toml; fi
sha256sum opt/erm-user/bin/erm-phone-{seat,display} \
    opt/erm-user/share/erm-desktop/seat/{greetd.toml,greetd-erm.conf,pam_env.conf} \
    usr/lib/{pam.d/erm-phone-{greeter,user},sysusers.d/erm-seat.conf,systemd/system/erm-phone-seat.service} \
    > opt/erm-user/share/erm-desktop/seat/seat.sha256
if [[ ${BAD_DM:-} == seatkey ]]; then echo broken >> opt/erm-user/bin/erm-phone-seat; fi
touch opt/erm-user/lib/erm-1/ebin/{erm_desktop,erm_dm_xorg,erm_dm_greeter_host,erm_dm_session_host}.beam
if [[ ${BAD_DM:-} == cover ]]; then rm opt/erm-user/bin/erm-phone-cover; fi
mkdir -p opt/erm-user/share/erm-desktop
cp "$kit/../erm-desktop" opt/erm-user/bin/
cp "$kit/greetd-erm.conf" opt/erm-user/share/erm-desktop/
if [[ ${BAD_DM:-} == launcher ]]; then echo stale > opt/erm-user/bin/erm-desktop; fi
if [[ ${BAD_DM:-} == greetd ]]; then echo stale > opt/erm-user/share/erm-desktop/greetd-erm.conf; fi
touch usr/lib/systemd/user/erm-session.target usr/lib/erm-greeter/bin/erm_greeter usr/lib/erm-session/bin/erm_session
touch opt/erm-user/lib/erm-1/ebin/{erm_virtual_keyboard,erm_pinephone,erm_launcher,erm_launcher_catalog,erm_launcher_settings,erm_panel,erm_panel_metrics,erm_dpms,erm_phone_power,erm_phone_power_ui}.beam
mkdir -p opt/erm-user/lib/erm-1/priv usr/lib/systemd/system usr/share/{erm-pinephone,plymouth/themes/erm-pinephone}
touch opt/erm-user/lib/erm-1/priv/erm_phone_keys usr/share/erm-pinephone/erm.bmp
touch usr/share/plymouth/themes/erm-pinephone/{erm-pinephone.plymouth,erm-pinephone.script,logo.png}
cp "$kit/system/erm-phone-key-inhibit.service" usr/lib/systemd/system/
cp "$kit/erm-phone-boot" usr/bin/
if [[ ${BAD_DM:-} == keys ]]; then rm opt/erm-user/lib/erm-1/priv/erm_phone_keys; fi
if [[ ${BAD_DM:-} == splash ]]; then rm usr/share/erm-pinephone/erm.bmp; fi
cp "$kit/"*.service usr/lib/systemd/user/
if [[ ${BAD_DM:-} == panel ]]; then rm usr/lib/systemd/user/erm-pinephone-panel.service; fi
if [[ ${BAD_DM:-} == session ]]; then echo old > usr/lib/systemd/user/erm-pinephone.service; fi
tar -cf "erm-pinephone-dm-$version-1-aarch64.pkg.tar.zst" .PKGINFO .INSTALL usr opt etc
SH
chmod +x "$w/bin/"*
commit_fixture() {
    git add -- "$p" apps rebar.*
    git -c user.name=Fixture -c user.email=f@example.org commit -qm "$1"
}
attempt() {
    local rc=0
    bash "$p/build.sh" "$2" > "$w/log" 2>&1 || rc=$?
    if [[ $rc != "$1" ]]; then cat "$w/log" >&2; exit 1; fi
}
has() { grep -Fq "$1" "$w/log" || { cat "$w/log" >&2; exit 1; }; }
lacks() { if grep -Fq "$1" "$w/log"; then cat "$w/log" >&2; exit 1; fi; }
check_bundle() (
    cd "$1"
    sha256sum --quiet --check phone-tar.sha256
    mkdir "$w/extracted"
    tar -xf damage-pinephone-aarch64.tar -C "$w/extracted"
    cmp erm-pinephone-dm.pkg.tar.zst "$w/extracted/erm-pinephone-dm.pkg.tar.zst"
    grep -Fq '"dm": {"asset_path": "erm-pinephone-dm.pkg.tar.zst"' "$w/extracted/pinephone.json"
    (cd "$w/extracted" && sha256sum --quiet --check SHA256SUMS.pinephone)
    rm -r "$w/extracted"
)
commit_fixture base
before=$(git rev-parse HEAD)
MISSING_XCB_COMPOSITE=1 attempt 1 check
attempt 0 check
echo 'ok - the builder checks for XCB Composite without requiring xcomposite.pc'
echo dirty >> "$p/node/damage-phone-setup"
attempt 1 build
has 'Commit the PinePhone kit'
git restore "$p/node/damage-phone-setup"
attempt 1 smoke
has 'No compatible'; lacks 'compile '
attempt 23 build
has 'fetch dependencies'; has 'compile erm_phone'; lacks 'packaging'
test -s "$w/cache/releases.tar"
tar -tf "$w/cache/releases.tar" > "$w/files"
if grep -Eq '(run-node|erm-phone/erm-phone|owner.config|[.]erlang.cookie|[.]git/)' "$w/files"; then exit 1; fi
attempt 23 build
has 'cache hit: releases'; has 'verify damage_phone_node'; has 'verify erm_phone'
has 'node v1'; lacks 'compile '; lacks 'packaging'
echo 'ok - a failed boot retains both verified releases and retries the boot'
sed -i "s/node v1/node v2/;s/exit 23/echo 'Node boot smoke passed.'/" "$p/node/run-node"
commit_fixture launcher
attempt 0 smoke
has "Testing compiled revision $before with launchers from $(git rev-parse HEAD)"
has 'node v2'; has 'ERM boot smoke passed.'; lacks 'compile '; lacks 'packaging'
[[ ! -f _build/pinephone/damage-pinephone-aarch64.tar ]]
attempt 0 build
has 'cache hit: deps'; lacks 'fetch dependencies'; has 'compile erm_phone'; has 'packaging'
grep -Fq "$(git rev-parse HEAD)" _build/pinephone/pinephone.json
check_bundle _build/pinephone
echo 'ok - launcher-only retry and accurate commit in a newly assembled package'
mv _build "$w/first"
STALE_PHONE_SETUP=1 attempt 1 build
has 'cache hit: releases'; has 'Stale damage-phone-setup'
test ! -e _build/pinephone/damage-pinephone-aarch64.tar
echo 'ok - rejected uncommitted kit and a stale launcher in the final package'
for fault in missing stale panel session keys splash launcher greetd cover seat seatkey; do
    BAD_DM=$fault attempt 1 build
    has 'cache hit: releases'; has 'packaging ERM DM'; lacks 'compile '
    case $fault in
        missing) has 'Expected one erm-pinephone-dm package' ;;
        stale) has 'Wrong package, architecture or release for erm-pinephone-dm' ;;
        panel) has 'Missing usr/lib/systemd/user/erm-pinephone-panel.service' ;;
        session) has 'Stale erm-pinephone.service' ;;
        keys) has 'Missing native power key helper' ;;
        splash) has 'Missing usr/share/erm-pinephone/erm.bmp' ;;
        launcher) has 'Stale ERM desktop launcher' ;;
        greetd) has 'Stale ERM phone greetd override' ;;
        cover) has 'Missing opt/erm-user/bin/erm-phone-cover' ;;
        seat) has 'Stale ERM seat configuration' ;;
        seatkey) has 'Inconsistent ERM seat package' ;;
    esac
    test ! -e _build/pinephone/damage-pinephone-aarch64.tar
done
attempt 0 build
has 'cache hit: releases'; lacks 'compile '; has 'packaging ERM DM'
check_bundle _build/pinephone
echo 'ok - missing, stale and incomplete DM fail closed, retry bundles DM from cached ERM'
mv _build "$w/second"
echo '% runtime only' >> "$p/config/sys.config"
commit_fixture config
attempt 0 smoke
has 'cache hit: releases'; lacks 'compile '; lacks 'packaging'
PHONE_RELEASE=2.0 attempt 1 smoke
has 'No compatible'; lacks 'compile '
echo corrupt >> "$w/cache/releases.tar"
attempt 1 smoke
has 'SHA-256 mismatch'; lacks 'compile '
attempt 0 build
has 'cache hit: deps'; has 'compile damage_phone_node'
mv _build "$w/third"
echo change >> apps/damage/src/secrets.erl
commit_fixture source
attempt 1 smoke
has 'No compatible'; lacks 'compile '
attempt 0 build
has 'cache hit: deps'; lacks 'fetch dependencies'; has 'compile erm_phone'
mv _build "$w/fourth"
echo changed >> rebar.lock
commit_fixture deps
attempt 0 build
has 'fetch dependencies'; has 'compile erm_phone'
echo 'ok - changed release, code, dependencies and corrupt cache cannot pass as hits'
mv _build "$w/fifth"
PHONE_CACHE_DIR='' attempt 0 build
has 'fetch dependencies'; lacks 'cache hit'; lacks 'cache saved'
echo 'ok - normal standalone builds work without a cache'

# Run the feature's actual first docstring in fresh clones. The system tools
# produce a small Arch fixture. The phone path still uses the real build.sh.
mv _build "$w/sixth"
mkdir -p bin apps/damage/priv/pkg
printf 'exit 0\n' > bin/check-beam-sources.sh
echo unit > apps/damage/priv/pkg/damage.service
git add bin/check-beam-sources.sh
cp "$kit/system-release.sh" "$p/"
commit_fixture system
git tag v1.2.3
git init -q --bare "$w/origin"
git remote add origin "$w/origin"
git push -q origin --tags HEAD:develop
printf '#!/bin/sh\nif [ "$1" = -m ]; then echo aarch64; else echo Linux aarch64; fi\n' > "$w/bin/uname"
printf '#!/bin/sh\nexit 0\n' > "$w/bin/damage-builder-check"
printf '#!/bin/sh\necho "Machine: AArch64"\n' > "$w/bin/readelf"
cat > "$w/bin/erl" <<'SH'
#!/bin/sh
case "$*" in
    *damage.rel*) cat _build/prod/rel/damage/releases/*/damage.rel ;;
    *) echo "$HOME" ;;
esac
SH
cat > "$w/bin/rebar3" <<'SH'
#!/bin/sh
set -eu
echo "system Rebar $*"
test "$REBAR_CACHE_DIR" = "$HOME/.cache/pinephone-v1/rebar3"
mkdir -p _build/default/lib _build/prod/rel/damage/releases/1.2.3 _build/pkg/arch/damage
echo fixture > _build/default/lib/fixture
echo 1.2.3 > _build/prod/rel/damage/releases/1.2.3/damage.rel
echo "arch=('any')" > _build/pkg/arch/damage/PKGBUILD
SH
mv "$w/bin/makepkg" "$w/bin/phone-makepkg"
cat > "$w/bin/makepkg" <<'SH'
#!/bin/sh
set -eu
case ${1:-} in
    --nodeps) exec "$HOME/bin/phone-makepkg" "$@" ;;
    --printsrcinfo) echo 'pkgbase = damage'; exit ;;
esac
echo 'system makepkg'
root=$(git rev-parse --show-toplevel)
mkdir -p usr/lib/systemd/system
mkdir -p opt/damage/share/damage/build opt/damage/erts-16/bin opt/damage/postinst.d
cp "$root/apps/damage/priv/pkg/damage.service" usr/lib/systemd/system/
cp "$root/rebar.lock" opt/damage/share/damage/build/
git rev-parse HEAD > opt/damage/share/damage/build/commit_hash.txt
if [ "${BAD_COMMIT:-}" ]; then echo wrong > opt/damage/share/damage/build/commit_hash.txt; fi
echo hook > opt/damage/postinst.d/20-systemd.sh
echo fixture > opt/damage/erts-16/bin/beam.smp
printf 'pkgname = damage\narch = aarch64\n' > .PKGINFO
tar -cf damage-1.2.3-aarch64.pkg.tar.zst .PKGINFO usr opt
SH
chmod +x "$w/bin/"*
export PHONE_CACHE_DIR="$HOME/.cache/pinephone-v1"
mkdir -p "$PHONE_CACHE_DIR"
PHONE_RELEASE=auto attempt 0 build
has 'compile erm_phone'
grep -Fq '"release": "1.2.3"' _build/pinephone/pinephone.json
feature="$kit/../../features/devops/docker_build_manjaro_arm_aarch64.feature"
awk '/^[[:space:]]*"""[[:space:]]*$/ {if (++n==2) exit; next}
     n==1 {sub(/^    /,""); print}
     END {if(n!=2) exit 1}' "$feature" |
    sed "s|/opt/workspace|$w/runner|g; s|/tmp/damagebdd-build-cache|$w/damagebdd-build-cache|g" > "$w/feature"
feature_attempt() {
    local rc=0
    rm -rf -- "$w/runner"
    git clone -q -b develop "$w/origin" "$w/runner"
    (cd "$w/runner" && sh "$w/feature") > "$w/log" 2>&1 || rc=$?
    if [[ $rc != "$1" ]]; then tail -40 "$w/log" >&2; exit 1; fi
}
EXPECTED=wrong feature_attempt 1
lacks 'system Rebar'
feature_attempt 0
has 'system Rebar as prod release'; has 'cache hit: releases'; lacks 'compile erm_phone'
test -s "$PHONE_CACHE_DIR/system.tar"
feature_attempt 0
has 'cache hit: system from'; has 'cache hit: releases'; lacks 'system Rebar'; lacks 'system makepkg'
has 'Verified vendor systemd unit'; has 'Node boot smoke passed.'; has 'ERM boot smoke passed.'
nft="$w/runner/_build/pkg/arch/damage/nft"
(cd "$nft" && sha256sum -c SHA256SUMS SHA256SUMS.pinephone phone-tar.sha256)
check_bundle "$nft"
echo 'ok - the feature reuses the phone build and verified system package in a fresh checkout'
echo corruption >> "$PHONE_CACHE_DIR/system.tar"
BAD_COMMIT=1 feature_attempt 1
has 'Ignoring damaged system cache'; has 'cache hit: system-deps'; lacks 'cache saved system for'
feature_attempt 0
has 'system makepkg'; has 'cache saved system for'
echo 'ok - corrupt package cache rebuilds and incorrect package commit blocks publication'
git tag v1.2.4
git push -q origin refs/tags/v1.2.4
feature_attempt 0
has 'cache hit: system-deps'; has 'system Rebar as prod release'
has 'compile erm_phone'; lacks 'cache hit: releases'
echo 'ok - changed tags invalidate both finished artifacts at the same commit'
git tag -d v1.2.4 >/dev/null
echo '% different settings' >> "$p/config/sys.config"
commit_fixture settings
source "$p/cache.sh"
[[ $(phone_git_version) == "1.2.3+build.1.ref$(git log -1 --format=%h)" ]]
PHONE_RELEASE=auto attempt 0 smoke
has 'cache hit: releases'; lacks 'compile '; lacks 'packaging'
echo 'ok - a launcher-only retry retains the original version across commits'
