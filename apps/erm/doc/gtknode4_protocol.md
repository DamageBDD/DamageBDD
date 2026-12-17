# gtknode4 protocol v1

This is the native contract required by `gtknode4.erl` and `gtkgs.erl`.
The C-node is a distributed Erlang endpoint; the local Erlang port owns only
its operating-system lifetime and output stream.

## Handshake

After connecting to the Erlang node, send one of these messages to the
registered Erlang controller (`gtknode4` by default):

```erlang
{gtknode4, hello, 1, {CRegisteredName, CNode}, CapabilitiesMap}.
```

or:

```erlang
{gtknode4, hello, 1, CNode, CRegisteredName, CapabilitiesMap}.
```

The preferred capability map is:

```erlang
#{
    gtk_version => {4, Minor, Micro},
    protocol_version => 1,
    widgets => [window, box, flow_box, button, label, entry, text_view, list_view,
                scale, picture, scrolled_box, map],
    dialogs => alert_dialog,
    snapshot => true,
    inspect => true,
    test_injection => TestMode,
    renderer => RendererName
}.
```

The C-node must accept registered sends at `{CRegisteredName, CNode}`.

## Calls, casts and replies

```erlang
%% Erlang -> C-node
{gtknode4, call, Ref, Command}.
{gtknode4, cast, Command}.

%% C-node -> Erlang controller
{gtknode4, reply, Ref, Result}.
```

Every call must receive exactly one reply. A cast receives no reply.
Unknown commands return:

```erlang
{error, {unsupported_command, CommandTag}}.
```

## Canonical commands

### Create

```erlang
{create, NativeId, NativeType, ParentNativeId | root, PropertiesMap}
    -> {ok, NativeMetadataMap} | {error, Reason}.
```

`NativeId` is allocated by `gtkgs` and is stable for the lifetime of the
native object. `PropertiesMap.automation_id` must be applied as an accessible
or buildable identifier so screenshots and accessibility inspection can be
correlated with BDD objects.

Native types in v1 are capability-negotiated. The current desktop backend
advertises:

```text
window, box, flow_box, button, label, entry, text_view, list_view, scale,
picture, scrolled_box, map (when built with libshumate)
```

A `window` accepts one immediate native child. Create a root logical `frame`
under the window and append the remaining layout below it. A `box` maps to
`GtkBox`. This keeps the GS hierarchy stable while avoiding GTK4's removed
generic-container API.
Child layout keys such as `expand`, `border`, and `align` are interpreted when
the child is attached to its parent.

`flow_box` (logical `flow`) maps to `GtkFlowBox` and reflows its children as
available width changes. It accepts `min_children` and `max_children` (integers
from 1 to 16, with minimum no greater than maximum), `spacing` for both axes,
and boolean `homogeneous`. Defaults are one minimum and six maximum children
per line. GTK's implicit `GtkFlowBoxChild` wrappers are handled internally;
logical ownership, hide/show and destroy operations refer to the original
children. Selection is disabled on the wrapping container so focus belongs to
the actual buttons and fields inside each tile. Older native nodes which omit
`flow_box` from capabilities must be rebuilt before opening ERM Games.

A wrapped `label` accepts `{max_width_chars, N}` (1 through 4096). This
sets the natural width used when GTK lays out a flow box. Labels can still wrap
on narrow screens and fill available space on wide screens. Rebuild gtknode4
to use this hint. Older nodes ignore it and may stack panels sooner.

A `button` accepts `icon_name` for a themed GTK icon, including symbolic names
such as `media-playback-start-symbolic`. It replaces the visible text label.
Optional `icon_size` sets the image size in pixels (integer, 1 through 256);
it requires an icon on that button. A later `label` replaces the icon with text.
`tooltip` is the pointer/keyboard hint. Set `accessible_label` to the action name
and `accessible_description` to its explanation; these update GTK accessibility
properties independently of the visible content. Update these alongside the
icon when an action changes, such as Play becoming Pause. Native reads support
`icon_name`, `icon_size`, `label` and `tooltip`. Rebuild and restart gtknode4 before
using icon buttons; older binaries ignore these icon options.

