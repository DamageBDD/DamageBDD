#!/usr/bin/env bash
set -euo pipefail
cd "$1"
[[ $2 =~ ^[0-9a-f]{40}$ && $3 =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]{0,159}$ ]] || exit 65
node=damage-pinephone-node.pkg.tar.zst
user=erm-phone-aarch64.run
dm=erm-pinephone-dm.pkg.tar.zst
[[ -s $node && -s $user && -s $dm && -s PINEPHONE.md ]] || exit 66
cat > pinephone.json <<JSON
{
  "schema_version": 1,
  "platform": "manjaro-arm-aarch64",
  "device": "pinephone-a64",
  "git_sha": "$2",
  "release": "$3",
  "node": {"asset_path": "$node", "sha256": "$(sha256sum "$node" | cut -d' ' -f1)", "user": "damage"},
  "dm": {"asset_path": "$dm", "sha256": "$(sha256sum "$dm" | cut -d' ' -f1)", "scope": "system"},
  "session": {"asset_path": "$user", "sha256": "$(sha256sum "$user" | cut -d' ' -f1)", "scope": "user"}
}
JSON
sha256sum "$node" "$user" "$dm" PINEPHONE.md pinephone.json > SHA256SUMS.pinephone
sha256sum -c SHA256SUMS.pinephone
