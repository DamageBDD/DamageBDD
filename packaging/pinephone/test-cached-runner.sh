#!/usr/bin/env bash
# Check Docker CLI arguments, Git export and cleanup without a Docker daemon.
set -euo pipefail
kit=$(cd -- "$(dirname -- "$0")" && pwd -P)
w=$(mktemp -d /tmp/phone-runner.XXXXXXXX)
trap 'rm -rf -- "$w"' EXIT
unset "${!GIT_@}" IMAGE PHONE_RELEASE PHONE_CACHE IMAGE_ID START_EXIT STATUS_EXIT MISSING_IMAGE
export LC_ALL=C HOME="$w" TMPDIR="$w" PATH="$w/bin:/usr/bin:/bin" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$w/bin" "$w/repo/features/devops" "$w/repo/packaging/pinephone"
cd "$w/repo"
runner=packaging/pinephone/test-cached.sh
cp "$kit/test-cached.sh" "$runner"
cp "$kit/../../features/devops/docker_build_manjaro_arm_aarch64.feature" features/devops/
git init -q
echo committed > rebar.lock
git add .
git -c user.name=Test -c user.email=test@example.org commit -qm base
echo uncommitted > rebar.lock

cat > "$w/bin/docker" <<'MOCK'
#!/bin/bash
set -euo pipefail
echo "$1" >> "$HOME/actions"
case "$1" in
    image)
        echo "${!#}" >> "$HOME/images"
        [[ ${MISSING_IMAGE:-} != "${!#}" ]] || exit 1
        printf 'linux/arm64 sha256:%s\n' "${IMAGE_ID:-$(printf 'a%.0s' {1..64})}" ;;
    create)
        printf '%s\n' "$@" > "$HOME/args"
        for opt in --pull=never --network=host --cap-drop=ALL linux/arm64 damage; do
            [[ " $* " == *" $opt "* ]]
        done
        for arg in "$@"; do
            spec=${arg#--mount=}
            if [[ $spec == *type=volume* ]]; then
                [[ $spec =~ (^|,)(dst|target|destination)=/home/damage/\.cache(,|$) ]]
                [[ $spec =~ (^|,)(src|source)=([[:alnum:]_.-]+)(,|$) ]]
                echo "${BASH_REMATCH[3]}" >> "$HOME/volume"
            fi
        done
        printf '%s\n' "${!#}" > "$HOME/payload"
        bash -n "$HOME/payload"
        printf '%064d\n' 1 ;;
    cp)
        case "$3" in
            *:/tmp/source.tar)
                echo 'source' >> "$HOME/actions"
                tree=$(mktemp -d)
                tar -xf "$2" -C "$tree"
                git -C "$tree" checkout -q --detach "$(git rev-parse HEAD)"
                grep -qx committed "$tree/rebar.lock"
                [[ -z $(git -C "$tree" remote) ]] ;;
            *:/tmp/release.sh)
                sh -n "$2"
                grep -Fq 'test -s packaging/pinephone/setup/damage_phone_setup.erl' "$2"
                grep -Fq 'test -s packaging/pinephone/ui/erm_phone_dashboard.erl' "$2"
                grep -Fq 'test -s apps/erm/packaging/desktop/pinephone/build.sh' "$2"
                grep -Fq 'test -s erm-pinephone-dm.pkg.tar.zst' "$2"
                grep -Fq 'sha256sum damage-pinephone-aarch64.tar > phone-tar.sha256' "$2"
                echo 'rehearsal' >> "$HOME/actions" ;;
            */) echo "${2##*/}" >> "$HOME/exports"; cp "$HOME/${2##*/}" "$3" ;;
            *) exit 88 ;;
        esac ;;
    start) exit "${START_EXIT:-0}" ;;
    inspect) echo "${STATUS_EXIT:-0}" ;;
    rm) exit 0 ;;
    *) exit 89 ;;
esac
MOCK
chmod 700 "$w/bin/docker"
archive() {
    tar -C "$w" -cf "$w/damage-pinephone-aarch64.tar" erm-phone-aarch64.run "$@"
    (cd "$w" && sha256sum damage-pinephone-aarch64.tar > phone-tar.sha256)
}
echo installer > "$w/erm-phone-aarch64.run"
echo dm > "$w/erm-pinephone-dm.pkg.tar.zst"
archive erm-pinephone-dm.pkg.tar.zst

