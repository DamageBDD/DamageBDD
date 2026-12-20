#!/usr/bin/env bash
# Generate both formats at package time, even when the OTP release is cached.
set -euo pipefail
umask 022
[[ $# == 1 && -n $1 ]] || { echo "Usage: $0 DESTROOT" >&2; exit 2; }
here=$(cd -- "$(dirname -- "$0")" && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cc -std=c11 -O2 -Wall -Wextra -Werror "$here/artwork.c" -o "$work/artwork" \
    $(pkg-config --cflags --libs cairo)
(cd "$work" && ./artwork)
install -Dm644 "$work/erm.bmp" "$1/usr/share/erm-pinephone/erm.bmp"
install -Dm644 -t "$1/usr/share/plymouth/themes/erm-pinephone" \
    "$work/logo.png" "$here/erm-pinephone.plymouth" "$here/erm-pinephone.script"
cc -std=c11 -O2 -Wall -Wextra -Werror "$here/console.c" -o "$work/erm-phone-console" \
    $(pkg-config --cflags --libs cairo)
cc -std=c11 -O2 -Wall -Wextra -Werror "$here/cover.c" -o "$work/erm-phone-cover" \
    $(pkg-config --cflags --libs cairo-xlib x11 xcb-composite x11-xcb xcb-screensaver)
install -Dm755 -t "$1/opt/erm-user/bin" "$work/erm-phone-console" "$work/erm-phone-cover"