An `entry` can opt into live updates with `{change_events, true}`. Native user
edits emit `changed` (canonical gtkgs `change`) with the current text. Updates
made through config do not emit this event. The option is false by default;
existing entry clients keep their original event behaviour. Masked secret
entries emit an empty text value so their contents do not enter event history.

`picture` maps to `GtkPicture`. ERM only passes normalized local image paths to
this object; network fetching/decoding remains outside the GTK process.

`scrolled_box` maps to a `GtkScrolledWindow` whose child is an internal
`GtkBox`. Logical children are appended to that inner box. This provides a
scrollable GS-style container without exposing a second native object ID.

`scrolled_box` and `list_view` accept `hscroll` and `vscroll` policies:
`automatic`, `never`, or `always`. Updating one preserves the other. Defaults
remain horizontal `never` / vertical `automatic` for `scrolled_box`, and
`automatic` on both axes for `list_view`. In gtkgs these are options on logical
`scrolled` and `listbox` objects.

`text_view` (logical `editor`) and `entry` accept boolean `editable`.
An editor with `editable => false` remains enabled, focusable and selectable
for copying diagnostics. Programmatic `text` updates still work. The `wrap`
boolean also applies to editors (`true` uses word/character wrapping, `false`
uses no wrapping). Native reads support editor `text` and `editable`, and
scrolled `hscroll`/`vscroll` return the policy atoms above. These options require
rebuilding the native executable as well as loading the Erlang changes.

### Chat UI capability

Native builds supporting ERM Chat advertise `chat_ui => 1` in the hello
capability map. These options are opt-in; existing ERM applications retain
their current behavior. Rebuild `c_src/gtknode4` and restart the GTK session
before starting a client which requires this capability.

| Logical widget | Option | Behavior |
| --- | --- | --- |
| `editor` | `{submit_on_enter, true}` | Bare Return or keypad Enter submits the current UTF-8 text. Shift+Enter and other modified Return keys retain normal editing behavior. |
| `window` | `{chat_shortcuts, true}` | Ctrl+N emits `new_chat`; Ctrl+L emits `focus_composer`; Escape emits `escape`. |
| `label` | `{selectable, true}` | Enables native selection and copying. |
| `label` | `{markup, PangoText}` | Validates Pango markup before applying it. Plain `label`/`text` updates clear the previous markup attributes. |
| `entry` | `{secret, true}` | Masks the text and sets the native input purpose to password. Activation events omit its text. |
| Any widget | `{clipboard_text, Text}` | Writes UTF-8 text to the widget display's clipboard. |
| `scrolled` or `listbox` | `{scroll_end, true}` | Moves to the end after the next layout/frame cycle. This is a one-shot action. |
| `scrolled` or `listbox` | `{scroll_value, Number}` | Restores a vertical scroll position after layout, clamped to the current range. Overrides `scroll_end` in the same update. |
| `scrolled` or `listbox` | `{follow_bottom, true}` | Follows appended content while the view is within 24 pixels of the bottom. Scrolling up releases the follow behavior; returning to the bottom resumes it. |

The canonical editor event is:

```erlang
{gtkgs, ComposerNameOrRef, keypress, Data, ['Return', Text]}.
```

Window shortcut events use the same shape, with `new_chat`, `focus_composer`
or `escape` as the key and `<<>>` as text. Held keys do not repeatedly submit.
While a text view has active input-method preedit text, Return and window
shortcuts are left to GTK so confirming/cancelling a composition does not send
a message. The owner decides what Escape means; ERM Chat stops waiting for a
synchronous request and does not claim server-side cancellation.

`markup` is formatted text only. It is parsed using `pango_parse_markup`,
without HTML links or external resources. Escape model/user text and generate
only supported Pango tags in the Erlang renderer. Invalid markup or a chat
option applied to the wrong widget type rejects configuration with
`{error, config_failed}`. For creation the error is `{error, create_failed}`.

Reads support `selectable`, `secret`, `submit_on_enter`, `chat_shortcuts` and
`follow_bottom` on the respective widget types. Scrolled objects also expose
`scroll_value` (number) and `scroll_at_end` (boolean, within 24 pixels). Read
these before replacing transcript widgets, then restore `scroll_value` when
the reader was above the bottom; use `scroll_end` when they were at the end.
`text` on a markup label
returns its displayed plain text. Do not prefill secret fields through GTKGS
options or diagnostics: the owning UI reads `text` explicitly on submission,
clears the entry immediately, and keeps credentials out of saved settings.

