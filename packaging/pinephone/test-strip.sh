#!/usr/bin/env bash
# Exercise the same staged-tree cleaner and cache audit as the ARM build.
set -euo pipefail
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
stage="$tmp/phone stage"
priv="$stage/lib/erm-test/priv"
mkdir -p "$priv"/{bin,__pycache__/sub,.pytest_cache} "$stage"/{erts-16/bin,releases} "$tmp/external"
printf '16 0.1.0\n' > "$stage/releases/start_erl.data"
printf '#!/usr/bin/env -S python3 -I\n' > "$priv/bin/worker"
printf '#! /opt/tools/python3.12 -s\n' > "$priv/bin/direct"
printf '#!/usr/bin/env --split-string="pypy3 -I"\r\n' > "$priv/bin/env"
printf '#!/bin/sh\necho "python examples"\n' > "$priv/bin/keep"
printf '#!/usr/bin/env escript\n' > "$priv/bin/otp"
printf 'data\n' > "$priv/python.svg"
printf 'outside\n' > "$tmp/external/main.py"
touch "$priv"/{ui.py,example.py.mustache,old.PYC,meta.pyi,tool.pyz,lib.cpython-312-aarch64-linux-gnu.so}
touch "$priv"/{__pycache__/sub/lock,.pytest_cache/CACHEDIR.TAG}
audit() { escript "$kit/strip_scripts.escript" "$1" "$stage"; }
reject() {
    if audit "$1" > "$tmp/error" 2>&1; then echo "Unexpected success: $1" >&2; exit 1; fi
    grep -Fq "$2" "$tmp/error"
}
reject check unexpected_python_artifact
[[ -f "$priv/ui.py" ]]
ln -s "$tmp/external" "$priv/link"
reject clean unsafe_or_missing_path
[[ -f "$priv/ui.py" && -f "$tmp/external/main.py" ]]
rm "$priv/link"
printf '#!/usr/bin/python3\n' > "$stage/erts-16/bin/unexpected"
reject clean unexpected_python_artifact
reject check unexpected_python_artifact
[[ -f "$priv/ui.py" && -f "$stage/erts-16/bin/unexpected" ]]
rm "$stage/erts-16/bin/unexpected"
audit clean
audit check
[[ $(find "$priv" -type f | wc -l) == 3 && ! -e "$priv/__pycache__" && ! -e "$priv/.pytest_cache" ]]
[[ -s "$priv/bin/keep" && -s "$priv/bin/otp" && -s "$priv/python.svg" ]]
printf '#!/usr/bin/env python3\n' > "$priv/bin/stale"
reject check unexpected_python_artifact
[[ -s "$priv/bin/stale" ]]
echo 'ok - staged helper cleanup and read-only cached release audit'
