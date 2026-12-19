#!/usr/bin/env bash
set -euo pipefail
umask 077
[[ $EUID != 0 ]] || { echo 'Run this as the phone user.' >&2; exit 64; }
[[ $(uname -sm) == 'Linux aarch64' && $(getconf LONG_BIT) == 64 ]] ||
    { echo 'This release is for Arch Linux ARM or Manjaro ARM on a 64-bit PinePhone.' >&2; exit 64; }
[[ $# == 0 ]] || { echo 'Run this installer without arguments.' >&2; exit 64; }
# The appended archive is read from this file, never from the shell's stdin.
cache=${XDG_CACHE_HOME:-$HOME/.cache}/erm-phone
mkdir -p "$cache"
stage=$(mktemp -d "$cache/install.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
line=$(LC_ALL=C awk '/^__PHONE_ARCHIVE__$/ {print NR+1; exit}' "$0")
[[ $line =~ ^[0-9]+$ ]] || exit 65
tail -n +"$line" -- "$0" > "$stage/bundle.tar.zst"
printf '%s  %s\n' '@DIGEST@' "$stage/bundle.tar.zst" | sha256sum --check --quiet - ||
    { echo 'Archive verification failed.' >&2; exit 65; }
tar --zstd --no-same-owner -xf "$stage/bundle.tar.zst" -C "$stage"
bash "$stage/erm-phone/install.sh"
exit 0
__PHONE_ARCHIVE__
