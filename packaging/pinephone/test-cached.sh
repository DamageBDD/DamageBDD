#!/usr/bin/env bash
# Local test of the Manjaro AArch64 builder. Never builds, pulls or retags an image.
# Usage: bash packaging/pinephone/test-cached.sh [check|phone|smoke|release] [--local-head]
# smoke requires a compatible pair. It never rebuilds or packages releases.
# release runs the pinned v5 shell block against origin/develop. With
# --local-head it also requires develop to match the local commit.
set -euo pipefail
die() { printf 'pinephone: %s\n' "$*" >&2; exit 1; }
mode=${1:-check}
local_head=${2:-}
case "$mode" in check|phone|smoke|release) ;; *) die 'Use check, phone, smoke or release.' ;; esac
case ${PHONE_CACHE:-1} in 0|1) ;; *) die 'PHONE_CACHE must be 0 or 1.' ;; esac
[[ $mode != smoke || ${PHONE_CACHE:-1} == 1 ]] || die 'smoke requires PHONE_CACHE=1.'
[[ $# -le 2 && ( -z "$local_head" || "$local_head" == --local-head ) ]] || die 'Optional second argument is --local-head'
private=false
if [[ -n $local_head && $mode != release ]]; then private=true; fi
image=${IMAGE:-damagebdd/manjaro-arm-builder:aarch64-v5}
root=$(git rev-parse --show-toplevel)
cd "$root"
if [[ -n $local_head ]]; then
    changes=$(git status --porcelain=v1 --untracked-files=all -- packaging/pinephone apps/erm/packaging/desktop)
    if [[ -n $changes ]]; then
        printf '%s\n' "$changes" >&2
        die 'Commit your PinePhone packaging changes first. --local-head builds committed HEAD only.'
    fi
fi
inspect_builder() {
    docker image inspect --format '{{.Os}}/{{.Architecture}} {{.Id}}' "$1"
}
if ! info=$(inspect_builder "$image"); then
    # A private checkout supplies the new code even on a v4 toolchain.
    # Never select an older image for a publish rehearsal or an explicit IMAGE.
    if [[ $private != true || -n ${IMAGE:-} ]]; then
        die "No cached $image on this Docker daemon. Check the Docker context and image tag."
    fi
    image=damagebdd/manjaro-arm-builder:aarch64-v4
    info=$(inspect_builder "$image") || die 'No cached ARM v5 or v4 image for local testing.'
    echo 'No cached v5 image. Using cached v4 for this private --local-head run only.' >&2
fi
read -r platform image_id <<< "$info"
[[ $platform == linux/arm64 && $image_id =~ ^sha256:[0-9a-f]{64}$ ]] || die "Expected a linux/arm64 image. Found $info"
printf 'Cached %s (%s)\n' "$image" "$info"
mount_args=()
if [[ $mode != check && ${PHONE_CACHE:-1} == 1 ]]; then
    # The feature and rehearsal can have different working directories.
    # Only the full origin/develop build shares the publishing volume.
    volume="damage-pinephone-develop-${image_id#sha256:}"
    if [[ $private == true ]]; then
        namespace=$(printf '%s\0' "$root" local "$image_id" | sha256sum | cut -c1-24)
        volume="damage-pinephone-local-$namespace"
    fi
    printf 'Cache volume: %s\n' "$volume"
    # Let Docker populate the volume from the selected image's damage-owned cache.
    mount_args=(--mount "type=volume,src=$volume,dst=/home/damage/.cache"
                -e "PHONE_CACHE_IMAGE=$image_id")
fi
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
version=${PHONE_RELEASE:-auto}
if [[ -n $local_head ]]; then expected=$(git rev-parse --verify HEAD); fi
if [[ $private == true ]]; then
    version=${PHONE_RELEASE:-0.1.0}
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
    if [[ -n $expected ]]; then printf 'Requiring origin/develop at %s.\n' "$expected"; fi
    feature=features/devops/docker_build_manjaro_arm_aarch64.feature
    # Pin the exact reviewed v5 feature. No later IPFS or mint steps are executed.
    printf '%s  %s\n' 9ab12059686224eaa5bb7320c5b78111b73859581ecb71bffcca2aba6b8d1f81 "$feature" |
        sha256sum -c - || die 'Expected the cache-enabled v5 feature in this checkout.'
    awk '/^[[:space:]]*"""[[:space:]]*$/ {if (++n==2) exit; next}
         n==1 {sub(/^    /,""); print}
         END {if(n!=2) exit 1}' "$feature" > "$tmp/release.sh"
    sh -n "$tmp/release.sh"
    chmod 644 "$tmp/release.sh"
fi

payload=$(cat <<'INNER'
set -euo pipefail
cd /opt/workspace
[[ $(uname -m) == aarch64 && $(id -un) == damage && $EUID != 0 ]]
# Never leave source checkouts, OTP cookies or smoke-test state on the volume.
XDG_CACHE_HOME=$(mktemp -d /tmp/damage-cache.XXXXXXXX)
export XDG_CACHE_HOME
unset PHONE_CACHE_DIR REBAR_CACHE_DIR
# In release mode the exact feature script acquires the same lock itself.
if [[ $MODE != release && -n ${PHONE_CACHE_IMAGE:-} ]]; then
    export PHONE_CACHE_DIR="$HOME/.cache/pinephone-v1"
    export REBAR_CACHE_DIR="$PHONE_CACHE_DIR/rebar3"
    (umask 077; mkdir -p "$REBAR_CACHE_DIR" "$HOME/.cache/ccache")
    exec 8>>"$PHONE_CACHE_DIR/build.lock"
    flock -n 8 || { echo 'Another builder is using this PinePhone cache.' >&2; exit 75; }
    printf 'Rebar package cache: %s\n' "$REBAR_CACHE_DIR"
fi
if [[ $MODE != release && -n "$EXPECTED" ]]; then
    mkdir /tmp/phone-tree
    cd /tmp/phone-tree
    tar --no-same-owner -xf /tmp/source.tar
    git checkout --force --quiet --detach "$EXPECTED"
    [[ $(git rev-parse HEAD) == "$EXPECTED" ]]
else
    if [[ $(git rev-parse --is-shallow-repository) == true ]]; then
        git fetch --unshallow --tags origin develop
    else
        git fetch --tags origin develop
    fi
    git merge --ff-only FETCH_HEAD
    [[ $(git rev-parse HEAD) == "$(git rev-parse FETCH_HEAD)" ]]
    if [[ -n $EXPECTED && $(git rev-parse HEAD) != "$EXPECTED" ]]; then
        echo 'Local HEAD must be pushed to origin/develop for this rehearsal.' >&2
        exit 1
    fi
fi
git diff --exit-code HEAD -- .
git log -1 --oneline
test -s packaging/pinephone/setup/damage_phone_setup.erl &&
test -s packaging/pinephone/ui/erm_phone_dashboard.erl &&
test -s apps/erm/packaging/desktop/pinephone/build.sh || {
    echo 'This revision lacks PinePhone OTP setup, the GTKGS dashboard or ERM DM. Check HEAD and origin/develop.' >&2
    exit 1
}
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
    smoke)
        PHONE_COMMIT="$(git rev-parse HEAD)" PHONE_RELEASE="$VERSION" bash packaging/pinephone/build.sh smoke
        exit 0
        ;;
    phone)
        PHONE_COMMIT="$(git rev-parse HEAD)" PHONE_RELEASE="$VERSION" bash packaging/pinephone/build.sh build
        (cd _build/pinephone && test -s erm-pinephone-dm.pkg.tar.zst && sha256sum -c SHA256SUMS.pinephone)
        ;;
    release)
        # Reject a branch advance during the second fetch inside the feature.
        EXPECTED=$(git rev-parse HEAD)
        export EXPECTED
        /bin/sh /tmp/release.sh
        (cd _build/pkg/arch/damage/nft && sha256sum -c SHA256SUMS SHA256SUMS.pinephone phone-tar.sha256)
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
    "${mount_args[@]}" \
    -e "MODE=$mode" -e "EXPECTED=$expected" -e "VERSION=$version" \
    --entrypoint /bin/bash "$image_id" -c "$payload")
