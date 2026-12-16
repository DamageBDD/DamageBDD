# ERM Lens interface refresh

Based on `latest-erm.tar(20261216-003234).gz`. Apply this patch to the
December 16 source with the earlier Lens Shorts changes already present.

## What caused the oversized controls

The old shared button helper set `expand=true`. GTKGS maps that option to
both horizontal and vertical expansion. Toolbar buttons therefore requested
the spare height that should have belonged to the feed. The old CSS set a
dark background on the root while leaving button backgrounds to the desktop
theme, producing light controls inside a dark window.

Lens now gives controls explicit sizing and applies its own scoped visual
styles. The interface remains Erlang and native GTKGS; Python is not used to
render the interface. Existing local media preparation is unchanged.

## Interface behavior

- A charcoal surface, violet selected tabs and visible keyboard focus remain
  consistent with both light and dark desktop themes.
- Header, feed and footer share a centered column capped at 640 pixels. The
  layout contracts for narrow windows; toolbar controls do not consume spare
  vertical space.
- Symbolic action icons have tooltips and accessible names. Previous/next
  controls move between feed pages; scrolling selects the visible video.
- Space toggles playback, M toggles sound, and Left/Right move between pages.
  These shortcuts do not intercept typing or controls with their own key use.
- Only the selected visible video plays. Native player pause/mute actions
  synchronize with the toolbar; preloading stays bounded by configuration.
- Loading, empty Following, relay failure and local verification failure have
  distinct messages. Feed details contains the diagnostic counters.

This is a native GTK interface, including the video widget and viewport
visibility checks. It does not embed a browser or replace the existing Nostr
ranking and validation rules.

## Build and deploy

From the DamageBDD checkout:

```sh
git apply --check ~/Downloads/erm-lens-ui-refresh-20261216.patch &&
git apply ~/Downloads/erm-lens-ui-refresh-20261216.patch &&
make -B -C apps/erm/c_src/gtknode4 &&
rebar3 compile
```

Restart the development VM after rebuilding. If Lens runs from
`/opt/erm-user`, rebuild and install the updated userspace package first;
compiling the checkout does not replace that installed release. Then restart
the user service:

```sh
systemctl --user restart erm-user.service
```

The repository's existing Arch build entry point is:

```sh
apps/erm/packaging/userspace/build.sh pkg --target arch
```

Install the resulting package through the normal package workflow before
restarting the service. This patch does not install or restart your desktop.

Update the native `gtknode4` binary together with the Erlang modules. The
new native options are opt-in and do not change layout defaults for other
ERM applications.

## User configuration

The standalone package reads `$XDG_CONFIG_HOME/erm/user.config`, defaulting
to `~/.config/erm/user.config`. Merge this entry into its existing `erm`
application section. Preserve other applications, credentials, relay choices
and custom settings; do not create a duplicate `lens` entry.

```erlang
{lens, #{
    enabled => true,
    show_on_start => true,
    feed_mode => shorts,
    autoplay => true,
    muted_video => true,
    preload_ahead => 2
}}
```

`show_on_start=false` keeps background fetching enabled without opening a
window. `autoplay=false` requires an explicit play action. Preloading remains
bounded; it does not mean every returned clip is downloaded.

## Empty feeds and verification

The reported screenshot contained zero cached events and 13,653 rejections.
The subsequent live status confirmed the blocking reason:
`{error,schnorr_verifier_unavailable}`. The relays were responding, but the
installed service could not verify the events. This is separate from the
layout failure and cannot be fixed by changing the theme or relay list.

Inspect the running service rather than a second development VM:

```erlang
erm_lens_feed:status().
erm_lens_sync:status().
erm_lens:status().
```

The refreshed feed diagnostics classify rejection reasons and report local
signature-verifier availability. Signature validation remains mandatory;
the interface never bypasses it to fill an empty screen. Relay availability
and author-hosted media availability still determine live content.

Both standalone releases include `{nostrlib, load}`. The umbrella already
owns the verifier at `apps/nosternity/src/nostrlib_schnorr.erl`. Compiling
Nosternity alone leaves the `nostrlib` application missing from relx.
The userspace build exposes this source through a relative link in
`apps/erm/packaging/userspace/nostrlib/src` and a small OTP application
descriptor. Only the verifier ships from this library. The desktop does
not start Nosternity, Damage or ECAI.

An existing `nostrlib` project application, checkout or declared dependency
takes precedence. Keep its pin. The bundled source needs no dependency
download or lockfile change. Preserve Git symlinks when copying the tree.
For the bundled build, check the link from the DamageBDD root and rebuild.

```sh
test -f apps/erm/packaging/userspace/nostrlib/src/nostrlib_schnorr.erl
apps/erm/packaging/userspace/build.sh pkg --target arch --arch x86_64
```

Release verification requires exactly one `nostrlib_schnorr.beam`, the
`verify/3` export, a boot code path and a preload entry. Removing the
release goal would leave Lens unable to verify incoming events.

After rebuilding and reinstalling, check the actual service:

```erlang
erm_lens_nostr:verifier_status().
erm_lens_feed:status().
erm_lens:show().
```

The verifier should report `available => true`. New valid relay events should
increase `verified`; some malformed or invalid events may still be rejected.
Availability is a module/API check, not a promise that every relay sample
contains playable clips.

## Validation

The isolated Lens suite passes all 145 tests. The new release-verifier suite
and existing release boot-graph suite pass 20 tests combined. A signed NIP-01
fixture passes with the real upstream `nostrlib_schnorr` implementation and
fails after signature tampering; the missing-dependency path also fails closed.

Native rendering was exercised at 360, 480, 1280 and 1880 pixels wide, with
empty, populated and verifier-unavailable feeds. The harness uses the real
Erlang UI, GTKGS bridge and GTK video decoder with clearly labeled generated
test footage. It checks dimensions, overflow, compact controls, one playing
video, pause/resume and playback transfer after scrolling. The screenshots
are fixture captures, not evidence of successful live relay ingestion.

Run the repeatable checks from the checkout root:

```sh
escript apps/erm/test/run_lens_tests.escript
python3 apps/erm/packaging/userspace/test_lens_verifier_release.py
python3 apps/erm/test/release_verifier_isolated/test_verify.py
apps/erm/test/lens_layout/run.sh
python3 apps/erm/test/lens_ui_isolated/run.py --out /tmp/erm-lens-captures
```

See `test/lens_ui_isolated/README.md` for native test dependencies. Python is
used only for this test orchestration; the UI remains Erlang/GTK. Testing here
used OTP 27 and GTK 4.18.6. A full DamageBDD build, the user's OTP 29 installed
release and live relay ingestion still require verification on that checkout.

## Design references

The design follows GTK's explicit expansion controls and GNOME guidance for
adaptive content widths, concise controls, keyboard access and dark styling
for image/video applications:

- [Adaptive layouts](https://developer.gnome.org/hig/guidelines/adaptive.html)
- [Buttons](https://developer.gnome.org/hig/patterns/controls/buttons.html)
- [UI styling](https://developer.gnome.org/hig/guidelines/ui-styling.html)
- [Rebar dependency declarations](https://rebar3.org/docs/configuration/dependencies/)
- [Upstream nostrlib source](https://github.com/erlang-punch/nostr/tree/6b4040a861e917d23eef3a46d8996ae5a1da625b/apps/nostrlib)
