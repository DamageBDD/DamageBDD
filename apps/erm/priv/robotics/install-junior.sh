#!/bin/sh
# Optional per-user menu entry, not a desktop/session replacement.
set -eu
if [ "$(id -u)" -eq 0 ]; then echo "Run as the Junior desktop user, not root." >&2; exit 1; fi
command -v erm >/dev/null || { echo "Install updated ERM userspace first." >&2; exit 1; }
dir="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
mkdir -p "$dir"
umask 077
cat > "$dir/ecai-junior-robotics.desktop" <<'DESKTOP'
[Desktop Entry]
Type=Application
Name=ECAI Junior - Robotics Lab
Comment=Offline robot experiments and scientific notebook
Exec=erm open robotics
Icon=applications-science
Terminal=false
Categories=Education;Science;
DESKTOP
echo "Installed optional Robotics Lab menu entry. Your current desktop is unchanged."
