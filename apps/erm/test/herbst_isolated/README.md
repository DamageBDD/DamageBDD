# Managed herbstluftwm checks

Run from the repository root:

```sh
python3 apps/erm/test/herbst_isolated/test_herbst.py
```

The tests execute the packaged autostart with recorded `herbstclient` and X11
commands in a temporary directory. They check that readiness follows WM rules,
unlocking and environment publication; a reload does not launch ERM or tmux;
user overrides remain intact; and missing configuration or session environment
does not report readiness.

Resolver tests verify that a managed session validates only its supplied
`DISPLAY` / `XAUTHORITY`, rejects a missing or symlinked authority file and never
discovers or falls back to another login. Terminal tests use a socket inode and
recorded tmux commands to verify an exact outer endpoint attachment with no new
server/session creation. This does not authenticate a real user or exercise a
real Xorg, greetd, systemd session or tmux server.
