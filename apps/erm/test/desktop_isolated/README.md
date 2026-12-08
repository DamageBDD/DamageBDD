# Desktop boundary regression tests

The fixed launcher and real release staging tests run with:

```sh
python3 apps/erm/test/desktop_isolated/test_packaging.py
```

They check fixed roles, private cookie homes, release path validation, cleaned
boot hooks and yamerl preloading in the embedded user release. Erlang/escript
are required for staging cases.

The staging cases also exercise restrictive build umasks and cached payload
modes, generation of the public-directory manifest, coverage of both staged
hook directories, UTF-8/space-containing paths, and repeated staging. Symlink
aliases are excluded from the directory manifest, the root entry is always
first, and a manifest symlink cannot overwrite another release file. The
installed-directory upgrade migration is exercised separately by
`../packaging_install_isolated/test_setup.py`.

Run the managed-display tests from the repository root with Erlang on `PATH`:

```sh
python3 apps/erm/test/desktop_isolated/test_managed_display.py
```

Alternatively set `ERL` and `ERLC` to explicit executable paths. This suite
compiles the real `erm_display.erl` with warnings treated as errors and runs it
in fresh VMs with private temporary homes. A recorded X11 probe and alternate
display socket inode verify that managed sessions use only the inherited
display/authority pair; failing probes never adopt a working alternate.
Greeter/session-host configuration also pins the display without the managed
flag. Permission, symlink, missing-value and remote-display cases fail before
running a probe. A legacy-discovery control demonstrates that the alternate
display fixture is usable outside managed mode.

Run the C-node identity test with libei installed:

```sh
apps/erm/test/desktop_isolated/run_identity.sh
```

Set `EI_INCLUDE` and `EI_LIBDIR` if libei lives outside the installed Erlang
tree. The test links the real libei library and checks the loopback C-node's
actual node, host, alive and PID identities, cookie and creation value. It
also verifies that ordinary desktop nodes keep libei's prior host-selection
behavior. No distribution connection or EPMD process is opened.

Neither suite authenticates a user or runs a real Xorg/systemd graphical
session. Hardware/PAM/login smoke testing remains a separate host check.

## Tmux staging requirements

Staging requires the complete inner/outer/common tmux configuration and default
workspace YAML, plus an executable `priv/bin/erm_tmux_server`. Missing or
nonexecutable server ownership helpers fail before desktop launchers are staged.
