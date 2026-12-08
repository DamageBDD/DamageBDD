# Build toolchain guard checks

Run with a complete Erlang installation and the actual Rebar escript:

```sh
REBAR3=/absolute/path/to/rebar3 python3 apps/erm/test/build_toolchain_isolated/test_toolchain.py
```

`erl` is selected from PATH, or `ERM_TEST_ERL` can select an explicit executable.
`ERM_TEST_REBAR_RUNTIME` optionally points to an already extracted Rebar escript
archive containing `rebar/ebin/rebar_config.beam` and its sibling dependencies.
Otherwise the selected Rebar archive is extracted into a private temporary tree.

Each case starts a fresh actual OTP VM, loads actual Rebar configuration code,
and evaluates the complete shipped `build.config.script`. The parent project
configuration writes a marker only when the compiler guard allows it to run.

The checks cover a complete toolchain, missing `compiler.app`, absent or
unloadable `compile.beam`, missing compiler APIs, a compiler whose API cannot
compile, and an unrelated custom `ERL_COMPILER_OPTIONS` parse transform that
must not affect the dependency-free probe. All failures must precede parent
configuration evaluation. No guard case may write a BEAM into the project.

Failure injection removes a compiler code path in that child VM, copies metadata
into a private shadow directory or loads a small in-memory compiler stub. It
never changes the installed Erlang files, global Rebar configuration or caches.
These test the adapter in the selected OTP version; they do not reproduce a
specific broken host installation or build the production ERM release.
