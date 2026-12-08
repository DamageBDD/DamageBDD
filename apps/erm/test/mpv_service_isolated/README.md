# Managed MPV ownership regression tests

Run `./run.sh` with OTP on `PATH`. The real service ownership module is exercised
against a fixed systemctl/systemd-run protocol fixture; the real process owner
is also compiled with warnings treated as errors. The tests cover service
ownership arguments, exact user-runtime gating, live/pending unit adoption,
manager failure, launch failure without a fallback, concurrent creation,
recovery of a failed unit, explicit stop, and literal dollar-containing paths.

No MPV process or real user-manager unit is started. Actual playback continuity
and logout behavior need a graphical systemd session; this suite does not
pretend to verify those host behaviors in the build sandbox.