attempt() {
    local expected=$1 rc=ok
    shift
    : > "$w/actions"; : > "$w/volume"; : > "$w/exports"; : > "$w/images"
    bash "$runner" "$@" > "$w/log" 2>&1 || rc=failed
    if [[ $rc != "$expected" || $(tail -1 "$w/actions") != rm ]]; then
        cat "$w/log" "$w/actions" >&2
        echo "Unexpected result for $*" >&2
        exit 1
    fi
    volume=$(cat "$w/volume")
}
reject_early() {
    : > "$w/actions"; : > "$w/images"
    if bash "$runner" "$@" > "$w/log" 2>&1; then exit 1; fi
    if grep -Fxq create "$w/actions"; then exit 1; fi
}
pending=packaging/pinephone/new-file.erl
echo 'pending' > "$pending"
reject_early phone --local-head
grep -Fq 'Commit your PinePhone packaging changes first' "$w/log"
git add "$pending"
reject_early release --local-head
[[ ! -s $w/actions ]]
git restore --staged "$pending"
rm "$pending"
mkdir -p apps/erm/packaging/desktop/pinephone
echo 'pending' > apps/erm/packaging/desktop/pinephone/build.sh
reject_early phone --local-head
grep -Fq 'Commit your PinePhone packaging changes first' "$w/log"
rm apps/erm/packaging/desktop/pinephone/build.sh
echo '# modified' >> "$runner"
reject_early smoke --local-head
[[ ! -s $w/actions ]]
git restore "$runner"
echo 'ok - no local builds with staged, modified or untracked phone packaging changes'
v5=damagebdd/manjaro-arm-builder:aarch64-v5
v4=damagebdd/manjaro-arm-builder:aarch64-v4
for mode in phone smoke check; do
    MISSING_IMAGE=$v5 attempt ok "$mode" --local-head
    [[ $(cat "$w/images") == "$v5"$'\n'"$v4" ]]
    grep -Fq 'Using cached v4' "$w/log"
done
MISSING_IMAGE=$v5 IMAGE=$v5 reject_early phone --local-head
[[ $(cat "$w/images") == "$v5" ]]
MISSING_IMAGE=$v5 reject_early phone
[[ $(cat "$w/images") == "$v5" ]]
MISSING_IMAGE=$v5 reject_early release --local-head
[[ $(cat "$w/images") == "$v5" ]]
echo 'ok - the v4 fallback is private to local checks and never overrides an explicit image'
attempt ok check --local-head
[[ $(cat "$w/images") == "$v5" ]]
grep -Fq 'test -s packaging/pinephone/setup/damage_phone_setup.erl' "$w/payload"
grep -Fq 'test -s packaging/pinephone/ui/erm_phone_dashboard.erl' "$w/payload"
grep -Fq 'test -s apps/erm/packaging/desktop/pinephone/build.sh' "$w/payload"
[[ -z $volume && ! -s $w/exports ]]
attempt ok phone --local-head
local_volume=$volume
[[ -n $volume && $volume != *$'\n'* && -s $w/exports ]]
git -c user.name=Test -c user.email=test@example.org commit -qm retry --allow-empty
attempt ok phone --local-head
[[ $volume == "$local_volume" ]]
attempt ok smoke --local-head
[[ $volume == "$local_volume" && ! -s $w/exports ]]
grep -Fq 'flock -n 8' "$w/payload"
grep -Fq 'export REBAR_CACHE_DIR="$PHONE_CACHE_DIR/rebar3"' "$w/payload"
grep -Fq 'bash packaging/pinephone/build.sh smoke' "$w/payload"
if PHONE_CACHE=0 bash "$runner" smoke --local-head > "$w/log" 2>&1; then exit 1; fi
grep -Fq 'smoke requires PHONE_CACHE=1' "$w/log"
IMAGE_ID=$(printf 'b%.0s' {1..64}) attempt ok phone --local-head
[[ -n $volume && $volume != "$local_volume" ]]
attempt ok phone
shared=damage-pinephone-develop-$(printf 'a%.0s' {1..64})
[[ $volume == "$shared" && $volume != "$local_volume" ]]
grep -Fxq 'VERSION=auto' "$w/args"
attempt ok smoke
[[ $volume == "$shared" && ! -s $w/exports ]]
attempt ok release
[[ $volume == "$shared" ]]
attempt ok release --local-head
[[ $volume == "$shared" ]]
grep -Fxq "EXPECTED=$(git rev-parse HEAD)" "$w/args"
grep -Fxq rehearsal "$w/actions"
if grep -Fxq source "$w/actions"; then exit 1; fi
IMAGE_ID=$(printf 'b%.0s' {1..64}) attempt ok release
[[ $volume == damage-pinephone-develop-$(printf 'b%.0s' {1..64}) ]]
PHONE_CACHE=0 attempt ok release
[[ -z $volume ]]
echo 'ok - rehearsal and develop share the feature volume, without exporting a local checkout'
PHONE_CACHE=0 attempt ok phone --local-head
[[ -z $volume ]]
echo 'ok - cache identity, isolation, bypass and smoke-only output'
START_EXIT=1 attempt failed phone --local-head
[[ ! -s $w/exports ]]
STATUS_EXIT=1 attempt failed smoke --local-head
[[ ! -s $w/exports ]]
archive
attempt failed phone --local-head
grep -Fq 'Expected exactly one erm-pinephone-dm.pkg.tar.zst' "$w/log"
archive erm-pinephone-dm.pkg.tar.zst erm-pinephone-dm.pkg.tar.zst
attempt failed release
grep -Fq 'Expected exactly one erm-pinephone-dm.pkg.tar.zst' "$w/log"
echo 'ok - reject checksummed archives with a missing or duplicate DM package'
archive erm-pinephone-dm.pkg.tar.zst
echo corrupt >> "$w/damage-pinephone-aarch64.tar"
attempt failed phone --local-head
grep -q 'FAILED' "$w/log"
rm "$w/phone-tar.sha256"
attempt failed phone --local-head
grep -Fxq phone-tar.sha256 "$w/exports"
echo 'ok - start, build and checksum failures propagate and containers are removed'