[[ "$cid" =~ ^[0-9a-f]{64}$ ]] || die 'Invalid Docker container ID'
if [[ $private == true ]]; then docker cp "$tmp/source.tar" "$cid:/tmp/source.tar"; fi
if [[ "$mode" == release ]]; then docker cp "$tmp/release.sh" "$cid:/tmp/release.sh"; fi
docker start -a "$cid" 2>&1 | tee "$out/build.log"
[[ $(docker inspect --format '{{.State.ExitCode}}' "$cid") == 0 ]] || die "Build failed. See $out/build.log"
if [[ "$mode" == phone || "$mode" == release ]]; then
    docker cp "$cid:/tmp/damage-pinephone-aarch64.tar" "$out/"
    docker cp "$cid:/tmp/phone-tar.sha256" "$out/"
    (cd "$out" && sha256sum -c phone-tar.sha256)
    tar -tf "$out/damage-pinephone-aarch64.tar" |
        awk '{print} $0 == "erm-pinephone-dm.pkg.tar.zst" {dm++} END {exit (dm != 1)}' ||
        die 'Expected exactly one erm-pinephone-dm.pkg.tar.zst in the PinePhone archive.'
    printf 'Verified local archive: %s/damage-pinephone-aarch64.tar\n' "$out"
fi
echo "Local $mode passed. No feature submission, IPFS upload or mint."
