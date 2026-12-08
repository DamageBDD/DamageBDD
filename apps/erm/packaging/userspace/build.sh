#!/bin/sh
# Build a complete standalone ERM desktop release, archive or native package.
set -eu
# ERM's graphical runtime deliberately uses 0077 for private runtime data.
# Build outputs are a shared immutable package for the greeter and desktop
# users; give new artifacts public read/search permissions in this process.
umask 022
usage() {
    echo 'usage: build.sh [release|tar]' >&2
    echo '       build.sh pkg --target arch|deb|rpm [--version VERSION] [--arch ARCH] [--out DIRECTORY]' >&2
}
validate_package_args() {
    target_seen=0
    while [ "$#" -gt 0 ]; do
        option=$1
        case "$option" in
            --target|-t|--version|-v|--arch|-a|--out|-o)
                [ "$#" -ge 2 ] && [ -n "$2" ] || { usage; return 64; }
                case "$2" in -*) usage; return 64 ;; esac
                if [ "$option" = --target ] || [ "$option" = -t ]; then
                    [ "$target_seen" = 0 ] || { usage; return 64; }
                    case "$2" in arch|deb|rpm) target_seen=1 ;; *) usage; return 64 ;; esac
                fi
                shift 2
                ;;
            *) usage; return 64 ;;
        esac
    done
    [ "$target_seen" = 1 ] || { usage; return 64; }
}
action=${1:-release}
[ "$#" -eq 0 ] || shift
case "$action" in
    release|tar) [ "$#" -eq 0 ] || { usage; exit 64; } ;;
    pkg) validate_package_args "$@" ;;
    -h|--help|help) usage; exit 0 ;;
    *) usage; exit 64 ;;
esac
script=$(readlink -f -- "$0")
root=$(CDPATH= cd -- "$(dirname -- "$script")/../../../.." && pwd -P)
cd "$root"
[ -f rebar.config ] && [ -d apps/erm_user ] || {
    echo 'Build from the full repository with its existing apps/erm_user application and rebar.config.' >&2
    echo 'The apps/erm archive alone is insufficient to build the standalone release.' >&2
    exit 66
}
for config in config/erm-user.sys.config config/erm-user.vm.args; do
    [ -f "$config" ] || { printf 'Missing parent release configuration: %s\n' "$config" >&2; exit 66; }
done
# Use one development OTP for Rebar and its child build tools. The helper also
# works for ordinary repository commands, such as rebar3.sh shell.
build_rebar="$root/apps/erm/packaging/userspace/rebar3.sh"
export ERM_USERSPACE_BUILD=1
ERM_USERSPACE_ACTION=$action
REBAR_CONFIG="$root/apps/erm/packaging/userspace/build.config.script"
export ERM_USERSPACE_ACTION REBAR_CONFIG
if [ "$action" = pkg ]; then
    erm_fpm=$(command -v fpm 2>/dev/null) || { echo 'Native packages require fpm on PATH.' >&2; exit 69; }
    # rebar3_pkg forwards after-install only. FPM's pacman backend emits no
    # post_upgrade function without an explicit after-upgrade script. Keep
    # this compatibility adapter local to the ERM package build, and resolve
    # the actual FPM executable before adding the adapter to PATH.
    ERM_PKG_REAL_FPM=$(readlink -f -- "$erm_fpm")
    erm_fpm_adapter="$root/apps/erm/packaging/userspace/pkg-bin/fpm"
    [ -x "$erm_fpm_adapter" ] || { printf 'Missing ERM FPM adapter: %s\n' "$erm_fpm_adapter" >&2; exit 66; }
    [ "$ERM_PKG_REAL_FPM" != "$erm_fpm_adapter" ] || { echo 'ERM package build needs the original FPM executable on PATH.' >&2; exit 69; }
    PATH="$(dirname -- "$erm_fpm_adapter"):$PATH"
    export ERM_PKG_REAL_FPM PATH
    ERM_USERSPACE_RELEASE=erm-user
    export ERM_USERSPACE_RELEASE
    exec "$build_rebar" as prod,erm_user,erm_pkg pkg gen "$@" --fpm
fi
ERM_USERSPACE_RELEASE=erm_user
export ERM_USERSPACE_RELEASE
# Rebar's tar provider assembles and archives internally, without release
# shell hooks. The post-release hook creates tar only after desktop staging.
exec "$build_rebar" as prod,erm_user release -n erm_user