The scroll callbacks and keyboard controllers are disconnected before native
widget state is released, including when a window is closed with pending
scroll work.

When gtknode4 is built with libshumate, `map` maps to `ShumateSimpleMap` and
the hello capability map includes `libshumate => true`. Its canonical map
properties are `source_id`, `latitude`, `longitude`, `zoom_level`, and
`show_zoom_buttons`. The default source is libshumate's `osm-mapnik` source.
A user pan or zoom emits `map_changed` with the current source and viewport.

Clients MUST check the `widgets` capability list before relying on an optional
native type. A protocol-compatible but older C-node may omit newer widgets.

### Configure

```erlang
{config, NativeId, PatchMap} -> ok | {error, Reason}.
```

Canonical keys include:

```text
title, label, text, items, add, clear, enabled, shown, focus,
size, width, height, min_size, tooltip, accessible_label, accessible_description,
icon_name, icon_size, orientation,
expand, proportion, border, border_sides, align, selection,
source_id, latitude, longitude, zoom_level, show_zoom_buttons
```

### Read

```erlang
{read, NativeId, Property} -> {ok, Value} | {error, Reason}.
```

Reads must query the native object, not merely echo the last requested value.
That distinction lets BDD catch failed or transformed GTK mutations.

### Inspect

```erlang
{inspect, NativeId} -> {ok, NativeStateMap} | {error, Reason}.
```

Recommended state includes widget type, accessible role/name, visibility,
sensitivity, allocation, text/label, selection, parent and child order.

### Destroy

```erlang
{destroy, NativeId} -> ok | {error, Reason}.
```

Destroying a container destroys its native descendants. A user-initiated
window close emits a canonical `destroy` event before the native identifier is
forgotten.

### Renderer barrier

```erlang
sync -> ok | {error, Reason}.
```

`sync` is not merely a queue flush. Reply only after:

1. all commands received before `sync` have been applied on the GTK main
   context;
2. pending layout has completed; and
3. a frame-clock update/after-paint point has been observed for mapped roots.

This is the key BDD invariant: scenarios use `gtkgs:sync/0`, never sleeps.

### Snapshot

```erlang
{snapshot, NativeId, OptionsMap}
    -> {ok, SnapshotMap} | {error, Reason}.
```

Recommended response:

```erlang
#{
    png => PngBinary,
    width => Width,
    height => Height,
    scale => Scale,
    gtk_version => {4, Minor, Micro},
    renderer => Renderer,
    theme => Theme,
    font => FontDescription,
    locale => Locale,
    render_serial => Serial
}.
```

A visual BDD report must retain this metadata beside the PNG. Golden-image
comparisons are invalid when renderer profile metadata differs unless the
scenario explicitly permits it.

An open dialog is a separate native surface and therefore has its own capture
command:

```erlang
{snapshot_dialog, DialogId, OptionsMap}
    -> {ok, SnapshotMap} | {error, Reason}.
```

For a human checkpoint, start `gtkgs:message_dialog/3` in a helper process,
wait for `dialog_opened`, retrieve the ref from `gtkgs:active_dialogs/0`, call
`gtkgs:snapshot_dialog/1`, then use `gtkgs:respond_dialog/2` when test mode is
enabled. This avoids timing sleeps and does not pretend that the parent-window
snapshot contains a separate modal surface.

### Message dialog

```erlang
{message_dialog, DialogId, ParentNativeId, MessageBinary, OptionsMap}
    -> {ok, ResponseAtom} | {error, Reason}.
```

The C implementation must use an asynchronous response callback and keep the
protocol call pending until that callback completes. On GTK 4.10 and newer,
`GtkAlertDialog` is suitable; an implementation supporting older GTK4 minors
can use a `GtkDialog`/`GtkMessageDialog` response signal. It must never run a
nested blocking dialog loop or block the GTK main context.

Canonical options:

```erlang
#{
    caption => binary(),
    detail => binary(),                 % optional
    kind => information | warning | error | question,
    buttons => [ok | cancel | yes | no | help],
    modal => boolean(),
    default_response => atom(),
    cancel_response => atom() | undefined,
    auto_response => atom()             % test mode only
}.
```

