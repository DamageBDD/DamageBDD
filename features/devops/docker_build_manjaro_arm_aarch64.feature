# Manjaro ARM aarch64 installer platform. Requires a working linux/arm64 Docker
# runner and a pinned Manjaro ARM builder with source-built Erlang and rebar3.
# Verify runtime dependencies on the target device before publishing.
# PACMAN_DISABLE_SANDBOX=1 is for the QEMU/Landlock-limited build host only.
Feature: Publish DamageBDD for Manjaro ARM aarch64
  Scenario: Build and verify the manjaro-arm-aarch64 installation release
    Given the build release discovery is configured
    When I build an image from Dockerfile at "QmWSJ2Msh2GyNz8Yrh22fKTJHv4cHurzGL5zNRT7WJQowa" as tag "damagebdd/manjaro-arm-builder:aarch64-v5" with params "--platform linux/arm64 --build-arg 'PACMAN_DISABLE_SANDBOX=1' --build-arg 'REPO_URL=https://github.com/DamageBDD/DamageBDD.git' --build-arg 'REPO_REF=develop'"
    Then I run docker image tagged "damagebdd/manjaro-arm-builder:aarch64-v5" with PinePhone build cache
    """
    set -eux
    cd /opt/workspace

    # Only the builder's named cache persists. Keep per-run state private.
    [ "$(id -u)" -ne 0 ] || {
        echo "[damagebdd] Refusing a root release build; use the damage user." >&2
        exit 1
    }
    XDG_CACHE_HOME=$(mktemp -d /tmp/damagebdd-build-cache.XXXXXXXX)
    CCACHE_DIR="$XDG_CACHE_HOME/ccache"
    export XDG_CACHE_HOME CCACHE_DIR
    mkdir -p "$CCACHE_DIR" "$XDG_CACHE_HOME/erm-native-voice"
    for CACHE_PATH in "$XDG_CACHE_HOME" "$CCACHE_DIR" "$XDG_CACHE_HOME/erm-native-voice"; do
        CACHE_PROBE=$(mktemp "$CACHE_PATH/.write-check.XXXXXXXX")
        rm -f "$CACHE_PROBE"
    done
    printf '%s\n' "[damagebdd] writable build cache: $XDG_CACHE_HOME"

    command -v flock >/dev/null 2>&1 || {
        echo "Builder requires flock (util-linux)" >&2
        exit 1
    }
    unset PHONE_CACHE_DIR REBAR_CACHE_DIR
    if [ -n "${PHONE_CACHE_IMAGE:-}" ]; then
        PHONE_CACHE_DIR="$HOME/.cache/pinephone-v1"
        REBAR_CACHE_DIR="$PHONE_CACHE_DIR/rebar3"
        export PHONE_CACHE_DIR REBAR_CACHE_DIR
        (umask 077; mkdir -p "$REBAR_CACHE_DIR")
        exec 8>>"$PHONE_CACHE_DIR/build.lock"
        flock -n 8 || {
            echo "Another builder is using this PinePhone cache." >&2
            exit 75
        }
    fi
    LOCK_FILE=$(git rev-parse --git-path damage-build.lock)
    exec 9>>"$LOCK_FILE"
    flock -n 9 || {
        echo "Another build holds the workspace lock; refusing to clean _build" >&2
        exit 1
    }
    if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
        git fetch --unshallow --tags origin develop
    else
        git fetch --tags origin develop
    fi
    git merge --ff-only FETCH_HEAD
    GIT_SHA=$(git rev-parse HEAD)
    test "$GIT_SHA" = "$(git rev-parse FETCH_HEAD)"
    test "$GIT_SHA" = "${EXPECTED:-$GIT_SHA}" || {
        echo "develop moved during the rehearsal. Check the new revision." >&2
        exit 1
    }
    git diff --exit-code HEAD -- .
    test -s packaging/pinephone/setup/damage_phone_setup.erl &&
    test -s packaging/pinephone/ui/erm_phone_dashboard.erl &&
    test -s apps/erm/packaging/desktop/pinephone/build.sh || {
        echo "Fetched develop lacks PinePhone OTP setup, the GTKGS dashboard or ERM DM. Push the phone changes before publishing." >&2
        exit 1
    }
    sh bin/check-beam-sources.sh
    # Fail before spending time compiling an OTP release if native libs are missing.
    (cd "$HOME" && damage-builder-check)
    pkg-config --print-errors --exists gtk4 shumate-1.0 liboqs
    # Fail before releasing if this checkout is missing the paired mobile build.
    bash packaging/pinephone/build.sh check

    case "$(uname -m)" in
        aarch64|arm64) ;;
        *)
            echo "This feature must execute as linux/arm64/aarch64; got $(uname -m)" >&2
            echo "Use a native ARM64 runner or configure Docker binfmt/QEMU for linux/arm64." >&2
            exit 1
            ;;
    esac

    # Preserve the dependency set committed with this checkout.
    test -f rebar.lock
    git diff --exit-code HEAD -- rebar.lock
    rm -rf _build
    bash packaging/pinephone/system-release.sh prepare "$GIT_SHA"
    git diff --exit-code HEAD -- rebar.lock

    # Read the actual assembled OTP release. Because include_erts=true, this
    # release is architecture-specific and must be packaged on/for aarch64.
    RELEASE_VSN=$(erl -noshell -eval '
        case filelib:wildcard("_build/*/rel/damage/releases/*/damage.rel") of
            [Path] ->
                {ok, [{release, {"damage", Vsn}, _, _}]} = file:consult(Path),
                io:format("~s", [Vsn]), halt(0);
            _ -> halt(1)
        end.')
    case "$RELEASE_VSN" in
        ''|*[!A-Za-z0-9._+-]*) echo "Invalid OTP release version" >&2; exit 1 ;;
    esac
    case "$RELEASE_VSN" in
        [A-Za-z0-9]*) ;;
        *) echo "Invalid OTP release version prefix" >&2; exit 1 ;;
    esac
    if [ "${#RELEASE_VSN}" -gt 160 ] || [ "$RELEASE_VSN" = latest ]; then
        echo "Invalid or reserved OTP release version" >&2
        exit 1
    fi

    cd _build/pkg/arch/damage
    test -s .SRCINFO
    grep -Fx "arch=('aarch64')" PKGBUILD

    # Select only the main DamageBDD package and reject mislabeled builds.
    PACKAGE=''
    for CANDIDATE in ./*.pkg.tar.zst; do
        [ -f "$CANDIDATE" ] || continue
        PKGINFO=$(tar -xOf "$CANDIDATE" .PKGINFO)
        NAME=$(printf '%s\n' "$PKGINFO" | awk '$1 == "pkgname" && $2 == "=" {print $3}')
        [ "$NAME" = damage ] || continue
        [ -z "$PACKAGE" ] || { echo "Multiple damage packages found" >&2; exit 1; }
        ARCH=$(printf '%s\n' "$PKGINFO" | awk '$1 == "arch" && $2 == "=" {print $3}')
        [ "$ARCH" = aarch64 ] || { echo "Wrong package architecture: $ARCH" >&2; exit 1; }
        PACKAGE=$CANDIDATE
    done
    [ -n "$PACKAGE" ] || { echo "No aarch64 damage package found" >&2; exit 1; }

    # The system release embeds both files through the root relx overlay.
    tar -tf "$PACKAGE" > package.list
    REV_PATH=$(grep -E '^([.]/)?opt/damage/share/damage/build/commit_hash[.]txt$' package.list)
    LOCK_PATH=$(grep -E '^([.]/)?opt/damage/share/damage/build/rebar[.]lock$' package.list)
    tar -xOf "$PACKAGE" "$REV_PATH" > checked-commit
    printf '%s\n' "$GIT_SHA" | cmp - checked-commit
    tar -xOf "$PACKAGE" "$LOCK_PATH" > checked-lock
    cmp checked-lock /opt/workspace/rebar.lock

    # Release integrity gate: a package that cannot install its systemd unit
    # must never be uploaded to IPFS or minted as an installable release.
    # Package-owned vendor units belong under /usr/lib, not /etc overrides.
    UNIT_PATH=$(awk '
        /^\.?\/?usr\/lib\/systemd\/system\/damage\.service$/ { print }
    ' package.list)
    [ "$(printf '%s\n' "$UNIT_PATH" | sed '/^$/d' | wc -l)" -eq 1 ] || {
        echo "Missing or duplicated vendor systemd unit in package: usr/lib/systemd/system/damage.service" >&2
        exit 1
    }
    UNIT_SOURCE=/opt/workspace/apps/damage/priv/pkg/damage.service
    [ -s "$UNIT_SOURCE" ] || {
        echo "Canonical repository unit missing: $UNIT_SOURCE" >&2
        exit 1
    }
    tar -xOf "$PACKAGE" "$UNIT_PATH" | cmp - "$UNIT_SOURCE" || {
        echo "Packaged systemd unit differs from the canonical source" >&2
        exit 1
    }
    echo "[damagebdd] Verified vendor systemd unit: $UNIT_PATH"

    # 20-systemd.sh is executed by package installation. Verify the old
    # hard-coded /etc unit requirement is absent before publication.
    HOOK_PATH=$(awk '
        /^\.?\/?opt\/damage\/postinst\.d\/20-systemd\.sh$/ { print }
    ' package.list)
    [ "$(printf '%s\n' "$HOOK_PATH" | sed '/^$/d' | wc -l)" -eq 1 ] || {
        echo "Missing or duplicated post-install systemd hook in package" >&2
        exit 1
    }
    if tar -xOf "$PACKAGE" "$HOOK_PATH" | grep -Fq '/etc/systemd/system/damage.service'; then
        echo "Post-install hook still requires /etc/systemd/system/damage.service" >&2
        echo "Update 20-systemd.sh to use the packaged vendor unit in /usr/lib/systemd/system." >&2
        exit 1
    fi

    BEAM_PATH=$(awk '/(^|\/)erts-[^/]+\/bin\/beam\.smp$/ {print; exit}' package.list)
    [ -n "$BEAM_PATH" ] || {
        echo "Production package does not contain bundled ERTS" >&2
        exit 1
    }

    # Verify the bundled VM is really AArch64, not merely relabeled metadata.
    TMP_BEAM=$(mktemp)
    trap 'rm -f "$TMP_BEAM"' EXIT
    tar -xOf "$PACKAGE" "$BEAM_PATH" > "$TMP_BEAM"
    readelf -h "$TMP_BEAM" | grep -Eq 'Machine:[[:space:]]+AArch64' || {
        echo "Bundled beam.smp is not AArch64" >&2
        exit 1
    }

    # Save only a validated system package. Always build a fresh NFT directory.
    (cd /opt/workspace && bash packaging/pinephone/system-release.sh record "$GIT_SHA" "$PACKAGE")
    NFT_DIR="$PWD/nft"
    mkdir -p "$NFT_DIR"
    # Assemble the node, session and display manager at the same commit.
    # The canonical Damage package and its single-asset manifest stay intact.
    (
        cd /opt/workspace
        PHONE_COMMIT="$GIT_SHA" PHONE_RELEASE="$RELEASE_VSN" PHONE_OUT="$NFT_DIR" \
            bash packaging/pinephone/build.sh build
        git diff --exit-code HEAD -- rebar.lock
        install -m 0644 _build/pinephone/damage-pinephone-aarch64.tar "$NFT_DIR/"
        cd "$NFT_DIR"
        test -s damage-pinephone-node.pkg.tar.zst
        test -s erm-phone-aarch64.run
        test -s erm-pinephone-dm.pkg.tar.zst
        test -s pinephone.json
        sha256sum --check SHA256SUMS.pinephone
        test -s damage-pinephone-aarch64.tar
        tar -tf damage-pinephone-aarch64.tar
        tar -xOf damage-pinephone-aarch64.tar erm-pinephone-dm.pkg.tar.zst | cmp - erm-pinephone-dm.pkg.tar.zst
        sha256sum damage-pinephone-aarch64.tar > phone-tar.sha256
    )
    install -m 0644 "$PACKAGE" "$NFT_DIR/damage.pkg.tar.zst"
    cp PKGBUILD "$NFT_DIR/PKGBUILD"
    cp .SRCINFO "$NFT_DIR/.SRCINFO"

    printf '%s\n' "$GIT_SHA" > "$NFT_DIR/GIT_COMMIT"
    printf '%s\n' "$RELEASE_VSN" > "$NFT_DIR/RELEASE_VERSION"
    git -C /opt/workspace describe --tags --always --dirty > "$NFT_DIR/GIT_DESCRIBE"
    (
        cd "$NFT_DIR"
        sha256sum damage.pkg.tar.zst > SHA256SUMS
        DIGEST=$(awk '{print $1}' SHA256SUMS)
        cat > installation.json <<JSON
    {
      "schema_version": 1,
      "release": "$RELEASE_VSN",
      "platform": "manjaro-arm-aarch64",
      "package_format": "pkg.tar.zst",
      "architecture": "aarch64",
      "asset_path": "damage.pkg.tar.zst",
      "sha256": "$DIGEST",
      "git_sha": "$GIT_SHA"
    }
    JSON
    )
    find "$NFT_DIR" -maxdepth 1 -type f -printf '%f\n' | sort
    """
    Then I copy file "/opt/workspace/_build/pkg/arch/damage/nft/" from the container to ipfs and store the hash in "asset_hash"

    When I set the JSON variable "meta"
    """
    {
      "name": "DamageBDD Manjaro ARM Software Package",
      "description": "Production aarch64 package with bundled ERTS, Git SHA, package SHA-256 and installation path bound through the build release NFT metadata CID.",
      "project": "DamageBDD",
      "platform": "manjaro-arm-aarch64",
      "package_path": "damage.pkg.tar.zst",
      "artifact_type": "arch_package",
      "pinephone_manifest": "pinephone.json",
      "pinephone_archive": "damage-pinephone-aarch64.tar",
      "pinephone_node": "damage-pinephone-node.pkg.tar.zst",
      "pinephone_session": "erm-phone-aarch64.run",
      "pinephone_dm": "erm-pinephone-dm.pkg.tar.zst",
      "package_format": "pkg.tar.zst",
      "architecture": "aarch64",
      "build_system": "docker + rebar3 + makepkg",
      "build_profile": "prod",
      "ci_intent": "release",
      "network": "aeternity",
      "license": "Apache-2.0",
      "tags": [
        "damagebdd",
        "bdd",
        "ci",
        "arm64",
        "aarch64",
        "manjaro-arm",
        "pinephone",
        "supply-chain",
        "verifiable-artifacts"
      ]
    }
    """
    When I set JSON key "file_ipfs" to "{{asset_hash}}" in variable "meta"
    When I prepare installation metadata in "meta" for platform "manjaro-arm-aarch64" from IPFS asset hash in "asset_hash" with manifest path "installation.json"
    When I write JSON variable "meta" to file "meta.json"
    When I add the path "meta.json" to IPFS and store the hash in "meta_hash"

    When I mint build release "{{build_release}}" for platform "manjaro-arm-aarch64" with git SHA "{{git_sha}}" metadata IPFS hash in "meta_hash" and asset hash in "asset_hash"
    And I store the mint result in "mint"
    Then the latest installable build release must match the minted NFT
