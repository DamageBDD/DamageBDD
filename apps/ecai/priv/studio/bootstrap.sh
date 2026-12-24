#!/usr/bin/env bash
set -euo pipefail
umask 077
root=${ECAI_STUDIO_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/ecai/studio}
mkdir -p "$root/bin" "$root/models"
case ${1:-} in
 renderer) cc -O2 -Wall -Wextra "$(dirname "$0")/poster.c" -o "$root/bin/poster.tmp" $(pkg-config --cflags --libs pangocairo cairo); mv "$root/bin/poster.tmp" "$root/bin/poster" ;;
 backend) : "${SD_CPP_REV:?Set a reviewed stable-diffusion.cpp commit hash}"; [[ $SD_CPP_REV =~ ^[0-9a-f]{40}$ ]]; src="$root/stable-diffusion.cpp"; if [[ ! -d $src/.git ]]; then git clone --no-checkout https://github.com/leejet/stable-diffusion.cpp.git "$src"; fi; git -C "$src" fetch origin "$SD_CPP_REV"; git -C "$src" checkout --detach "$SD_CPP_REV"; git -C "$src" submodule update --init --recursive; cmake -S "$src" -B "$src/build" -DSD_CUDA=ON -DCMAKE_BUILD_TYPE=Release; cmake --build "$src/build" --config Release -j "${BUILD_JOBS:-2}"; find "$src/build" -type f -name sd-cli -executable -print ;;
 model) [[ $# == 4 ]]; name=$2; url=$3; hash=$4; [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ && $hash =~ ^[a-fA-F0-9]{64}$ && $url == https://* ]]; dest="$root/models/$name"; exec 9>"$dest.lock"; flock 9; if [[ -f $dest ]] && printf '%s  %s\n' "$hash" "$dest" | sha256sum -c --status; then exit 0; fi; curl --fail --location --proto '=https' --proto-redir '=https' --retry 3 --continue-at - --output "$dest.part" "$url"; printf '%s  %s\n' "$hash" "$dest.part" | sha256sum -c; mv "$dest.part" "$dest" ;;
 *) echo 'usage: bootstrap.sh renderer | backend | model NAME HTTPS_URL SHA256' >&2; exit 64;;
esac