When shown and closed, emit `dialog_opened` and `dialog_closed` events against
the parent native ID. Include `dialog_id` in both payloads.

```erlang
{dialog_response, DialogId, ResponseAtom} -> ok | {error, Reason}.
```

`dialog_response` and `auto_response` must be rejected unless the C-node was
started with `--test-mode`. The C-node must accept `dialog_response` as either
a call or cast.

Lifecycle cancellation is separate from simulated user input:

```erlang
{dismiss_dialog, DialogId} -> ok | {error, Reason}.
```

`dismiss_dialog` is accepted in every mode and must cancel/dismiss the native
dialog without recording an affirmative user choice. `gtkgs` uses its cast
form after a protocol timeout and when the process which opened a dialog dies.

### Test input injection

```erlang
{inject, NativeId, CanonicalEvent, PayloadMap} -> ok | {error, Reason}.
```

Injection is test-mode only. It must invoke the native GTK action path where
possible (`activate`, editable update, selection model update) rather than
only fabricating an outbound event.

## Events

```erlang
{gtknode4, event, NativeId, EventType, PayloadMap}.
```

The controller adds a monotonically increasing receipt sequence before
forwarding to subscribers:

```erlang
{gtknode4, event, Seq, NativeId, EventType, PayloadMap}.
```

Canonical v1 event types:

```text
click, doubleclick, keypress, change, configure, destroy,
dialog_opened, dialog_closed
```

Examples:

```erlang
{gtknode4, event, 2003, click, #{}}.
{gtknode4, event, 2004, keypress, #{key => return, text => <<"Alice">>}}.
{gtknode4, event, 2005, click,
    #{index => 1, text => <<"Nostr event">>, selected => true}}.
{gtknode4, event, 2000, configure, #{width => 720, height => 520}}.
```

Raw GTK signal names may be included as `PayloadMap.raw_signal`, but must not
replace the canonical event atom.

## Local executable command line

The supplied `gtknode4_port` worker launches:

```text
gtknode4
  --name gtknode4@HOST
  --peer app@HOST
  --register gtknode4
  --controller gtknode4
  --cookie-env GTKNODE4_COOKIE
  --protocol 1
  [--test-mode]
```

Read the cookie from the named environment variable. Do not require the
cookie in argv, where it is visible to local process inspection.


## Opt-in picture pointer events

The hello capability `pointer_events => true` advertises support for
`{pointer_events, true}` on GTKGS `picture` widgets (native `picture`). Pictures
remain passive by default. Event controllers are detached and their callbacks
disconnected before releasing the widget registry entry.

GTKGS forwards each event as `{gtkgs, NameOrRef, Event, Data, [Payload]}` using its
existing generic event mapping. All payloads contain `width`, `height` in widget
logical pixels and `button` (1 left, 2 middle, 3 right; touch can report 0).

| Event | Other payload fields |
| --- | --- |
| `pointer_drag_begin` | `x`, `y`: starting widget coordinates |
| `pointer_drag_update` | `dx`, `dy`: cumulative offsets from the start |
| `pointer_drag_end` | `dx`, `dy`: final cumulative offsets |
| `pointer_cancel` | `dx`, `dy`: zero; discard active gesture state |
| `pointer_scroll` | `dx`, `dy`: discrete scroll steps; ignore button |
| `pointer_doubleclick` | `x`, `y`: widget coordinates |

Offsets are cumulative to allow coalescing. Scroll uses GTK's discrete mode for
consistent wheel/touchpad zoom increments. Consumers must not reinterpret a
cancelled drag or a drag over the threshold as a click. These events are scoped
to the opted-in picture, not global input capture.

### Native transient authentication windows

Chat uses a separate `window` with `{modal, true}` and
`{transient_for_class, "erm-chat"}`. The GTK backend resolves the already-created
parent window by CSS class, sets `gtk_window_set_transient_for`, then
`gtk_window_set_modal`. If no such parent exists, creation fails instead of
showing an application-wide orphan modal. The login window belongs to Chat;
closing Chat destroys it without affecting other users of the shared GTK node.
Do not use `{modal, true}` on ordinary shared application windows.


## Local video and viewport control

