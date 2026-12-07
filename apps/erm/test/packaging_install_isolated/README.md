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

No live display manager is stopped or enabled. The separate helper also supports
actual `systemctl --root` image validation; this checks persistent unit links
without contacting a running service manager.
