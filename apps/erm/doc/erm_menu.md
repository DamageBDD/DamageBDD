# ERM menu

ERM uses one GTKGS picker for applications, windows, browser tabs, passwords,
clipboard history and session actions. The Erlang model ranks matches and maps
every visible row to its original value. Window and tab rows show the title
first, followed by the app and workspace. Search also matches tab URLs.
Duplicate titles remain independent.

The window picker lists windows on the current tag first, then windows on
other tags, followed by browser tabs. The panel uses the tag on the monitor
under the pointer. A divider appears when a page shows both groups. It moves
with search results and takes no keyboard stop. Each window appears once.

The [HLWM controls](../priv/herbstluftwm/README.erm.md#erm-picker) work without
Rofi, dmenu or the passmenu executable.

## Run it

In a full DamageBDD checkout with the default profile, run the following
from the repository root in an X11 session.

```sh
make -C apps/erm/c_src/gtknode4
rebar3 compile
apps/erm/priv/herbstluftwm/bin/erm-menu apps
```

The picker starts with search focused. With **Auto** enabled in the ERM
panel, the [ERM keyboard](virtual-keyboard.md) opens across the monitor
when no physical keyboard is detected. Use the keyboard icon to hide or show
it without leaving search. The results scroll as you move the selection.

For a packaged desktop, build and deploy the updated ERM user release
through the normal installer. The build entry is
`apps/erm/packaging/userspace/build.sh release`. The installed launcher is
`/opt/erm-user/bin/erm-menu`. A checkout build does not update an installed
release. Reload with `herbstclient reload` once the active WM theme points to
the new files. The picker can open while the main ERM service is restarting.

## Find an ERM app

Press **Super+Delete** or choose **Applications** from the panel. Type
`erm` to find the bundled apps, or use a command name such as `erm chat`,
`erm player` or `erm node-unlock` and press Enter. Search for `Apitor` or `robotics` to open
[ECAI Robotics Lab](ecai_robotics_lab.md). Keywords such as `shorts`, `ECDJ`
and `MPV` also work.

The picker and ERM Desk share the desktop entries in `priv/applications`.
The [apps listed by the CLI](erm_cli.md) appear when `erm` is on the
session's `PATH` and open in the running ERM user service. ECAI Desktop
Settings and ERM Shot use their own launchers. Shot opens the region
editor when the packaged `/opt/erm-user/bin/erm-shot` is installed.
A user entry with the same filename takes priority, including one with
`Hidden=true`.

## Shortcut startup and placement

HLWM starts a private Erlang and GTKGS process at login and replaces it
on reload. Applications, windows, browser tabs, passwords and clipboard
history share its renderer. Each invocation creates fresh widgets and reads
the current provider data. A repeated shortcut while a request is active
is ignored. The session confirmation dialog and direct CLI commands still
run independently. A shortcut also works while the renderer is starting
or after it exits, using the one-shot launcher.

Only fixed mode names and process identifiers travel over activation hooks.
The existing window index keeps the original snapshot and passes its rows
and the selected index through a private pipe. No search text, clipboard
entries, window titles or password data are put on the hooks. GTKGS event
history stays disabled. Set `ERM_MENU_WARM=0` in the HLWM `local.sh` and
reload to start a new process on every invocation.

The picker registers a single-use floating rule for its exact X11 instance
before mapping. It also sets the dialog type and taskbar and pager hints.
The WM retains focus management and decides how to draw its decorations.
To verify that the loaded configuration points at the updated launcher,
run the following after reload. The last command prints the renderer PID
when ready.

```sh
herbstclient list_keybinds | grep 'erm-menu.*launch'
herbstclient get_attr my_erm_menu
```

## Command line

```sh
menu=/opt/erm-user/bin/erm-menu
"$menu" apps
"$menu" clipmenu
"$menu" passmenu
printf '%s\n' London Sydney Kochi | "$menu" dmenu
printf '%s\n' identical identical | "$menu" index
```

In `dmenu` mode stdout contains the original selected UTF-8 line. In
`index` mode it contains the zero-based source index. Both accept up to
50,000 newline-delimited rows and 32 MiB of input. Empty input shows an
empty state. Only supplied choices are accepted. Success exits 0,
cancellation exits 1 and an unavailable picker exits 69.

Use `bin/window-index menu` or `bin/window-index menu --browser-only` in
the theme directory for the live window and tab lists. The index passes
the labels, hidden search metadata and urgency to the picker. It resolves
the returned index against the same snapshot and revalidates the tab
before activation. Session actions go through `bin/session-menu`, with
Cancel first and xmessage or xterm available for recovery.

## Reuse from Erlang

Use an existing GTKGS renderer on the same X11 display. `pick/2` waits for
a choice. `open/2` returns immediately and sends the result to the caller.

```erlang
Rows = [#{label => <<"Reports">>, detail => <<"DamageBDD">>,
          icon => <<"folder-symbolic">>, keywords => <<"runs checks">>,
          value => {open, reports}},
        #{label => <<"Schedules">>, value => {open, schedules}}],
Opts = #{title => <<"Workspace">>, prompt => <<"Find a tool">>,
         action => <<"Open">>, rank => true, touch => false},
Ref = erm_menu:open(Rows, Opts),
receive
    {erm_menu, Ref, {ok, Choice}} -> Choice;
    {erm_menu, Ref, cancel} -> cancel;
    {erm_menu, Ref, {error, Reason}} -> {error, Reason}
end.
```

A binary row uses itself as both label and value. A map requires a UTF-8
`label` and any opaque `value`. Optional fields are `detail`, `keywords`,
`icon` (a GTK theme name) and `urgent`. The caller handles the returned
value after the window closes. Keep secrets out of labels, keywords and
queries. The menu closes when its owner exits. A concurrent invocation
returns `cancel` if a picker is already active on that screen.

An empty query preserves the input order. Each search word must match.
Case folding and NFC normalization cover Unicode. Ranking prefers exact
names and prefixes, then substrings, additional metadata and ordered
abbreviations. Set `rank => false` to keep recency order during filtering.
The view keeps one page of row widgets and reuses them between queries.
Use **Theme & Appearance** in the ERM panel to change the shared colours. The picker keeps fixed text sizes to fit the selected layout. Set `ERM_MENU_TOUCH=1` for
larger standalone controls. HLWM supplies its own touch setting.

Window and tab pickers use `layout => windows`. Embedded callers can set
the same option. The picker uses the focused monitor rectangle returned
with the floating rule. The panel uses the monitor under the pointer,
subtracting its dock height. Both pass the available pixels to
`erm_window_layout:plan/3`, so opening a list needs no extra WM query.
Rows read down each column from left to right. Long titles wrap when
there is spare height. Hover a shortened title to see the original.

## Providers

* **Applications** read XDG application directories and bundled ERM desktop
  files. A user override can hide a system entry. The picker checks that the
  selected file is unchanged and calls `gio launch` with its path. GIO
  handles desktop entry execution and terminal preferences.
* **Passwords** use `PASSWORD_STORE_DIR` or `~/.password-store`. The picker
  lists entry names only and skips hidden paths and symlink children. On
  acceptance it closes, checks the original X11 input window, decrypts
  through `pass show`, checks focus again and sends the first line to
  `xdotool` on stdin. It never presses Return. Some clients reject
  targeted X11 input. The focus check identifies a window and cannot
  identify an individual field inside a browser. The optional unbound
  `passcopy` mode uses `pass show -c`. Clipboard managers may retain
  copied secrets even after the clipboard is cleared.
* **Clipboard** reads the current user's private `clipmenu.6.$USER`
  directory under `CM_DIR`, `XDG_RUNTIME_DIR`, `TMPDIR` or `/tmp`, in that
  order. It shows up to 1,000 recent text previews from a bounded index.
  It rechecks the selection and gives the full file to `xclip` for
  CLIPBOARD, preserving newlines and leaving PRIMARY alone. If there is
  no v6 cache, an existing CopyQ server can supply up to 100 text items.
  The picker never starts a second history collector.

All filtering, selection, X11 navigation and GTKGS widgets live in Erlang.
The desktop keeps its existing session and window-index helpers. Fixed
file-descriptor redirection lets external programs detach or receive EOF.
Query text, passwords and clipboard contents are never shell programs.
The standalone picker disables GTKGS event history and ERM file logging.

## Verify

```sh
apps/erm/test/menu_isolated/run.escript
apps/erm/test/panel_otp/run.escript
python3 -B apps/erm/test/herbst_isolated/test_menu.py
python3 -B apps/erm/test/session_actions_isolated/test_session_menu.py
python3 -B apps/erm/test/desktop_isolated/test_packaging.py
ERM_MENU_TEST_X11=1 python3 -B apps/erm/test/herbst_isolated/test_menu_x11.py
```

The last test needs the default-profile build, Xvfb, xvfb-run, xauth,
herbstluftwm, xmessage, xdotool and xclip. It uses a disposable desktop,
a temporary home, synthetic password names and a private clipboard cache.
It checks tiled geometry with a conflicting rule, reuse across modes, focus
restoration, navigation, repeat presses, reload and standalone fallback.
