#!/usr/bin/env bash
# Local test of the Manjaro AArch64 builder. Never builds, pulls or retags an image.
# Usage: bash packaging/pinephone/test-cached.sh [check|phone|release] [--local-head]
# check and phone accept --local-head for committed changes that are not pushed.
# release runs only the known v4 shell block against origin/develop.
set -euo pipefail
die() { printf 'pinephone: %s\n' "$*" >&2; exit 1; }
mode=${1:-check}
local_head=${2:-}
case "$mode" in check|phone|release) ;; *) die 'Use check, phone or release.' ;; esac
[[ $# -le 2 && ( -z "$local_head" || "$local_head" == --local-head ) ]] || die 'Optional second argument is --local-head'
[[ "$mode" != release || -z "$local_head" ]] || die 'release tests origin/develop like the feature. Use phone --local-head for local commits.'
image=${IMAGE:-damagebdd/manjaro-arm-builder:aarch64-v4}
root=$(git rev-parse --show-toplevel)
cd "$root"
info=$(docker image inspect --format '{{.Os}}/{{.Architecture}} {{.Id}}' "$image") ||
    die "No cached $image on this Docker daemon. Use the host and Docker context that ran the build."
read -r platform image_id <<< "$info"
[[ $platform == linux/arm64 && "$image_id" == sha256:* ]] || die "Expected a linux/arm64 image. Found $info"
printf 'Cached %s (%s)\n' "$image" "$info"
umask 077
mkdir -p _build/pinephone-local
out=$(mktemp -d "$root/_build/pinephone-local/$mode.XXXXXXXX")
tmp=$(mktemp -d)
cid=''
cleanup() {
    if [[ -n "$cid" ]]; then docker rm -f "$cid" >/dev/null 2>&1 || true; fi
    rm -rf -- "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'Log: %s/build.log\n' "$out"

expected=''
if [[ -n "$local_head" ]]; then
    expected=$(git rev-parse --verify HEAD)
    printf 'Using committed local HEAD %s. Uncommitted edits are excluded.\n' "$expected"
    git clone -q --no-local --depth=1 --no-tags --no-checkout --template= -- "$root" "$tmp/tree"
    [[ $(git -C "$tmp/tree" rev-parse HEAD) == "$expected" ]] || die 'HEAD changed while preparing the checkout.'
    git -C "$tmp/tree" remote remove origin
    rm -rf -- "$tmp/tree/.git/logs" "$tmp/tree/.git/refs/remotes"
    printf '[core]\n\tbare = false\n\trepositoryformatversion = 0\n' > "$tmp/tree/.git/config"
    tar -C "$tmp/tree" -cf "$tmp/source.tar" .git
    chmod 644 "$tmp/source.tar"
fi

if [[ "$mode" == release ]]; then
    feature=features/devops/docker_build_manjaro_arm_aarch64.feature
    # Pin the exact reviewed v4 feature. No later IPFS or mint steps are executed.
    printf '%s  %s\n' ffb44bd93a72856f6f1c3a480864230c22b9f98633c0379c9edbab2b47a45c46 "$feature" |
        sha256sum -c - || die 'Expected the original v4 feature in this checkout.'
    awk '/^[[:space:]]*"""[[:space:]]*$/ {if (++n==2) exit; next}
         n==1 {sub(/^    /,""); print}
         END {if(n!=2) exit 1}' "$feature" > "$tmp/release.sh"
    sh -n "$tmp/release.sh"
    chmod 644 "$tmp/release.sh"
fi

payload=$(cat <<'INNER'
set -euo pipefail
cd /opt/workspace
export XDG_CACHE_HOME=$(mktemp -d /tmp/damage-cache.XXXXXXXX)
[[ $(uname -m) == aarch64 && $(id -un) == damage && $EUID != 0 ]]
if [[ -n "$EXPECTED" ]]; then
    mkdir /tmp/phone-tree
    cd /tmp/phone-tree
    tar --no-same-owner -xf /tmp/source.tar
    git checkout --force --quiet --detach "$EXPECTED"
    [[ $(git rev-parse HEAD) == "$EXPECTED" ]]
else
    git fetch --tags origin develop
    git merge --ff-only FETCH_HEAD
    [[ $(git rev-parse HEAD) == "$(git rev-parse FETCH_HEAD)" ]]
fi
git diff --exit-code HEAD -- .
git log -1 --oneline
test -s rebar.lock
# Run rebar version outside the umbrella to avoid loading plugins before the probe.
(cd "$HOME" && damage-builder-check)
bash packaging/pinephone/build.sh check-source
# Exercise the actual checkout before compiling dependencies or a full release.
bash packaging/pinephone/test.sh .
bash apps/erm/test/gtk_only/run.sh
sh bin/check-beam-sources.sh
bash packaging/pinephone/build.sh check
case "$MODE" in
    check) exit 0 ;;
    phone)
        PHONE_COMMIT="$(git rev-parse HEAD)" PHONE_RELEASE="$VERSION" bash packaging/pinephone/build.sh build
        (cd _build/pinephone && sha256sum -c SHA256SUMS.pinephone)
        ;;
    release)
        /bin/sh /tmp/release.sh
        (cd _build/pkg/arch/damage/nft && sha256sum -c SHA256SUMS && sha256sum -c SHA256SUMS.pinephone)
        ;;
esac
cd _build/pinephone
test -s damage-pinephone-aarch64.tar
sha256sum damage-pinephone-aarch64.tar > /tmp/phone-tar.sha256
mv damage-pinephone-aarch64.tar /tmp/damage-pinephone-aarch64.tar
INNER
)
cid=$(docker create --pull=never --platform linux/arm64 --network=host \
    --user damage --cap-drop=ALL --security-opt=no-new-privileges:true -w /opt/workspace \
    -e "MODE=$mode" -e "EXPECTED=$expected" -e "VERSION=${PHONE_RELEASE:-0.1.0}" \
    --entrypoint /bin/bash "$image_id" -c "$payload")
[[ "$cid" =~ ^[0-9a-f]{64}$ ]] || die 'Invalid Docker container ID'
if [[ -n "$expected" ]]; then docker cp "$tmp/source.tar" "$cid:/tmp/source.tar"; fi
if [[ "$mode" == release ]]; then docker cp "$tmp/release.sh" "$cid:/tmp/release.sh"; fi
docker start -a "$cid" 2>&1 | tee "$out/build.log"
[[ $(docker inspect --format '{{.State.ExitCode}}' "$cid") == 0 ]] || die "Build failed. See $out/build.log"
if [[ "$mode" == phone || "$mode" == release ]]; then
    docker cp "$cid:/tmp/damage-pinephone-aarch64.tar" "$out/"
    docker cp "$cid:/tmp/phone-tar.sha256" "$out/"
    (cd "$out" && sha256sum -c phone-tar.sha256 && tar -tf damage-pinephone-aarch64.tar)
    printf 'Verified local archive: %s/damage-pinephone-aarch64.tar\n' "$out"
fi
echo "Local $mode passed. No feature submission, IPFS upload or mint."