The `video` widget capability adds GTKGS `video`, backed by `GtkVideo` and
`GtkMediaStream` (GTK 4.0+). Rebuild `apps/erm/c_src/gtknode4` to install the new
native executable. GTK's platform media backend and codecs are required for
actual playback; capability negotiation indicates the widget, not codec support.

```erlang
Video = gtkgs:create(video, Parent, [
    {file, "/absolute/cache/clip.mp4"}, {playing, false},
    {muted, true}, {loop, true}, {viewport, true}, {min_height, 420},
    {data, {video, Generation, EventId}}
]).
gtkgs:config(Video, [{playing, true}]).
```

`file` accepts an absolute local regular-file path, or an empty path to unload.
Remote URLs are rejected in GTKGS and the native node. Lens supplies only files
validated by its bounded media worker. Videos start paused and muted. `playing`,
`muted` and `loop` can be read and configured. Setting `playing=true` pauses other
native video widgets. Unmapping immediately pauses the stream; a 100 ms check
also guards minimized windows and content outside the viewport. Native video
controls participate in the same exclusive playback rule.
The bridge remembers each player's last positive volume. When an explicit
unmute encounters zero gain left by GTK media controls, it restores that
volume (initially 1.0); a nonzero volume remains unchanged. Reapplying
`muted=false` while already unmuted is not an unmute action and preserves zero
gain. Muting, loading, preloading and viewport changes never remove mute
automatically.

Backends advertising `video_audio=true` support
`gtkgs:read(Video, video_audio)`. This read-only map reports the decoder's actual
state: `available` (a stream exists), `prepared`, `has_audio`, `muted`, `volume`,
`playing`, `backend` (GTK implementation name), and `error` (a bounded UTF-8
message or `undefined`). `volume` and `backend` are `undefined` without a stream;
`muted` then reports the requested setting. An unprepared stream's `has_audio=false`
does not establish that the source is silent. These properties diagnose local
playback state; they do not assert that an OS audio output is connected or audible.

Opting into `viewport=true` emits this ordinary GTKGS event (no subscription
call is needed):

```erlang
{gtkgs, NameOrRef, viewport, Data, [#{fraction => 0.85, mapped => true}]}.
```

`fraction` is visible widget area divided by total widget area, clipped against
scroll windows, viewport widgets, overflow-clipping ancestors and the root
window. `mapped=false` includes hidden/unmapped/minimized windows; an off-screen
scroll child can be mapped with fraction zero. Occlusion by unrelated windows
is not measured. Changes are coalesced at 100 ms; movement below 0.5 percentage
points is suppressed, while reaching zero is always reported. Lens chooses the
most-visible eligible card, handles explicit pause and configures playback.
A stream or codec failure emits `video_error` once per loaded file, with arguments
`[#{source => Source, reason => media_decode_failed,
    message => <<"bounded GTK error message">>}]`, and pauses playback. This allows
the UI to explain a missing codec or invalid media instead of showing a silent
black frame. `reason=media_backend_unavailable` identifies GTK's built-in
`GtkNoMediaFile` fallback (no usable media backend, including `GTK_MEDIA=none`).
Clients should stop loading and report this local installation problem without
quarantining video URLs. Individual codec and file failures remain
`media_decode_failed`; classification never depends on translated error text.
Decoder preparation and failure do not emit user-pause `video_state` events.
`gtkgs:read(Video, viewport)` returns the same map directly.

The optional `video_preflight => true` capability adds decoder readiness:

```erlang
{gtkgs, Ref, video_prepared, Data,
 [#{source => Source, has_video => true, has_audio => false,
    duration_us => 6000000}]}.
```

This event is emitted once after the current `GtkMediaStream` has prepared,
including for paused, off-screen preloads. Assigning a file successfully does
not establish decoder readiness. Preparation neither plays nor unmutes media.
`has_video=false` identifies an unusable video stream; missing audio alone is
valid for a silent clip. Duration is the backend's microsecond value and may be
zero when unknown. A stream already reporting an error does not emit readiness.

`gtkgs:read(Video, video_source)` returns the source token, incremented whenever
the file is replaced or cleared. After assigning a file, clients record this
token and accept only `video_prepared`/`video_error` events with a matching token,
as well as their own widget and rendering-generation checks. This rejects
queued events from an earlier file on the same widget. Callbacks are detached
from replaced streams; destruction stops the timer and disconnects callbacks.
Preparation that completes during configuration is reported by the next native
tick after configuration finishes. Older backends omit this capability and
the source field; clients must not expect readiness events from them.

