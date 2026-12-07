#!/usr/bin/env bash
set -e

### -------------------------------------------------
### 1. Arch dependency check & install
### -------------------------------------------------

DEPS=(
  qt5ct qt6ct
  breeze breeze-gtk
  kvantum kvantum-qt5
  kde-gtk-config
  plasma-integration
  polkit-kde-agent
  xdg-desktop-portal
  xdg-desktop-portal-kde
  #picom
)

missing=()
for pkg in "${DEPS[@]}"; do
  pacman -Qi "$pkg" &>/dev/null || missing+=("$pkg")
done

if (( ${#missing[@]} )); then
  echo "Installing missing packages:"
  printf '  %s\n' "${missing[@]}"
  sudo pacman -S --needed --noconfirm "${missing[@]}"
else
  echo "All KDE integration dependencies already installed"
fi

### -------------------------------------------------
### 2. Environment fixes (Qt / KDE integration)
### -------------------------------------------------

export QT_QPA_PLATFORMTHEME=qt5ct
export QT_STYLE_OVERRIDE=kvantum
export KDE_FULL_SESSION=false
export XDG_CURRENT_DESKTOP=KDE
export XDG_SESSION_DESKTOP=KDE
export GTK_USE_PORTAL=0

### -------------------------------------------------
### 3. Start KDE services safely (idempotent)
### -------------------------------------------------

# dbus (critical)
if ! pgrep -x dbus-daemon >/dev/null; then
  eval "$(dbus-launch --sh-syntax --exit-with-session)"
fi

# polkit agent
pgrep -x polkit-kde-authentication-agent-1 >/dev/null || \
  /usr/lib/polkit-kde-authentication-agent-1 &

# KDE daemon (fonts, icons, cursor, DPI)
pgrep -x kded5 >/dev/null || kded5 &

# Portals (Qt apps behave better)
pgrep -x xdg-desktop-portal >/dev/null || /usr/lib/xdg-desktop-portal &
pgrep -x xdg-desktop-portal-kde >/dev/null || /usr/lib/xdg-desktop-portal-kde &

# Compositor (if you already run one, this won’t duplicate)
pgrep -x picom >/dev/null || picom &

### -------------------------------------------------
### 4. Breeze-aligned herbstluftwm theme patch
### -------------------------------------------------

command -v herbstclient >/dev/null || exit 0
hc() { herbstclient "$@"; }

hc attr theme.tiling.reset 1
hc attr theme.floating.reset 1

# Breeze Dark palette
hc attr theme.active.color     '#3daee9'
hc attr theme.normal.color     '#232629'
hc attr theme.urgent.color     '#da4453'
hc attr theme.inner_color      '#232629'

hc attr theme.active.inner_color '#232629'
hc attr theme.normal.inner_color '#232629'

hc attr theme.border_width 2
hc attr theme.inner_width 1
hc attr theme.outer_width 1

hc attr theme.title_height 0
hc attr theme.title_when always
hc attr theme.title_font 'Noto Sans,10'

echo "✔ KDE ↔ herbstluftwm fixes applied"
