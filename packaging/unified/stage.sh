#!/usr/bin/env bash
# Assemble an offline package tree using the project's canonical installers.
set -euo pipefail
umask 022
kit=$(cd "$(dirname "$0")" && pwd -P)
top=$(cd "$kit/../.." && pwd -P)
out=$(realpath -e "$1")
root=$(realpath -e "$2")
[[ $root != / && -z $(ls -A -- "$root") ]] || { echo 'Expected empty staging directory' >&2; exit 73; }
node=$out/damage
user=$out/erm_user
erm=$top/apps/erm/packaging
damage=$top/apps/damage/priv/pkg
escript "$kit/verify.escript" "$node" "$user"
sh "$erm/userspace/stage-desktop.sh" "$user"
install -m644 "$kit/erm-device" "$user/bin/"
install -m755 "$kit/status.sh" "$user/bin/damagebdd-status"
"$user/bin/erm-setup" install "$user" --root "$root" --login-manager keep
ln -s /opt/erm-user/bin/damagebdd-status "$root/usr/bin/damagebdd-status"
install -Dm644 "$kit/session.conf" "$root/usr/lib/systemd/user/erm-user.service.d/20-unified.conf"
# A vendor wants link respects existing per-user masks and operator overrides.
wants=graphical-session.target.wants
rm "$root/etc/systemd/user/$wants/erm-user.service"
mkdir -p "$root/usr/lib/systemd/user/$wants"
ln -s ../erm-user.service "$root/usr/lib/systemd/user/$wants/erm-user.service"
# No UI workers, package manager or greeter are ever launched by damage.service.
install -Dm644 "$damage/damage.service" "$root/usr/lib/systemd/system/damage.service"
install -Dm644 "$kit/node.conf" "$root/usr/lib/systemd/system/damage.service.d/20-unified.conf"
cp -a "$node" "$root/opt/damage"
svc=$root/opt/damage
install -m755 "$kit/damage-node" "$kit/unified-setup" "$svc/bin/"
install -m644 "$kit/node-capacity" "$svc/bin/"
install -d "$svc/share/unified"
install -m644 "$kit/damage.config" "$damage/postinst.d/11-host-key.sh" "$svc/share/unified/"
printf '[].\n' > "$svc/share/unified/erm-users.config"
echo 'u damage - "DamageBDD node" /var/lib/damage -' > "$root/usr/lib/sysusers.d/damage-unified.conf"
cat > "$root/usr/lib/tmpfiles.d/damage-unified.conf" <<'RULES'
d /etc/damage 0755 root root -
d /var/lib/damage 0700 damage damage -
d /var/log/damage 0700 damage damage -
d /var/lib/damage/.config 0700 damage damage -
d /var/lib/damage/.config/damage 0700 damage damage -
f /var/lib/damage/.config/damage/damage.config 0600 damage damage - [].
RULES
# The source tree may contain prebuilt x86 voice helpers. Always rebuild the
# portable audio and phrase tools for this ABI, outside the working tree.
make -B -C "$top/apps/erm/c_src/voice_notes" TARGET="$out/erm_voice_notes_audio"
make -B -C "$top/apps/erm/c_src" -f Makefile.phrase_lab TARGET="$out/erm_phrase_lab"
for priv in "$root"/opt/{damage,erm-user}/lib/erm-*/priv; do
    # Check the target directories before replacing or removing helpers.
    [[ $(realpath -e -- "$priv/bin") == "$priv/bin" ]] ||
        { echo "Unsafe native helper directory: $priv/bin" >&2; exit 73; }
    # relx copies ERM's priv directory into both roles. Discard any cached
    # developer port from the node. The staged desktop owns the fresh ELF.
    if [[ $priv == "$svc"/lib/erm-*/priv ]]; then
        rm -f -- "$priv/bin/erm_apitor"
    fi
    install -m755 "$out/erm_voice_notes_audio" "$priv/bin/"
    install -m755 "$out/erm_phrase_lab" "$priv/"
    # Do not ship a developer's SDK-linked binary in a generic release.
    rm -f -- "$priv/erm_tts_port"
    if [[ ${ERM_NATIVE_VOICE:-0} == 0 ]]; then rm -f -- "$priv/erm_native_voice"; fi
done
chmod -R go-w "$svc"
chmod 0750 "$svc"
# Validate ELF headers from the installed images, never just the build host.
python3 "$kit/check-image.py" "$root"