Scrolled containers support numeric `scroll_y` configuration and reads for
`scroll_y`, `scroll_max` and `viewport_height`, in logical pixels. Values are
clamped by the GTK adjustment. All widgets expose `allocated_height` and
`allocated_width` reads for retaining scroll position when older cards are
removed. These allocations become meaningful after GTK layout has run.

Native implementation references:
[GtkVideo](https://docs.gtk.org/gtk4/class.Video.html),
[GtkMediaStream](https://docs.gtk.org/gtk4/class.MediaStream.html),
[widget bounds](https://docs.gtk.org/gtk4/method.Widget.compute_bounds.html).


A real native regression harness is in `test/lens_video/test_gtk_video.c`.
It uses a deterministic `GtkMediaStream` subclass to check allocation clipping,
exclusive playback, pause when scrolled away/hidden, local-path rejection and
source cleanup independently of the machine's codec plugins. Build and run on
a desktop or under Xvfb, from the repository root:

```sh
cc -O0 -g $(pkg-config --cflags gtk4) \
  -I"$(erl -noshell -eval 'io:put_chars(code:root_dir()),halt().')/usr/include" \
  apps/erm/test/lens_video/test_gtk_video.c \
  apps/erm/c_src/gtknode4/gtknode4_motion.c \
  $(pkg-config --libs gtk4 x11) \
  -L"$(erl -noshell -eval 'io:put_chars(code:root_dir()),halt().')/usr/lib" \
  -lei -lm -pthread -o /tmp/erm-lens-video-test
xvfb-run -a /tmp/erm-lens-video-test
```

### Compact media layout

The optional hello capability `lens_layout => true` advertises these additions:

| Option | Target | Behavior |
| --- | --- | --- |
| `{icon_name, "media-playback-start-symbolic"}` | Button | Uses a native theme icon in place of its text child. Reconfiguration replaces the icon; configuring `label` alone restores text. Include `tooltip` and `accessible_label` with a human-readable action. |
| `{max_width, 680}` | Frame/native box, at creation | Centers an inner box capped to this logical-pixel width, shrinking to the space available. The limit can subsequently be configured from 1–16384. An ordinary box cannot acquire the wrapper through configuration; recreate it with the option. Child minimum widths still apply. |
| `{lens_shortcuts, true}` | Window | Emits `keypress` arguments `[next, <<>>]` for Down/Right, `[previous, <<>>]` for Up/Left, `[toggle_play, <<>>]` for Space, `[toggle_mute, <<>>]` for M. Defaults off. |

`max_width` applies to content inside the frame, whereas `allocated_width`
reports the frame's full allocated width. `icon_name`, `max_width`, and
`lens_shortcuts` are also readable properties on their supported targets.
Check the capability before configuring these options on an older native node.
Independent `hexpand`/`vexpand` options keep toolbar buttons compact without
changing layout defaults for other applications. `classes` replaces a widget's
CSS classes; `class` adds and `remove_class` removes classes. These existing
options, plus tooltip and accessibility labels, do not require the new capability.

Shortcuts ignore modified keys, text fields, text editors, sliders, and list
selection. Space retains focused-button activation. A held shortcut is handled
once until release; controllers are disconnected when their widget is destroyed.

Native video controls emit `video_state` with
`[#{changed => playing | muted, playing => boolean(), muted => boolean()}]`
when the stream changes outside
programmatic configuration or viewport gating. Use the event's normal widget
`data` to reject stale feed generations and keep external play/mute controls
synchronized. Only `changed=playing` expresses a playback action; changing mute
on a paused clip must not pause global playback. A fully clipped/unmapped play
request is rejected before pausing any other video. Visibility pauses,
exclusive-playback pauses of other videos, and
`config` calls do not emit this user-control notification.

Native regression tests: `sh apps/erm/test/lens_layout/run.sh` exercises real
GTK accessibility labels, icon replacement, 360/1280/1880-pixel allocations,
limit changes, keyboard focus, and widget cleanup. The existing
`test/lens_video/test_gtk_video.c` also checks video state notifications and
suppression during programmatic playback/visibility changes.
