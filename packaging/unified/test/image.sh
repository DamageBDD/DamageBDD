#!/usr/bin/env bash
set -euo pipefail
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
check() { python3 "$kit/check-image.py" "$tmp"; }
reject() { if check >/dev/null 2>&1; then echo "Accepted $1" >&2; exit 1; fi; }
check
case $(uname -m) in
    x86_64) machine='\267' ;;
    aarch64) machine='\076' ;;
esac
cp /bin/true "$gtk/stale.so"
printf '%b' "$machine" | dd of="$gtk/stale.so" bs=1 seek=18 conv=notrunc status=none
reject wrong-architecture
rm "$gtk/stale.so"
touch "$d/.erlang.cookie"
reject private-cookie
rm "$d/.erlang.cookie"
ln -s /bin/true "$gtk/external"
reject external-link
echo 'Native ABI and release isolation checks passed.'
