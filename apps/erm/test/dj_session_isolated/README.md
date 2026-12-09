# Autonomous DJ session tests

From the repository root with Erlang and built JSX available:

```sh
ERL_LIBS=_build/default/lib apps/erm/test/dj_session_isolated/run.sh
```

The runner compiles the real session coordinator with warnings as errors. Its
intent, matching, playback and capture fixture is isolated in a temporary VM;
it is never placed on the production application path.

The suite checks lazy startup, explicit requests, exact-entry EOF progression,
MPV keep-open EOF progression, manual pause/stop, foreign events, stale worker
results, cancellation, missing matches, playback failures and bounded voice
request activation. A Unix-socket fixture also verifies the actual JSON property
subscriptions and event path when the host permits local socket binding. Hosts
that deny Unix socket binding omit that fixture; this does not verify real MPV
or audio output.

`apps/erm/test/erm_dj_voice_tests.erl` separately tests the production voice
adapter against temporary executable fixtures, including cancellation and audio
cleanup when its worker is killed. A local microphone, actual Whisper model and
native GTK session still require a desktop smoke test.
