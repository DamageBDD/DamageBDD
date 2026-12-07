# Standalone release packaging checks

Run `apps/erm/test/release_packaging_isolated/run.sh`. The command fixtures check
release/package selection, automatic native build and post-release staging,
failure propagation, and that the tar contains assets added by staging. They
do not compile the desktop, install packages, or contact system services.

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
