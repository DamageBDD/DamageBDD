# Graphical login integration checks

Run from the project root:

```sh
python3 apps/erm/test/session_install_isolated/test_session_install.py
sh apps/erm/test/session_install_isolated/run_inherited.sh
```

The second command requires `erl` and `erlc` on PATH, or explicit `ERL` and
`ERLC` executable paths. It compiles the changed real Erlang modules with
warnings treated as errors. These checks never contact real PAM, systemd, D-Bus,
or an X server.

The 12 Python tests exercise the actual installed shell hooks against temporary
command fixtures. They cover authenticated local graphical login, missing
`XDG_SESSION_ID` under generated desktop autostart, the exact home authority
fallback, headless/TTY/SSH/stale display rejection, private file checks, managed
nonce and live owner identity, preservation of an active managed login, stale
state replacement, repeat imports with systemctl's quoted space-containing
paths, fixed desktop entries, and `xsession` launch without a tty broker or Xorg
executable. No credentials or environment strings are evaluated as shell code.

The four Erlang lifecycle tests use the real session host, catalog, supervisor,
display validation and process cleanup. A separate process stands in for the
existing display manager's display server. Normal logout, user-runtime failure
and WM launch failure must leave that process and its authority file untouched;
invalid inherited credentials must fail before WM or runtime startup.

A real login remains a target-host check: these fixtures cannot establish that
an installed display manager, logind session, X authorization or graphical
desktop's systemd target wiring works on a particular Linux installation.
