#!/usr/bin/env bash
set -euo pipefail
umask 022
kit=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for role in damage erm-user; do
    d=$tmp/opt/$role
    mkdir -p "$d"/{releases,erts-1/bin}
    echo '1 1' > "$d/releases/start_erl.data"
    for binary in erlexec beam.smp; do cp /bin/true "$d/erts-1/bin/$binary"; done
done
gtk=$d/lib/erm-1/priv/bin
mkdir -p "$gtk"
cp /bin/true "$gtk/gtknode4"
app=$kit/../../apps/erm
share=$d/share/erm-desktop
policy=$tmp/usr/share/polkit-1/actions/org.damagebdd.erm.apitor.policy
entry=$tmp/usr/share/applications/erm-robotics.desktop
mkdir -p "$share" "${entry%/*}"
# Git may have checked out the launcher as 0600 or 0640 before this
# script set its umask. Match the production stager's explicit modes.
install -Dm644 "$app/packaging/desktop/${policy##*/}" "$policy"
install -m644 "$policy" "$app/priv/applications/${entry##*/}" "$share/"
ln -sr "$share/${entry##*/}" "$entry"
helper=$gtk/erm_apitor
APITOR_BINDIR="$gtk" make -C "$app/c_src/apitor" all
check() { python3 "$kit/check-image.py" "$tmp"; }
reject() { if check >/dev/null 2>&1; then echo "Accepted $1" >&2; exit 1; fi; }
check
chmod 0600 "$share/${entry##*/}"
reject private-launcher
chmod 0664 "$share/${entry##*/}"
reject group-writable-launcher
chmod 0644 "$share/${entry##*/}"
check
# Only a production helper in the desktop application may open the system bus.
mv "$helper" "$tmp/worker"
reject missing-helper
cp /bin/true "$helper"
reject unrelated-binary
cp "$tmp/worker" "$helper"
chmod 0644 "$helper"
reject disabled-helper
chmod 0755 "$helper"
printf 'DBUS_SESSION_BUS_ADDRESS' >> "$helper"
reject test-bus-build
cp "$tmp/worker" "$helper"
cp "$helper" "$d/erm_apitor"
reject duplicate-helper
mv "$d/erm_apitor" "$tmp/opt/damage/erm_apitor"
reject helper-in-service
rm "$tmp/opt/damage/erm_apitor"
rm "$entry"
reject missing-menu
ln -s /bin/true "$entry"
reject external-menu
ln -srf "$share/${entry##*/}" "$entry"
sed -i 's/^Exec=.*/Exec=erm chat/' "$share/${entry##*/}"
reject wrong-command
install -m644 "$app/priv/applications/${entry##*/}" "$share/"
rm "$policy"
reject missing-policy
ln -sr "$share/${policy##*/}" "$policy"
reject linked-policy
rm "$policy"
install -m644 "$share/${policy##*/}" "$policy"
sed -i 's/>auth_admin</>auth_admin_keep</' "$policy"
reject changed-policy
install -m644 "$policy" "$share/"
reject retained-approval
install -m644 "$app/packaging/desktop/${policy##*/}" "$policy"
install -m644 "$policy" "$share/"
check
case $(uname -m) in
    x86_64) machine='\267' ;;
    aarch64) machine='\076' ;;
esac
printf '%b' "$machine" | dd of="$helper" bs=1 seek=18 conv=notrunc status=none
reject wrong-architecture
cp "$tmp/worker" "$helper"
check
touch "$d/.erlang.cookie"
reject private-cookie
rm "$d/.erlang.cookie"
ln -s /bin/true "$gtk/external"
reject external-link
echo 'Native ABI, ECAI Robotics Lab and release isolation checks passed.'
