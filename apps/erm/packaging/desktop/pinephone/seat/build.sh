#!/usr/bin/env bash
# Always build both paths, including when reusing the Erlang release.
set -euo pipefail
umask 022
dest=$1
here=$(cd "$(dirname "$0")" && pwd -P)
bin=$dest/opt/erm-user/bin
share=$dest/opt/erm-user/share/erm-desktop/seat
mkdir -p "$bin"
cd "$here"
cc -std=c11 -O2 -Wall -Wextra -Werror start.c broker.c peer.c -o "$bin/erm-phone-seat" \
    $(pkg-config --cflags --libs xau xext cairo-xlib x11 libsystemd)
cc -std=c11 -O2 -Wall -Wextra -Werror display.c -o "$bin/erm-phone-display"
install -Dm644 -t "$share" greetd.toml greetd-erm.conf pam_env.conf
install -Dm644 erm-seat.sysusers "$dest/usr/lib/sysusers.d/erm-seat.conf"
install -Dm644 -t "$dest/usr/lib/systemd/system/" ../system/erm-phone-seat.service
for role in greeter user; do
    install -Dm644 "erm-phone-$role.pam" "$dest/usr/lib/pam.d/erm-phone-$role"
done
(cd "$dest" && sha256sum opt/erm-user/bin/erm-phone-{seat,display} \
    opt/erm-user/share/erm-desktop/seat/{greetd.toml,greetd-erm.conf,pam_env.conf} \
    usr/lib/{pam.d/erm-phone-{greeter,user},sysusers.d/erm-seat.conf,systemd/system/erm-phone-seat.service}) \
    > "$share/seat.sha256"
