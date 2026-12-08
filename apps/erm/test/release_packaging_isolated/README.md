# Standalone release packaging checks

Run `apps/erm/test/release_packaging_isolated/run.sh`. The command fixtures check
release/package selection, automatic native build and post-release staging,
failure propagation, and that the tar contains assets added by staging. They
do not compile the desktop, install packages, or contact system services.
They also verify matched OTP/emulator selection, explicit build options,
preserved Rebar arguments and symlink basename, and early failures. Inherited
runtime flags are removed while HOME, proxies, compiler options and explicitly
selected build tuning are retained. These command fixtures do not establish
which VM runs; the actual-runtime tests below cover that separately.

With Erlang on `PATH` and `REBAR3=/absolute/path/to/rebar3`, the suite extracts
that Rebar archive into a temporary directory and uses its actual configuration
and profile-merging APIs. It verifies both standalone releases, the existing
parent config script bindings, and exclusion of the inherited Damage release,
overlay, package service and installation hooks.

For an additional check against the installed packaging plugin, set
`ERM_TEST_PKG_SOURCE=/absolute/path/to/rebar3_pkg_prv.erl`. The suite compiles
that source only in memory, tests its actual release selection and package
destination logic, and verifies the FPM payload has no Damage service unit.
Use the source from the same DamageBDD/rebar3_pkg revision as the build. Tests
do not change the plugin cache or fetch dependencies.

The scoped config is evaluated inside the test's real Rebar/OTP environment,
including its compiler preflight. Separate failure-injection checks in
`../build_toolchain_isolated` exercise missing or unusable compiler metadata,
modules and APIs in private temporary trees without modifying the system OTP.
That directory also contains `test_runtime_selection.py`, which reproduces
wrong-runtime Rebar startup using a private compiler-free OTP tree and verifies
the production launcher's explicit and automatic development-OTP selection.

With `fpm` and `bsdtar` on `PATH`, the suite also builds small real Arch packages,
reads their `.INSTALL` members, and invokes `post_install` and `post_upgrade`
from those generated scripts in a shell. It checks both version upgrades and
same-version reinstalls, plus preservation of an explicitly supplied upgrade
hook. `ERM_TEST_FPM=/absolute/path/to/fpm` can select a particular FPM executable.
These two tests use temporary marker payloads and log-only scripts. A third
test, enabled by `ERM_TEST_PKG_SOURCE` and `escript`, generates the real provider
runner and exercises the actual ERM setup in an offline fixture. It reproduces
the provider's `cp -a` from a source hook directory/file at `0700`, verifies those
modes in the real archive, and checks that an upgrade makes the hook executable
and repairs the package's declared directories. Only that fixture's recorded
`systemctl --root` commands are used. No test invokes pacman or live services.
Missing prerequisites skip the applicable tests explicitly. The command
fixtures separately verify that the
package build routes FPM through the ERM adapter, preserves arguments and exit
status, and leaves Debian/RPM commands and explicit upgrade hooks unchanged.
