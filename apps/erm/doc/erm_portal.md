# ERM file chooser

In an ERM X11 session, choose **KDE Connect → Send file…** and type part of
a filename. Press Enter to open the highlighted folder or send the highlighted
file. With the mouse, click a folder to browse, or click a file and then
**Send**. Moving the pointer across rows leaves the keyboard selection intact.

The chooser also serves other applications that request the XDG FileChooser.
Applications using private, in-process file pickers keep their own UI.

## Install

The native package pulls in `xdg-desktop-portal`. For a source or tar install,
install the broker with your distribution's package manager. Keep a provider
for other interfaces such as screenshots. The panel's device actions require
`kdeconnect`. The ERM chooser runs independently of KDE Connect and Plasma.

From the full DamageBDD repository, build and install the staged release.

```sh
apps/erm/packaging/userspace/build.sh release &&
sudo apps/erm/packaging/userspace/install.sh _build/prod+erm_user/rel/erm_user --login-manager keep
```

Log back in to ERM. D-Bus activates the chooser on demand. Session setup
puts ERM first in `XDG_CURRENT_DESKTOP` on a typical herbstluftwm login.
The release installs the following files.

| Location | Purpose |
| --- | --- |
| `/usr/share/xdg-desktop-portal/erm-portals.conf` | Selects `erm` for FileChooser and allows available providers for other interfaces |
| `/usr/share/xdg-desktop-portal/portals/erm.portal` | Declares the backend name and its single interface |
| `/usr/share/dbus-1/services/org.freedesktop.impl.portal.desktop.erm.service` | Session bus activation |
| `/usr/lib/systemd/user/xdg-desktop-portal-erm.service` | Runs `/opt/erm-user/bin/erm-desktop portal` as the logged-in user |

User configuration takes precedence. If another chooser opens, check
`~/.config/xdg-desktop-portal/erm-portals.conf` and
`~/.config/xdg-desktop-portal/portals.conf` (or the equivalent under
`XDG_CONFIG_HOME`). If keeping a custom ERM configuration, set
`org.freedesktop.impl.portal.FileChooser=erm` under its `[preferred]`
section and keep any unrelated preferences. Log back in after changes.
A broker that predates desktop-specific preference files can use the
`UseIn=ERM` hint.

## Controls

| Input | Effect |
| --- | --- |
| Type in the filter | Case-insensitive substring search in the current directory |
| ↑ / ↓ or wheel | Move the highlight |
| Page Up / Page Down or footer arrows | Move a page |
| Enter in filter | Visit a folder or accept a file. In Save, copy the selected file name into Name |
| Ctrl+L or folder path | Edit the location. Enter accepts an exact file path in Open or visits a folder |
| Alt+Up / Alt+Home | Parent / home directory |
| Ctrl+H or eye button | Toggle hidden entries |
| Ctrl+Space or checkbox | Toggle marks in multiple selection mode |
| Tab / Shift+Tab and Space | Focus and activate buttons, including file types and application choices |
| Ctrl+Enter or primary button | Accept marked items, choose the current directory or confirm a save |
| Esc, Cancel or window close | Cancel without returning paths |

Marks survive changes to search text. Changing folders, file types or hidden
visibility clears them. A folder request selects the current folder. When
multiple folders are allowed, use marks to select children instead.
SaveFile starts in the name field. Press Enter there to save. SaveFiles
asks for one destination folder and preserves the supplied file order.
Existing destinations require confirmation. Editing the selection invalidates
that confirmation. The chooser never creates or replaces the destination.

## Boundary and diagnostics

`xdg-desktop-portal` owns `org.freedesktop.portal.Desktop` and handles
application identity, request routing and document grants. Only the current
owner can ask ERM to open or close a dialog. ERM exports
`org.freedesktop.impl.portal.FileChooser` at
`/org/freedesktop/portal/desktop` and handles each request's
`org.freedesktop.impl.portal.Request.Close`. One dialog is visible at a
time. Up to seven additional requests can wait. Closing the request or
replacing the broker discards the corresponding selections. Each dialog
has a fresh GTKGS owner and window-local X11 shortcuts. A change of focus
leaves the request open. Window managers may ignore modal hints.

The backend handles local UTF-8 paths. It returns percent-encoded file URIs
and does not request write access on OpenFile. File filters use globs and the
system MIME filename database, without opening file contents. Unsupported
features include remote URI browsing and native Wayland parent handles.

To check activation from the logged-in graphical session, run the following.

```sh
printf '%s\n' "$XDG_CURRENT_DESKTOP"
systemctl --user show-environment | grep '^XDG_CURRENT_DESKTOP='
busctl --user get-property org.freedesktop.impl.portal.desktop.erm \
    /org/freedesktop/portal/desktop org.freedesktop.impl.portal.FileChooser version
```

Expect `u 4`. To check routing, open **Send file…** from the panel and
press Esc. This also tests the public broker. A direct backend property
read alone checks only activation.

## Tests

Run `escript apps/erm/test/portal_otp/run.escript` from the repository root.
The optional native checks require GTKGS, xdotool, Xvfb and a private session
bus. Use a disposable session as the suite claims the broker name.

```sh
make -C apps/erm/c_src/gtknode4 &&
ERM_PANEL_TEST_SESSION=1 ERM_PANEL_TEST_GTK="$PWD/apps/erm/priv/bin/gtknode4" \
    dbus-run-session -- xvfb-run -a -s '-screen 0 1280x800x24' \
    escript apps/erm/test/portal_otp/run.escript
```

See the [XDG FileChooser backend API](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.impl.portal.FileChooser.html)
and [portal selection rules](https://flatpak.github.io/xdg-desktop-portal/docs/portals.conf.html).
