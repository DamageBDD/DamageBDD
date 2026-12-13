# Publish the desktop independently of the Damage node on the same release contract.
Feature: Publish an installable ERM desktop release for Arch Linux
  Scenario: Build and verify the ERM userspace Arch Linux installation release
    Given the build release discovery is configured
    When I build an image from Dockerfile at "QmWA4mpEGJecLYA5iwR92LhkbyDVbGXSxdUYAXxLAPXoGs" as tag "damagebdd/arch-builder:latest" with params "--build-arg 'REPO_URL=https://github.com/DamageBDD/DamageBDD.git' --build-arg 'REPO_REF=main'"
    When I build docker image "damagebdd/erm-arch-builder:latest" from this Dockerfile
    """
    FROM damagebdd/arch-builder:latest
    USER root
    ENV GEM_HOME=/opt/erm-builder-gems
    RUN pacman -Syu --needed --noconfirm base-devel ruby gtk4 libshumate zstd && \
        gem install --no-document --no-user-install --install-dir /opt/erm-builder-gems --bindir /usr/local/bin fpm -v 1.17.0
    USER damage
    RUN test "$(id -u)" -ne 0 && test -w /opt/workspace && /usr/local/bin/fpm --version
    """
    Then I run docker image tagged "damagebdd/erm-arch-builder:latest"
    """
    set -eu
    export CUDA_LIB64=/opt/cuda/lib64/
    export PATH="/usr/local/bin:$PATH:/opt/cuda/bin"
    cd /opt/workspace
    [ "$(uname -m)" = x86_64 ]
    exec 9>>"$(git rev-parse --git-path damage-build.lock)"
    flock -n 9 || { echo "Another build holds the workspace lock" >&2; exit 1; }
    if [ "$(git rev-parse --is-shallow-repository)" = true ]; then
        git fetch --unshallow --tags
    else
        git fetch --tags
    fi
    git pull --ff-only
    git diff --exit-code HEAD -- .
    sh bin/check-beam-sources.sh
    test -f rebar.lock
    rm -rf _build
    out="$PWD/_build/erm-nft-packages"
    apps/erm/packaging/userspace/build.sh pkg --target arch --arch x86_64 --out "$out"
    git diff --exit-code HEAD -- rebar.lock
    apps/erm/packaging/userspace/stage-arch-nft.sh "$out/arch" "$out/nft" "$(git rev-parse HEAD)"
    """
    Then I copy file "/opt/workspace/_build/erm-nft-packages/nft/" from the container to ipfs and store the hash in "erm_asset_hash"
    When I set the JSON variable "erm_meta"
    """
    {
      "name": "ERM Desktop for Arch Linux",
      "description": "Standalone ERM user desktop, greeter and bundled OTP runtime for x86_64.",
      "project": "ERM",
      "package_name": "erm-user",
      "platform": "erm-user-archlinux-x86_64",
      "package_path": "erm-user.pkg.tar.zst",
      "package_format": "pkg.tar.zst",
      "artifact_type": "arch_package",
      "license": "Apache-2.0"
    }
    """
    When I set JSON key "file_ipfs" to "{{erm_asset_hash}}" in variable "erm_meta"
    When I prepare installation metadata in "erm_meta" for platform "erm-user-archlinux-x86_64" from IPFS asset hash in "erm_asset_hash" with manifest path "installation.json"
    When I write JSON variable "erm_meta" to file "erm-user-meta.json"
    When I add the path "erm-user-meta.json" to IPFS and store the hash in "erm_meta_hash"
    When I mint build release "{{build_release}}" for platform "erm-user-archlinux-x86_64" with git SHA "{{git_sha}}" metadata IPFS hash in "erm_meta_hash" and asset hash in "erm_asset_hash"
    And I store the mint result in "erm_mint"
    Then the latest installable build release must match the minted NFT
