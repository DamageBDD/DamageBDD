#!/usr/bin/env bash
# Build in a clean, disposable checkout on 64-bit Arch Linux ARM or Manjaro ARM.
set -euo pipefail
umask 077
fail() { echo "$*" >&2; exit 1; }
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
# The kit can be tested against uncommitted source. Real builds always use HEAD.
source_dir=$(git rev-parse --show-toplevel)
cd "$source_dir"
case ${1:-build} in
    check-source|build|check|smoke) action=${1:-build} ;;
    *) fail 'Usage: bash packaging/pinephone/build.sh [check-source|check|build|smoke]' ;;
esac
source_check() {
    local file
    for file in setup/damage_phone_setup.erl ui/erm_phone_dashboard.erl bridge/damage_phone_dashboard.erl; do
        [[ -s "$kit/$file" ]] || fail "Missing PinePhone source: $file"
    done
    grep -Fq -- '-s damage_phone_setup main -extra' "$kit/node/damage-phone-setup" ||
        fail 'The phone launcher must start the bundled OTP enrollment module.'
    for file in apps/damage/src/secrets.erl apps/damage/priv/templates/ui/dashboard/node_unlock_modal.mustache \
        rebar.config rebar.lock apps/damage/src/damage.app.src apps/ecai/src/ecai.app.src apps/erm/src/erm.app.src \
        apps/erm/packaging/userspace/rebar3.sh apps/erm/c_src/gtknode4/Makefile \
        apps/erm/packaging/desktop/build.sh apps/erm/packaging/desktop/pinephone/{build.sh,PKGBUILD,phone.install,erm-pinephone-panel.service} \
        apps/erm/packaging/desktop/pinephone/splash/{build.sh,artwork.c,console.c,cover.c,paint.h} \
        apps/erm/packaging/desktop/pinephone/seat/{build.sh,start.c,broker.c,peer.c,display.c,greetd.toml} \
        apps/ecai/c_src/ecai_nif.c apps/erm/c_src/erm_dpms_nif.c apps/damage/c_src/secrets_pqc_oqs_nif.c; do
        [[ -f $file ]] || fail "Incomplete DamageBDD checkout, missing $file"
    done
    git apply --check "$kit/phone.patch" "$kit/bridge/bridge.patch" || fail 'This source revision does not match the PinePhone changes. No files were modified.'
    echo 'Source and phone changes match.'
}
if [[ $action == check-source ]]; then source_check; exit 0; fi
[[ $EUID != 0 ]] || fail 'Build and install under a normal user account.'
[[ $(uname -sm) == 'Linux aarch64' && $(getconf LONG_BIT) == 64 ]] ||
    fail 'Use an AArch64 Linux userland with ARM64 OTP and compiler. x86_64 and armv7 cannot produce this package.'
[[ $(getconf GNU_LIBC_VERSION) == glibc* ]] || fail 'Arch/Manjaro ARM with glibc is required.'
unset ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ERL_LIBS ERL_ROOTDIR ROOTDIR BINDIR EMU PROGNAME \
    ESCRIPT_EMULATOR ERLC_EMULATOR ERM_USERSPACE_BUILD REBAR_CONFIG REBAR_BASE_DIR \
    REBAR_BUILD_DIR REBAR_PROFILE REBAR_PROFILE_DIR ERM_BUILD_ERL_LIBS DAMAGE_SECRET_KEY \
    DAMAGE_SYS_CONFIG DAMAGE_CONFIG_FILE DAMAGE_SETTINGS_OVERLAY ERL_COMPILER_OPTIONS
