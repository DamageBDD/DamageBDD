#!/bin/sh
# Build a complete standalone ERM desktop release, archive or native package.
set -eu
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
export ERM_USERSPACE_BUILD=1
ERM_USERSPACE_ACTION=$action
REBAR_CONFIG="$root/apps/erm/packaging/userspace/build.config.script"
export ERM_USERSPACE_ACTION REBAR_CONFIG
if [ "$action" = pkg ]; then
    command -v fpm >/dev/null 2>&1 || { echo 'Native packages require fpm on PATH.' >&2; exit 69; }
    ERM_USERSPACE_RELEASE=erm-user
    export ERM_USERSPACE_RELEASE
    exec rebar3 as prod,erm_user,erm_pkg pkg gen "$@" --fpm
fi
ERM_USERSPACE_RELEASE=erm_user
export ERM_USERSPACE_RELEASE
# Rebar's tar provider assembles and archives internally, without release
# shell hooks. The post-release hook creates tar only after desktop staging.
exec rebar3 as prod,erm_user release -n erm_user
