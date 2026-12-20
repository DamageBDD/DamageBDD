# The runner or feature holds build.lock across Rebar, snapshots and both boots.
phone_cache_validate() {
    [[ ${PHONE_CACHE_IMAGE:-} =~ ^sha256:[0-9a-f]{64}$ ]] || fail 'Missing immutable builder image ID.'
    [[ -d $PHONE_CACHE_DIR && -O $PHONE_CACHE_DIR && -w $PHONE_CACHE_DIR ]] ||
        fail 'The phone cache must be owned by the builder.'
}

# Relx and the application version provider consult tags and history.
phone_cache_git_key() {
    {
        git describe --always --long
        git describe --always --long --tags
        git rev-parse --is-shallow-repository
        git rev-list --count HEAD
        git tag --points-at HEAD
    } | sha256sum | cut -d' ' -f1
}

# Match relx's {damage, git} in the pinned Rebar 3.28.1 builder. The
# publishing feature always reads the real .rel, even on a cache hit.
phone_git_version() {
    local tag count vsn
    if ! tag=$(git describe --tags --abbrev=0 2>/dev/null); then
        echo 0.0.0
        return
    fi
    vsn=${tag#v}
    count=$(git rev-list --count "refs/tags/$tag..HEAD")
    if [[ $count != 0 ]]; then vsn+="+build.$count.ref$(git log -1 --format=%h)"; fi
    printf '%s\n' "$vsn"
}

phone_cache_keys() {
    phone_cache_validate
    # Image ID covers the complete OTP, Rebar and native toolchain. Preserve
    # compiled external dependencies across changes to application sources.
    deps_key=$({
        printf '%s\0' "$PHONE_CACHE_IMAGE" "$CFLAGS" "$CXXFLAGS" "$ERM_NATIVE_VOICE" "$ERM_SHARE_BRIDGE"
        git ls-files --stage -z -- 'rebar.*' 'apps/*/rebar.*' apps/erm/packaging/userspace/rebar3.sh \
            packaging/pinephone/build.config.script
    } | sha256sum | cut -d' ' -f1)
    # Only inputs installed or exercised AFTER compiling may differ for a
    # smoke-only retry. Keep the overlays, bridge source and UI in the key.
    release_key=$({
        printf '%s\0' "$deps_key" "$version"
        git ls-files --stage -z -- . \
            ':(exclude)packaging/pinephone/node/**' \
            ':(exclude)packaging/pinephone/session/**' \
            ':(exclude)packaging/pinephone/config/sys.config' \
            ':(exclude)packaging/pinephone/bridge/smoke.escript' \
            ':(exclude)packaging/pinephone/bridge/test/**' \
            ':(exclude)packaging/pinephone/test*.sh' \
            ':(exclude)packaging/pinephone/README.md'
    } | sha256sum | cut -d' ' -f1)
    git_key=$(phone_cache_git_key)
}

# Keep one snapshot of each kind. A kill between renames leaves a checksum
# mismatch, hence a miss.
phone_cache_save() {
    local kind=$1 base="$PHONE_CACHE_DIR/$1" key=$2 dir=$3 digest
    shift 3
    tar -C "$dir" -cf "$base.tar.next" -- "$@"
    digest=$(sha256sum < "$base.tar.next")
    printf '%s %s %s %s %s\n' "$key" "$commit" "$git_key" "${digest%% *}" "${version:-}" > "$base.meta.next"
    mv -fT "$base.tar.next" "$base.tar"
    mv -fT "$base.meta.next" "$base.meta"
    echo "PinePhone cache saved $kind for $commit"
}

phone_cache_hit() {
    local base="$PHONE_CACHE_DIR/$1" key sha tags digest vsn extra actual
    [[ -s $base.meta && -s $base.tar ]] || return 1
    read -r key sha tags digest vsn extra < "$base.meta" || return 1
    [[ $key == "$2" && $sha =~ ^[0-9a-f]{40}$ && $tags =~ ^[0-9a-f]{64}$ &&
       $digest =~ ^[0-9a-f]{64}$ && -z $extra ]] || return 1
    if [[ $1 == system || ( $1 == releases && ${action:-} != smoke ) ]]; then
        [[ $sha == "$commit" && $tags == "$git_key" ]] || return 1
    fi
    actual=$(sha256sum < "$base.tar") || return 1
    if [[ ${actual%% *} != "$digest" ]]; then
        echo "Ignoring damaged $1 cache (SHA-256 mismatch)." >&2
        return 1
    fi
    if [[ $1 == releases ]]; then
        [[ -z $vsn || $vsn == "$version" ]] || return 1
        compiled_commit=$sha
    fi
    echo "PinePhone cache hit: $1 from $sha"
}

phone_cache_unpack() {
    # Extract into private scratch space. Boot verification rewrites boot files,
    # and nothing in the package or the running VM may mutate the snapshot.
    tar --no-same-owner -C "$2" -xpf "$PHONE_CACHE_DIR/$1.tar"
}