for opt in ${!ERL_OTP@}; do [[ $opt =~ ^ERL_OTP[0-9]+_FLAGS$ ]] && unset "$opt"; done
export MAKEFLAGS=-j1 CMAKE_BUILD_PARALLEL_LEVEL=1 CARGO_BUILD_JOBS=1
export ERM_NATIVE_VOICE=0 ERM_SHARE_BRIDGE=0
export ERM_BUILD_ERL_FLAGS='+S 2:2 +A 2 +SDcpu 1:1 +SDio 1'
export ERL_FLAGS="$ERM_BUILD_ERL_FLAGS"
export CFLAGS='-O2 -march=armv8-a -mtune=cortex-a53' CXXFLAGS='-O2 -march=armv8-a -mtune=cortex-a53'
export CC=cc CXX=c++
unset LDFLAGS CPPFLAGS
if [[ -n ${ERM_BUILD_OTP_ROOT:-} ]]; then PATH=$ERM_BUILD_OTP_ROOT/bin:$PATH; fi
missing=()
for tool in git make cc c++ pkg-config erl erlc escript tar zstd sha256sum flock makepkg setpriv \
    readelf ldd timeout "${ERM_BUILD_REBAR3:-rebar3}"; do
    command -v "$tool" >/dev/null || missing+=("$tool")
