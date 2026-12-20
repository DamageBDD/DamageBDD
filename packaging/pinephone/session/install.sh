#!/usr/bin/env bash
# Run from the unpacked binary release, never as root.
set -euo pipefail
umask 077
die() { echo "$*" >&2; exit 1; }
[[ $EUID != 0 ]] || die 'Install as the phone user.'
[[ $(uname -sm) == 'Linux aarch64' && $(getconf LONG_BIT) == 64 ]] || die 'Requires 64-bit ARM Linux.'
[[ $HOME =~ ^/[[:alnum:]_./+\ -]+$ ]] || die 'Unsupported desktop home path.'
src=$(cd -- "$(dirname -- "$0")" && pwd -P)
cd "$src"
sha256sum --check --quiet MANIFEST.sha256 || die 'Damaged release contents.'
id=$(sha256sum MANIFEST.sha256 | cut -c1-20)
base=$HOME/.local/opt/erm-phone
dest=$base/releases/$id
cli=$HOME/.local/bin/erm-phone
unit_dir=${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user
unit=$unit_dir/erm.service
legacy=$unit_dir/erm-phone.service
desktop=${XDG_DATA_HOME:-$HOME/.local/share}/applications/erm-phone.desktop
[[ $unit == /* && $desktop == /* ]] || die 'XDG directories must be absolute.'
[[ ! -L $base ]] || die "Unexpected symlink at $base"
mkdir -p "$base/releases" "$(dirname "$cli")" "$(dirname "$unit")" "$(dirname "$desktop")"
exec 8>"$base/.install.lock"
flock -n 8 || die 'Another phone install is active.'
for link in "$base/current" "$base/previous"; do
    if [[ -L $link ]]; then
        [[ $(readlink "$link") =~ ^releases/[0-9a-f]{20}$ ]] || die "Unmanaged link $link"
    elif [[ -e $link ]]; then die "Path already in use $link"; fi
done
if [[ -e $cli || -L $cli ]]; then
    [[ -L $cli && $(readlink "$cli") == "$base/current/erm-phone" ]] || die "Will not replace $cli"
fi
# A legacy desktop release may already own erm.service in a different
# user-unit search directory. Never shadow a separate service or a mask.
search=$(systemd-analyze --user unit-paths 2>/dev/null) ||
    search=$(printf '%s\n' /etc/systemd/user /run/systemd/user \
        "${XDG_DATA_HOME:-$HOME/.local/share}/systemd/user" /usr/{local/,}lib/systemd/user)
while IFS= read -r dir; do
    [[ -n $dir && ! $dir -ef $unit_dir ]] || continue
    for f in "$dir"/{erm,erm-phone}.service; do
        [[ ! -e $f && ! -L $f ]] || die "Will not shadow $f"
    done
done <<< "$search"
for f in "$unit" "$legacy" "$desktop"; do
    if [[ $f == "$legacy" && -L $f && $(readlink "$f") == erm.service && -f $unit ]]; then
        continue
    fi
    if [[ -e $f || -L $f ]]; then
        [[ -f $f && ! -L $f && $(head -n 1 "$f") == '# Managed by erm-phone' ]] || die "Will not replace $f"
    fi
done
if systemctl --user is-active --quiet erm.service erm-phone.service 2>/dev/null; then
    die 'Stop the running ERM session with erm-phone stop before upgrading.'
fi
tmp=$(mktemp -d "$base/.install.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
if [[ -e $dest || -L $dest ]]; then
    [[ -d $dest && ! -L $dest ]] || die 'Invalid release destination.'
    (cd "$dest" && cmp MANIFEST.sha256 "$src/MANIFEST.sha256" && sha256sum --check --quiet MANIFEST.sha256)
    "$dest/erm-phone" doctor
else
    mkdir "$tmp/root"
    cp -a "$src/." "$tmp/root/"
    (cd "$tmp/root" && sha256sum --check --quiet MANIFEST.sha256)
    "$tmp/root/erm-phone" doctor
    mv -T "$tmp/root" "$dest"
fi
# Fixed paths let the pinned version change with one rename.
publish() {
    local stage
    stage=$(mktemp "$2.tmp.XXXXXXXX")
    { echo '# Managed by erm-phone'; cat "$1"; } > "$stage"
    mv -fT -- "$stage" "$2"
}
sed "s|@HOME@|$HOME|g" erm-phone.desktop > "$tmp/desktop"
publish erm-phone.service "$unit"
ln -sfnT erm.service "$legacy"
publish "$tmp/desktop" "$desktop"
if [[ -L $base/current && $(readlink "$base/current") != "releases/$id" ]]; then
    ln -s "$(readlink "$base/current")" "$tmp/previous"
    mv -fT "$tmp/previous" "$base/previous"
fi
ln -s "releases/$id" "$tmp/current"
mv -fT "$tmp/current" "$base/current"
[[ -L $cli ]] || ln -s "$base/current/erm-phone" "$cli"
wants=$unit_dir/graphical-session.target.wants
if ! systemctl --user --no-reload enable erm.service; then
    echo 'Could not enable automatic start. ERM can still be launched from its icon.' >&2
elif [[ -L $wants/erm.service && $wants/erm.service -ef $unit && -L $wants/erm-phone.service ]]; then
    # Remove only the old installer link after its replacement is in place.
    case $(readlink "$wants/erm-phone.service") in
        "$legacy"|../erm-phone.service) rm -- "$wants/erm-phone.service" ;;
    esac
fi
if ! systemctl --user daemon-reload 2>/dev/null; then
    echo 'No user manager here. Log in on the phone or use the foreground command.' >&2
fi
printf 'Installed %s under %s\n' "$id" "$base"
echo 'Check the login service with systemctl --user status erm.service'
echo 'Tap ERM or run ~/.local/bin/erm-phone open home'
