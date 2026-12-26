#!/bin/sh
# Isolated config/command tests; never builds or installs the real release.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
root=$(CDPATH= cd -- "$here/../../../.." && pwd -P)
python3 "$here/test_build.py" "$root"
python3 -B "$root/apps/erm/packaging/userspace/test_apitor_packaging.py"
python3 "$here/test_fpm_hooks.py" "$root"
if command -v zstd >/dev/null 2>&1; then
    python3 "$here/test_arch_nft.py"
else
    echo "SKIP Arch NFT staging fixtures: zstd unavailable."
fi
rebar=${REBAR3:-$(command -v rebar3 || true)}
if [ -z "$rebar" ] || ! command -v escript >/dev/null 2>&1; then
    echo 'SKIP real Rebar config merge: set REBAR3 and put Erlang/escript on PATH.'
    exit 0
fi
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT HUP INT TERM
escript "$here/profile_tests.escript" "$root" "$rebar" "$temporary" "${ERM_TEST_PKG_SOURCE:-}"