done
(( ${#missing[@]} == 0 )) || fail "Missing build tools: ${missing[*]}. See packaging/pinephone/README.md."
[[ $(cc -dumpmachine) == aarch64* ]] || fail 'The C compiler must target aarch64.'
pkg-config --print-errors --exists gtk4 x11 xcb xcb-dpms xcb-screensaver openssl gmp libsodium liboqs
pkg-config --print-errors --exists cairo-xlib xcb-composite x11-xcb xau xext libsystemd
otp=$(erl -boot no_dot_erlang -noshell -noinput -eval '
    true = list_to_integer(erlang:system_info(otp_release)) >= 28,
    true = lists:prefix("aarch64", erlang:system_info(system_architecture)),
    {module,compile} = code:ensure_loaded(compile),
    io:format("~ts",[code:root_dir()]), halt(0).')
export ERM_BUILD_OTP_ROOT="$otp"
[[ -f $otp/usr/include/erl_nif.h && -f $otp/usr/include/ei.h && -f $otp/usr/lib/libei.a ]] ||
    fail 'Install the Erlang development headers and erl_interface for the selected OTP.'
export PATH="$otp/bin:$PATH"
if [[ $action == check ]]; then
    source_check
    echo "Native build prerequisites found in $otp"
    exit 0
fi
out=$(realpath -m "${PHONE_OUT:-$PWD/_build/pinephone}")
cache=${XDG_CACHE_HOME:-$HOME/.cache}/damage-pinephone
mkdir -p -- "$cache"
tmp=$(mktemp -d "$cache/build.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

commit=$(git rev-parse --verify HEAD)
[[ -z $(git status --porcelain --untracked-files=all -- packaging/pinephone apps/erm/packaging/desktop) ]] ||
    fail 'Commit the PinePhone kit before building. Only committed sources can be packaged.'
[[ -z ${PHONE_COMMIT:-} || $PHONE_COMMIT == "$commit" ]] || fail 'The release checkout changed during the build.'
git clone -q --no-hardlinks -- "$source_dir" "$tmp/tree"
cd "$tmp/tree"
git checkout -q --detach "$commit"
kit="$PWD/packaging/pinephone"
echo "Building bundled Erlang enrollment and native GTKGS dashboard from $commit"
if [[ -f .gitmodules ]]; then git submodule update --init --recursive; fi
source_check
version=${PHONE_RELEASE:-0.1.0}
if [[ -n ${PHONE_CACHE_DIR:-} || $version == auto ]]; then
    source "$kit/cache.sh"
fi
if [[ $version == auto ]]; then
    version=$(phone_git_version)
    # A launcher-only commit can advance the Git version between smoke runs.
    # Only smoke may use the older version, and the full input key still applies.
    if [[ $action == smoke && -n ${PHONE_CACHE_DIR:-} && -s $PHONE_CACHE_DIR/releases.meta ]]; then
        read -r _ _ _ _ cached_version < "$PHONE_CACHE_DIR/releases.meta" || cached_version=''
        version=${cached_version:-$version}
    fi
fi
[[ $version =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]{0,159}$ && $version != latest ]] || fail 'Invalid version.'
export PHONE_VERSION="$version-g${commit:0:12}"
if [[ $action == build ]]; then
    mkdir -p -- "$out"
    artifacts=(damage-pinephone-node.pkg.tar.zst erm-phone-aarch64.run erm-pinephone-dm.pkg.tar.zst
               pinephone.json SHA256SUMS.pinephone PINEPHONE.md)
    for name in "${artifacts[@]}"; do
        [[ ! -e "$out/$name" && ! -L "$out/$name" ]] || fail "Move the previous $out/$name before building."
    done
fi

compiled_commit=$commit
if [[ -n ${PHONE_CACHE_DIR:-} ]]; then
    phone_cache_keys
fi

compile_releases() {
    git apply "$kit/phone.patch" "$kit/bridge/bridge.patch"
    install -m 600 "$kit/ui/"{erm_pinephone,erm_phone_dashboard}.erl \
        "$kit/bridge/"{erm_phone_bridge,erm_phone_session}.erl apps/erm/src/
    install -m 600 "$kit/bridge/damage_phone_dashboard.erl" "$kit/setup/damage_phone_setup.erl" apps/damage/src/
    install -Dm 600 "$kit/ui/pinephone.layout.config" apps/erm/priv/layouts/pinephone.layout.config
    install -m 600 "$kit/ui/"*.mustache apps/damage/priv/templates/ui/dashboard/
    sed -i 's|Secrets started locked; unlock via /secrets/unlock|Secrets started locked. Use Unlock node in ERM.|' apps/damage/src/secrets.erl
    # Only the clone is cleaned. A tracked host object is just as stale as an
    # untracked one. Do not include optional desktop, accelerator or Node addons.
    rm -rf -- _build apps/damage/priv/inventory/node_modules
    find apps/{erm,ecai,damage}/c_src -type f \( -name '*.o' -o -name '*.d' \) -delete
    rm -f -- apps/erm/priv/{erm_greetd_auth,erm_tty_owner,erm_native_voice,erm_tts_port,erm_phrase_lab,erm_kdeconnect_share,erm_dpms_nif.so} \
       apps/erm/priv/bin/{gtknode4,erm_voice_notes_audio} apps/ecai/priv/{ecai.so,ecai_gpu.so} \
       apps/damage/priv/secrets_pqc_oqs_nif.so
    make -B -C apps/erm/c_src/gtknode4 ERL_ROOT="$otp" SHUMATE_LIBS= SHUMATE_CFLAGS= all
    make -B -C apps/erm/c_src/voice_notes all
    cc -O2 -march=armv8-a -fPIC -shared -I"$otp/usr/include" apps/ecai/c_src/ecai_nif.c \
        -o apps/ecai/priv/ecai.so -lgmp -lcrypto
    cc -O2 -march=armv8-a -fPIC -shared -I"$otp/usr/include" apps/erm/c_src/erm_dpms_nif.c \
        -o apps/erm/priv/erm_dpms_nif.so -lxcb -lxcb-dpms -lxcb-screensaver
    export REBAR_CONFIG="$kit/build.config.script"

    cc -O2 -march=armv8-a -fPIC -shared -I"$otp/usr/include" $(pkg-config --cflags liboqs) \
        apps/damage/c_src/secrets_pqc_oqs_nif.c -o apps/damage/priv/secrets_pqc_oqs_nif.so $(pkg-config --libs liboqs)
    # Rebar links default dependencies into prod with absolute paths.
    # Always let it recreate those links in this checkout.
    local save_deps=false
    if [[ -n ${PHONE_CACHE_DIR:-} ]]; then
        if phone_cache_hit deps "$deps_key"; then
            phone_cache_unpack deps "$PWD"
        else
            echo 'PinePhone dependency cache miss. Building locked dependencies.'
            save_deps=true
        fi
    fi
    for target in damage_phone_node erm_phone; do
        bash apps/erm/packaging/userspace/rebar3.sh as prod release -n "$target"
        git diff --exit-code HEAD -- rebar.lock
        if [[ $save_deps == true && -d _build/default ]]; then
            phone_cache_save deps "$deps_key" "$PWD" _build/default
            save_deps=false
        fi
    done
}
stage_release() {
    local release="$PWD/_build/prod/rel/$1" stage=$2 rel link target
    local -a parts erts
    mkdir -p -- "$stage"
    # Relx sometimes leaves auxiliary links under bin. Ship only the runtime,
    # application library and boot metadata, plus the launcher we actually use.
    # Check every link before flattening internal aliases. A dev-mode link to a
    # checkout or a build host library would make the package non-relocatable.
    parts=("$release"/erts-* "$release"/{lib,releases})
    find "${parts[@]}" -type l -print0 > "$tmp/links"
    while IFS= read -r -d '' link; do
        target=$(realpath -e -- "$link") || fail "Broken release link $link"
        case "$target" in
            "$release"/lib/*|"$release"/erts-*/*|"$release"/releases/*) ;;
            *) fail "External release link $link" ;;
        esac
    done < "$tmp/links"
    cp -aL -- "${parts[@]}" "$stage/"
    rel="$stage/releases/$PHONE_VERSION"
    [[ -s $rel/start.boot ]] || fail "Missing release boot under $rel"
    if [[ ! -s $stage/releases/start_erl.data ]]; then
        erts=("$stage"/erts-*)
        [[ ${#erts[@]} == 1 && -d ${erts[0]} ]] || fail 'Ambiguous ERTS.'
        printf '%s %s\n' "${erts[0]##*/erts-}" "$PHONE_VERSION" > "$stage/releases/start_erl.data"
    fi
    if [[ ! -f $rel/start_clean.boot ]]; then cp "$otp/bin/start_clean.boot" "$rel/start_clean.boot"; fi
    printf 'DamageBDD %s\nTarget PinePhone A64 / AArch64 Linux\nOTP %s\n' "$commit" \
        "$(erl -boot no_dot_erlang -noshell -eval 'io:format("~s",[erlang:system_info(otp_release)]),halt().')" > "$stage/BUILD"
    sha256sum rebar.lock >> "$stage/BUILD"
    escript "$kit/strip_scripts.escript" clean "$stage"
}

verify_stage() {
    local stage=$2 erts vsn extra bad
    read -r erts vsn extra < "$stage/releases/start_erl.data" || :
    [[ $erts =~ ^[0-9.]+$ && $vsn == "$version-g${compiled_commit:0:12}" && -z $extra &&
       $(head -n 1 "$stage/BUILD") == "DamageBDD $compiled_commit" ]] || fail "Unexpected build metadata for $1."
    grep -Fxq "$(sha256sum rebar.lock)" "$stage/BUILD" || fail "Lockfile mismatch for $1."
    # No external links, developer databases, credentials or wrong-ABI helpers.
    bad=$(find "$stage" \( -type l -o ! \( -type d -o -type f \) -o -name '.erlang.cookie' \
       -o -name '*.dets' -o -name '*.key' -o -name 'erl_crash.dump' -o -name 'damage.config' \
       -o -name '.env' -o -name '*.p12' -o -name '*.pfx' -o -name 'id_rsa' \) -print -quit)
    [[ -z $bad ]] || fail "Unexpected payload entry $bad"

    escript "$kit/strip_scripts.escript" check "$stage"
    escript "$kit/verify.escript" "$stage" "$1" "$kit"
}

# Keep the system release and per-login installer independent of each other.
pkg="$tmp/arch"
payload="$pkg/payload"
node="$payload/opt/damage-pinephone"
user="$tmp/erm-phone"
save_releases=false
if [[ -n ${PHONE_CACHE_DIR:-} ]] && phone_cache_hit releases "$release_key"; then
    phone_cache_unpack releases "$tmp"
else
    [[ $action != smoke ]] || fail 'No compatible cached releases. Run test-cached.sh phone with the same source mode and version.'
    if [[ -n ${PHONE_CACHE_DIR:-} ]]; then
        echo 'PinePhone release cache miss. Compiling both releases.'
        save_releases=true
    fi
    compile_releases
    stage_release damage_phone_node "$node"
    stage_release erm_phone "$user"
fi
verify_stage damage_phone_node "$node"
verify_stage erm_phone "$user"
if [[ $save_releases == true ]]; then
    # Checkpoint before installing launchers or running any smoke tests.
    phone_cache_save releases "$release_key" "$tmp" arch/payload/opt/damage-pinephone erm-phone
fi
echo "Testing compiled revision $compiled_commit with launchers from $commit."
install -m 755 "$kit/node/run-node" "$node/"
install -Dm 755 "$kit/node/damage-phone-setup" "$payload/usr/bin/damage-phone-setup"
units="$payload/usr/lib/systemd/system"
install -Dm 644 "$kit/node/damage-pinephone-node.service" "$units/damage.service"
# Keep old enablement links and service commands pointing at the one node.
ln -s damage.service "$units/damage-pinephone-node.service"
install -Dm 644 "$kit/node/damage-pinephone.conf" "$payload/usr/lib/sysusers.d/damage-pinephone.conf"
install -Dm 644 "$kit/config/sys.config" "$payload/etc/damage-pinephone/sys.config"
for app in damage cowboy_swagger; do
    paths=("$node"/lib/"$app"-*/priv)
    [[ ${#paths[@]} == 1 && -d ${paths[0]} ]] || fail "Missing or ambiguous $app priv"
    link=damage-priv
    if [[ $app == cowboy_swagger ]]; then link=swagger-priv; fi
    ln -s "${paths[0]#"$node"/}" "$node/$link"
done
# The build has a private umask. Installed system files must be traversable by damage.
find "$payload" -type d -exec chmod 0755 {} +
find "$payload" -type f -perm /111 -exec chmod 0755 {} +
find "$payload" -type f ! -perm /111 -exec chmod 0644 {} +
install -m 700 "$kit/session"/{erm-phone,install.sh} "$user/"
install -m 600 "$kit/session"/{erm-phone.desktop,erm-phone.service,sys.config.template} "$user/"
install -m 600 apps/erm/priv/icons/erm.png "$user/erm.png"
install -m 600 "$kit/README.md" "$user/"
bash "$kit/node/test_setup.sh" "$node" "$payload/usr/bin/damage-phone-setup"
timeout -k 10s 90s escript "$kit/bridge/smoke.escript" "$node" "$user" | tee "$tmp/bridge.log"
grep -Fq 'Phone bridge, role, setup, unlock and HTTP denial tests passed.' "$tmp/bridge.log" ||
    fail 'Bridge checks did not exercise the owner.'
rt=$(mktemp -d /tmp/pp.XXXXXXXX)
trap 'rm -rf -- "$rt" "$tmp"' EXIT
# Short paths and no access to the builder's account settings, node or display.
mkdir "$rt"/{state,home,ipc,socket}
escript "$kit/verify_sources.escript" smoke "$kit/config/sys.config" "$node" "$rt"
(
    cd "$rt/home"
    env -i PATH=/usr/bin:/bin LANG=C.UTF-8 HOME="$rt/state" \
        timeout -k 10s 240s "$node/run-node" smoke "$rt" | tee "$rt/node.log"
    grep -Fxq 'Node boot smoke passed.' "$rt/node.log"
    shell_env=(env -i PATH=/usr/bin:/bin HOME="$rt/home" XDG_RUNTIME_DIR="$rt/ipc" LANG=C.UTF-8 PHONE_BUILD_TEST=1)
    "${shell_env[@]}" "$user/erm-phone" doctor
    "${shell_env[@]}" timeout -k 10s 120s "$user/erm-phone" smoke | tee "$rt/erm.log"
    grep -Fxq 'ERM boot smoke passed.' "$rt/erm.log"
)
if [[ $action == smoke ]]; then
    echo 'Cached PinePhone smoke tests passed. No package created.'
    exit 0
fi
# The payload directory belongs to this temporary makepkg working tree.
sed "s/@PKGVER@/${PHONE_VERSION//-/.}/" "$kit/node/PKGBUILD" > "$pkg/PKGBUILD"
dist="$tmp/dist"
mkdir "$dist"
verify_package() {
    local name=$1
    local -a files=("$name"-*-aarch64.pkg.tar.zst)
    [[ ${#files[@]} == 1 && -f ${files[0]} && -s ${files[0]} && ! -L ${files[0]} ]] ||
        fail "Expected one $name package."
    package=${files[0]}
    tar -xOf "$package" .PKGINFO > "$tmp/info"
    grep -Fxq "pkgname = $name" "$tmp/info" &&
        grep -Fxq 'arch = aarch64' "$tmp/info" &&
        grep -Fxq "pkgver = ${PHONE_VERSION//-/.}-1" "$tmp/info" ||
        fail "Wrong package, architecture or release for $name."
    tar -tf "$package" > "$tmp/entries"
}
(
    cd "$pkg"
    umask 022
    PKGDEST="$pkg" makepkg --nodeps --noconfirm
    verify_package damage-pinephone-node
    for path in usr/bin/damage-phone-setup usr/lib/systemd/system/damage.service \
        usr/lib/systemd/system/damage-pinephone-node.service \
        etc/damage-pinephone/sys.config opt/damage-pinephone/run-node; do
        grep -Fxq "$path" "$tmp/entries" || fail "Missing $path in package"
    done
    tar -xOf "$package" usr/bin/damage-phone-setup | cmp - "$kit/node/damage-phone-setup" ||
        fail 'Stale damage-phone-setup in the final package.'
    for mod in damage_phone_setup damage_phone_dashboard; do
        entry=$(grep -Ex "opt/damage-pinephone/lib/damage-[^/]+/ebin/$mod[.]beam" "$tmp/entries") ||
            fail "Missing $mod in the final package."
        tar -xOf "$package" "$entry" | cmp - "$payload/$entry" || fail "Mismatched $mod in the final package."
    done
    mkdir "$tmp/units"
    tar -C "$tmp/units" -xf "$package" usr/lib/systemd/system/{damage,damage-pinephone-node}.service
    installed="$tmp/units/usr/lib/systemd/system"
    cmp "$kit/node/damage-pinephone-node.service" "$installed/damage.service"
    [[ $(readlink "$installed/damage-pinephone-node.service") == damage.service ]] ||
        fail 'The old node unit must be an alias of damage.service.'
    if grep -Eq '(^|/)(owner.config|\.erlang.cookie|damage.key)$' "$tmp/entries"; then fail 'Unexpected credentials'; fi
    install -m 644 "$package" "$dist/damage-pinephone-node.pkg.tar.zst"
)
bash "$kit/session/package.sh" "$user" "$dist/erm-phone-aarch64.run"
# Package only the verified installer from this build, including on a release
# cache hit. Keep makepkg's working files outside the transfer directory.
(
    mkdir "$tmp/dm"
    cd "$tmp/dm"
    desktop="$kit/../../apps/erm/packaging/desktop"
    bash "$desktop/build.sh" pinephone "$dist/erm-phone-aarch64.run"
    verify_package erm-pinephone-dm
    for path in .INSTALL usr/bin/erm-dm etc/greetd/erm.toml opt/erm-user/erm-phone \
        usr/bin/erm-phone-boot usr/share/erm-pinephone/erm.bmp usr/lib/systemd/system/erm-phone-key-inhibit.service \
        usr/share/plymouth/themes/erm-pinephone/{erm-pinephone.plymouth,erm-pinephone.script,logo.png} \
        usr/lib/erm-greeter/bin/erm_greeter usr/lib/erm-session/bin/erm_session \
        opt/erm-user/bin/{erm-desktop,phone-autostart} opt/erm-user/share/erm-desktop/greetd-erm.conf \
        opt/erm-user/bin/erm-phone-{console,cover,seat,display} \
        opt/erm-user/share/erm-desktop/seat/{greetd.toml,greetd-erm.conf,pam_env.conf,seat.sha256} \
        usr/lib/{systemd/system/erm-phone-seat.service,pam.d/erm-phone-{greeter,user},sysusers.d/erm-seat.conf} \
        usr/lib/systemd/user/erm-session.target \
        usr/lib/systemd/user/erm-pinephone{,-home,-panel}.service; do
        grep -Fxq "$path" "$tmp/entries" || fail "Missing $path in ERM DM package."
    done
    grep -Eq '^opt/erm-user/lib/erm-[^/]+/priv/erm_phone_keys$' "$tmp/entries" ||
        fail "Missing native power key helper in ERM DM package."
    for mod in erm_desktop erm_dm_xorg erm_dm_greeter_host erm_dm_session_host erm_virtual_keyboard erm_pinephone erm_launcher erm_panel erm_panel_metrics erm_dpms erm_phone_power erm_phone_power_ui; do
        grep -Eq "^opt/erm-user/lib/erm-[^/]+/ebin/$mod[.]beam$" "$tmp/entries" ||
            fail "Missing $mod in ERM DM package."
    done
    tar -xf "$package" .INSTALL usr/lib/systemd/user/erm-pinephone{,-home,-panel}.service \
        opt/erm-user/bin/erm-phone-{seat,display} \
        opt/erm-user/share/erm-desktop/seat/{greetd.toml,greetd-erm.conf,pam_env.conf,seat.sha256} \
        usr/lib/{systemd/system/erm-phone-seat.service,pam.d/erm-phone-{greeter,user},sysusers.d/erm-seat.conf} \
        opt/erm-user/bin/erm-desktop opt/erm-user/share/erm-desktop/greetd-erm.conf \
        usr/bin/erm-phone-boot usr/lib/systemd/system/erm-phone-key-inhibit.service
    cmp opt/erm-user/bin/erm-desktop "$desktop/erm-desktop" || fail 'Stale ERM desktop launcher.'
    sha256sum -c --quiet --strict opt/erm-user/share/erm-desktop/seat/seat.sha256 ||
        fail 'Inconsistent ERM seat package.'
    for config in greetd.toml greetd-erm.conf pam_env.conf; do
        cmp "opt/erm-user/share/erm-desktop/seat/$config" "$desktop/pinephone/seat/$config" ||
            fail 'Stale ERM seat configuration.'
    done
    for role in greeter user; do
        cmp "usr/lib/pam.d/erm-phone-$role" "$desktop/pinephone/seat/erm-phone-$role.pam" ||
            fail 'Stale ERM seat PAM policy.'
    done
    cmp usr/lib/systemd/system/erm-phone-seat.service "$desktop/pinephone/system/erm-phone-seat.service" ||
        fail 'Stale ERM seat service.'
    cmp opt/erm-user/share/erm-desktop/greetd-erm.conf "$desktop/pinephone/greetd-erm.conf" ||
        fail 'Stale ERM phone greetd override.'
    cmp usr/bin/erm-phone-boot "$desktop/pinephone/erm-phone-boot" || fail 'Stale boot splash helper.'
    cmp usr/lib/systemd/system/erm-phone-key-inhibit.service "$desktop/pinephone/system/erm-phone-key-inhibit.service" ||
        fail 'Stale power key unit.'
    cmp .INSTALL "$desktop/pinephone/phone.install" || fail 'Stale ERM DM install hook.'
    for unit in erm-pinephone{,-home,-panel}.service; do
        cmp "usr/lib/systemd/user/$unit" "$desktop/pinephone/$unit" || fail "Stale $unit in ERM DM package."
    done
    install -m 644 "$package" "$dist/erm-pinephone-dm.pkg.tar.zst"
)
install -m 644 "$kit/README.md" "$dist/PINEPHONE.md"
bash "$kit/manifest.sh" "$dist" "$commit" "$version"
escript "$kit/verify_sources.escript" manifest "$dist" "$commit"
# The Docker feature publishes this same archive beside the individual files.
chmod 0644 "$dist"/*
bundle_dir="$source_dir/_build/pinephone"
mkdir -p "$bundle_dir"
bundle="$bundle_dir/damage-pinephone-aarch64.tar"
tar -C "$dist" --sort=name --owner=0 --group=0 --numeric-owner -cf "$tmp/phone.tar" \
    "${artifacts[@]}"
install -m 644 "$tmp/phone.tar" "$bundle"
digest=$(sha256sum "$bundle")
printf '%s  damage-pinephone-aarch64.tar\n' "${digest%% *}" > "$tmp/phone-tar.sha256"
install -m 644 "$tmp/phone-tar.sha256" "$bundle_dir/phone-tar.sha256"
printf '%s\n' "$digest"
for f in "$dist"/*; do install -m 644 "$f" "$out/"; done
printf 'PinePhone artifacts for %s in %s\n' "$commit" "$out"
