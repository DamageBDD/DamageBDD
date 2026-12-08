# Installation and login-manager checks

Run from the full repository root:

```sh
python3 apps/erm/test/packaging_install_isolated/test_setup.py
python3 apps/erm/test/packaging_install_isolated/test_login_manager.py
```

These execute the real setup and boot-selection shell scripts against private
`--root` trees and recorded systemctl commands. They cover standalone payload
installation, globally enabled graphical user units, config preservation,
release upgrades, both installer entry paths, explicit/default login-manager
policy, manager preflight, consent, saved state, restore and rollback.

Setup and activation fixtures execute the real launcher's shell-only
`check-release` mode. Missing active desktop boot files and payload paths left
at mode 0600/0700 are rejected before source install or boot-selection mutations;
validation does not silently change their permissions. Package post-install
separately repairs old directory modes from the staged
`share/erm-desktop/public-directories.manifest` before running that validation.
The upgrade fixture reproduces extraction which replaces files but retains
existing 0700 directories. Tests verify the declared directories become 0755,
reinstallation is idempotent, private files and unlisted directories retain
their modes, and a missing, malformed, writable or symlinked manifest fails
before any directory is changed. A FIFO manifest is rejected without waiting
for a writer. Directory ownership, parent components and
all declared targets are checked before repair; source/tar install never uses
this migration. The offline fixture's
Erlang executables fail if called, so successful offline activation also checks
that release preflight does not boot Erlang or require the target architecture.

On a live installation, manager activation additionally runs the normal
`erm-desktop check` as `erm-greeter` through `runuser`, rather than testing only
as root. This catches ancestor permissions and actual runtime access for the
account which will run the login UI. That live account/PAM step is not performed
by these offline tests.

No live display manager is stopped or enabled. The separate helper also supports
actual `systemctl --root` image validation; this checks persistent unit links
without contacting a running service manager.
