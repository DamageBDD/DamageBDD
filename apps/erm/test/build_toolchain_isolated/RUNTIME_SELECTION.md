# Actual build-runtime selection checks

Run against a complete OTP and the actual Rebar escript:

```sh
ERM_TEST_OTP_ROOT=/absolute/path/to/erlang \
REBAR3=/absolute/path/to/rebar3 \
python3 apps/erm/test/build_toolchain_isolated/test_runtime_selection.py
```

Alternatively, `ERM_TEST_ERL` or `erl` on PATH can identify the reference OTP.
Each test uses the production `build.sh`, `rebar3.sh` and `build.config.script`
copied into a temporary project. Real Rebar evaluates the actual adapter.
The parent project configuration writes runtime evidence and halts immediately,
before plugin loading, dependency retrieval or release creation.

The regression control creates a private compiler-free OTP root from symlinks
to the real runtime and applications except the compiler. Its own `erl` launcher
selects that root. Invoking the full installation's actual `escript` with
`ESCRIPT_EMULATOR` pointing to this private launcher reproduces a compiler-free
Rebar VM even though the full development OTP is available.

The remaining checks establish that:

- An explicitly selected complete OTP wins over inherited release variables,
  startup flags, emulator overrides and a contaminated PATH.
- Automatic PATH discovery skips the compiler-free first candidate.
- A `rebar3` symlink to a versioned archive retains its supported entry basename.
- The OTP-selection probe and real Rebar ignore `.erlang` startup files in HOME
  and the project. A plain `erl` control first proves the fixture runs, writes a
  marker, prints a message and halts; the build then succeeds without those effects.
- An incomplete explicit root fails without silently falling back.
- Explicit build-only flags and library paths reach the actual Rebar VM.
- HOME, proxies, global Rebar configuration, diagnostics and compiler options
  remain available, while inherited VM startup flags and libraries are cleared.

All configuration and code-path fixtures are private. No system OTP files,
user configuration, caches, installed services or project BEAM files are changed.
These tests validate launcher selection with the chosen real OTP version; they
do not claim to run the user's machine or compile the complete ERM release.
