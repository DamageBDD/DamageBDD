#!/usr/bin/env bash
# Host checks run on a normal account. The staged check uses the bundled
# ERTS and the shipped wallet entry point, in disposable private state.
set -euo pipefail
umask 077
ulimit -c 0
kit=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
[[ $EUID != 0 ]] || exit 64
tmp=$(mktemp -d /tmp/pp-owner.XXXXXXXX)
trap 'rm -rf -- "$tmp"' EXIT
bash -n "$kit/node/damage-phone-setup"
erlc -Werror -o "$tmp" "$kit/setup/damage_phone_setup.erl"
escript "$kit/node/test_setup.escript" "$tmp" "$kit" "$@"
if (( $# == 0 )); then exit 0; fi
root=$(realpath "$1")
launcher=$(realpath "$2")
cmp "$launcher" "$kit/node/damage-phone-setup"
# Relocate just the root of the installed launcher, then exercise its clean boot.
# Do not use a target-side prefix override, including during privileged setup.
escaped=$(printf '%q' "$root" | sed 's/[\\&|]/\\&/g')
sed "s|^root=/opt/damage-pinephone$|root=$escaped|" "$launcher" > "$tmp/start"
bash -p "$tmp/start" --version | grep -F 'damage-phone-setup Erlang v1 / automatic wallet / GTKGS bridge'
read -r erts vsn _ < "$root/releases/start_erl.data" || :
bin="$root/erts-$erts/bin"
home="$tmp/home"
mkdir -m 700 "$home"
sed "s|/var/lib/damage-pinephone|$home|g" "$kit/config/sys.config" > "$tmp/sys.config"
wallet() {
    env -i PATH=/usr/bin:/bin HOME="$home" SHELL=/bin/bash LANG=C.UTF-8 \
        ROOTDIR="$root" BINDIR="$bin" EMU=beam PROGNAME=erl ERL_CRASH_DUMP=/dev/null \
        timeout -k 5s 150s "$bin/erlexec" +S 1:1 +A 1 +SDio 1 -noshell -start_epmd false \
        -boot "$root/releases/$vsn/start_clean" -boot_var ERTS_LIB_DIR "$root/lib" \
        -boot_var SYSTEM_LIB_DIR "$root/lib" -pa "$root"/lib/*/ebin \
        -config "$tmp/sys.config" -s damage_phone_setup wallet -extra "$1"
}
status=0
printf 'weak\n' | wallet create || status=$?
[[ $status == 65 && ! -e "$home/keys/damage.key" ]]
set +x
pass="  Sample9!$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')  "
account=$(printf '%s\n' "$pass" | wallet create)
[[ $account =~ ^ak_[a-zA-Z0-9]{36,50}$ ]]
key="$home/keys/damage.key"
[[ $(stat -c '%a:%u' "$key") == "600:$UID" ]]
before=$(sha256sum "$key")
status=0
printf '%s\n' "$pass" | wallet create || status=$?
[[ $status == 66 ]]
status=0
printf 'wrong\n' | wallet resume || status=$?
[[ $status == 67 ]]
[[ $(printf '%s\n' "$pass" | wallet resume) == "$account" ]]
unset pass
[[ $(sha256sum "$key") == "$before" ]]
echo 'Bundled OTP created and reopened a disposable encrypted wallet. Reinitialization and wrong password rejected.'
