# ECAI Flow native client

Flutter source for Android, iOS, Linux, macOS and Windows host projects. This is
not a WebView wrapper. The browser companion is separate and uses the same API.

```sh
python3 tool/bootstrap.py
flutter analyze
flutter test
flutter run --dart-define=FLOW_API_URL=https://YOUR_HOST/ecai/flow/v1
```

For a local desktop demo, start `node tools/ecai-flow/serve.mjs` from the bundle
root in a second terminal, then use:

```sh
flutter run -d linux --dart-define=FLOW_API_URL=http://127.0.0.1:8787/ecai/flow/v1
```

Replace the desktop target on macOS or Windows. HTTP is accepted only in debug
mode for loopback or the Android emulator host. Use HTTPS for release builds and
physical devices. Do not commit real credentials into Dart defines or URLs.

The token is memory-only. Receipts are unsigned practice records; copy their JSON
to preserve them before closing the app. No automatic merge, deployment, money
movement, real-world outcome or offline write is implemented.

The build environment did not have Flutter, so the application has not been
analyzed, tested, compiled or device-verified here. Platform host generation,
SDK resolution, permissions, signing and distribution remain local build steps.
See `../../ECAI_FLOW_QUICKSTART.md` and `../../docs/ecai/ECAI_FLOW.md` for scope,
operating limits and verification instructions.
