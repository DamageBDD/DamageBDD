# ERM Chat

A native GTK4 conversation interface for ECAI, built with `gtkgs`. It uses the
familiar chat layout: conversation sidebar, spacious transcript, Markdown/code
blocks, and a multiline composer. The application identifies itself as **ECAI**
and **ERM Chat**. It connects to your ECAI service and account.

## Build and open

From the root of the DamageBDD checkout, build both the ECAI service and ERM.

```sh
rebar3 compile
rebar3 as erm compile
```

Deploy the updated ECAI service and assets alongside the ERM user release.
An existing GTK node with `chat_ui => 2` is sufficient. For an older node, run
`make -C apps/erm/c_src/gtknode4` and restart the GTK session.

For a separate ERM development shell, keep using the existing profile:

```sh
export ECAI_API_URL=http://127.0.0.1:9003
read -rsp 'ECAI API token: ' ECAI_API_TOKEN
export ECAI_API_TOKEN
rebar3 as erm shell
```

`read -s` is a Bash builtin. The token remains in that shell's environment; it is
not written into a source or configuration file by this client.

In the ERM shell:

```erlang
erm_chat:show().
```

You can also select **ECAI Chat** in the existing ERM launcher or the tray's
**Apps** menu.
In an existing desktop user service, rebuild/redeploy the user release through
your normal packaging flow, then open its shell and call `erm_chat:show/0`.

All chat windows share one GTK node. Opening a window can start GTK on
demand through `erm_sup:start_gtknode4_on_demand/0` in a desktop session.
Restarting the shared GTK session also closes its other windows.

## Connection settings

With no token, the application automatically opens its **Sign in to ECAI**
native modal. Enter the account email and password; the client requests a
bearer from `POST /accounts/auth/` on the configured gateway and then loads
conversations. Click **Use bearer token** to open the original **Connection**
panel instead. Its token entry is masked, cleared immediately after reading,
and excluded from keyboard activation events. There is no local credential or
conversation-history file.

Configuration precedence is defaults, `ECAI_API_URL`/`ECAI_API_TOKEN`,
`application:get_env(erm, chat)`, then explicit startup options.

```erlang
erm_chat:start(#{
    base_url => <<"http://127.0.0.1:9003">>,
    token => Token,
    timeout_ms => 120000,
    reply_timeout_ms => 330000,
    connect_timeout_ms => 5000,
    max_response_bytes => 8388608
}).
```

The default base URL is the standard local ECAI listener on port **9003**.
Use HTTPS for a remote server, for example `https://ecai.example.net`. A reverse
proxy prefix such as `https://example.net/services/ecai` is also supported;
the standard `/ecai/...` paths are appended to that prefix.

TLS checks the certificate and hostname against the runtime's trusted CA set.
Plain HTTP is accepted only for loopback addresses. Redirects are rejected.
An existing token is retained for same-origin connection edits when the token
field is blank. Changing scheme, host, or port requires explicitly supplying a
token for the new server. Connecting clears the displayed account cache.

For a private service reached through an SSH tunnel, use its loopback URL.
The client does not add an insecure TLS bypass or a direct Ollama fallback.

## Interaction

| Control | Behavior |
| --- | --- |
| New chat / Ctrl+N | Opens a local empty draft. ECAI creates a durable conversation on first send. |
| New window | Opens an independent blank chat. Also available as **New ECAI Chat window** in the tray. |
| ↗ Open in new window | Opens the saved conversation in a second window. Use Refresh history to see later turns from another window. |
| Indexed / Direct | Chooses the retrieval mode for new messages in this window. |
| Enter | Sends the composer text. |
| Shift+Enter | Inserts a newline. |
| Ctrl+L | Focuses the composer. |
| Escape / Stop waiting | Ends the client wait for the current request. See recovery below. |
| Search conversations | Press Enter to search private server history; clear and press Enter to restore the list. |
| Title | Edit and press Enter to rename the conversation. |
| Pin / Unpin | Updates the server's pinned flag. |
| Delete | A second click confirms deletion of the selected conversation. |
| ECAI / personality button | Opens the personality and project selectors. |
| Copy text / Copy Markdown | Copies the displayed reply as text or the entire original reply with Markdown. |
| Copy code | Copies a code block with its original whitespace. |
| Review in terminal… | Opens a local review prompt for a supported shell snippet. |
| Load earlier messages | Expands the transcript by another 100 messages. |
| Sidebar button | Hides or shows the sidebar for narrower windows. |

Personality choices come from the authenticated account's owned-personality
endpoint. Projects come from the ECAI project list. Selecting a project or
personality updates the current conversation, or the new draft before creation.
The standard conversation API controls the model; it does not accept a model
parameter, so this UI does not offer an unrelated provider/model dropdown.

Draft text is retained when switching conversations within the running UI.
Drafts are memory-only and do not survive closing ERM Chat. Sent messages and
conversation metadata are durable server history and are reloaded from ECAI.
The sidebar requests up to 100 conversations, which is the server's maximum
in the supplied API. Search can locate older conversations; there is no cursor
pagination route in that version of the server.

Markdown supports headings, paragraphs, lists, quotes, rules, bold, italic,
inline code, and fenced code blocks. Code blocks have horizontal scrolling and
preserve the code text when copied. Links are displayed as readable text plus
their URL. Tables, embedded images, and clickable links are outside this native
Markdown subset. All model-produced markup is escaped before Pango rendering.

### Windows and retrieval

New windows inherit the current connection, in-memory credentials and retrieval
mode. Each owns its draft, selection, request workers and history view. Opening
a saved conversation performs a read. It never sends the original prompt again.
Closing the primary window hides it for the launcher. Closing an additional
window releases its local state. **Disconnect** affects only that window.

**Indexed** is the default. It searches authorised indexes and uses ECAI
learning when available. The **Learning** label indicates that learning
supplied context. **Model fallback** means the server used the configured
model without retrieved evidence. Configuring a list of index IDs limits
retrieval to that selection.

Choose **Direct** to skip retrieval. Set `indexes => none` in the ERM
`chat` settings to start in Direct mode.
The choice is captured on Send, even while creating a new conversation.
Direct includes recent turns from the current conversation and the selected
personality and project instructions. It skips knowledge lookup and searches of
other chats. Account authentication, saved history and compute charges still
apply. A failed indexed request never starts a second, paid Direct request.

### Local command review

ERM offers review only on assistant replies. Use complete fenced blocks marked
`sh`, `bash` or `shell`, or lines explicitly prefixed with `$ ` in plain text,
console blocks or unlabelled fences. Mixed console transcripts, incomplete
fences, truncated replies, control characters and non-ASCII snippets remain
copyable. Preview is limited to 4096 bytes and 20 estimated display rows.

**Review in terminal…** opens a fresh `st` or `xterm` on the local X display.
The reviewer uses Bash. Read every line, including redirects and substitutions.
Press Enter to cancel or type **RUN** and press Enter to execute the displayed
script in your home directory as your desktop user. The script can change
files, use the network and access your account's data. The confirmation prompt
is not a sandbox. Output stays in the terminal. The browser and HTTP API have
no command execution action.

## Reply and recovery semantics

The verified ECAI conversation API returns a complete JSON reply. It exposes
neither a token stream nor a generation-cancellation endpoint. While waiting,
the UI shows a thinking state and keeps navigation responsive.

The default message deadline is 330 seconds, allowing for account payment,
generation and storage. Other requests default to 120 seconds. An explicit
`timeout_ms` applies to both unless you also set `reply_timeout_ms`.

If ECAI generated a reply but could not save it, ERM keeps the answer in
that window and marks it as unsaved. Copy it before closing the window or
changing accounts. Later turns may lack that context. ERM never resubmits
the message automatically.

ECAI saves the user message **before** calling its generation backend. A timeout,
lost connection, or server error can therefore mean that the message is already
saved, and a reply might still be produced. The client makes no automatic write
retries and does not silently resend such a message.

After **Stop waiting** or an uncertain send failure:

1. The HTTP worker closes its connection. This does not claim to stop ECAI's
   server-side generation.
2. The client reloads saved history and keeps that conversation's send control
   locked while its reply remains uncertain.
3. **Check reply** reloads the server history again. An unambiguous new user and
   assistant pair resolves the pending state.
4. **Try in new chat** copies the prompt into a new, unsent draft. Review it and
   decide whether to send it. The original conversation is kept.

Other clients can interleave messages. A billing idempotency key cannot pair
saved messages after a lost response. Only an exact new
user/assistant pair after the saved sequence baseline resolves a lost response.
A direct successful POST supplies its own explicit paired messages and is
accepted even when another client's messages interleave.

If conversation creation fails or is stopped, the prompt is still unsent: the
controller starts sending only after it receives a successful create result.
The prompt returns to its draft. A lost creation response can leave an empty
conversation on the server; refresh history to inspect it.

Each request belongs to its original conversation. Switching or opening another
chat cannot redirect a late reply. Request references, per-conversation read
generations, and sidebar generations reject stale results. Metadata changes
and deletion block simultaneous sends to that same conversation. Closing the
window terminates the linked request workers; GTK session loss closes the UI
rather than keeping invalid widget handles alive.

## Standard API routes used

| Method | Route | Purpose |
| --- | --- | --- |
| GET | `/ecai/chat` | Check `retrieval.direct_chat` before sending a Direct prompt |
| GET | `/ecai/conversations?limit=100` | History list |
| POST | `/ecai/conversations` | Create |
| GET | `/ecai/conversations/:id` | Metadata and saved messages |
| POST | `/ecai/conversations/:id/messages` | Send `{message, indexes?}` |
| PATCH | `/ecai/conversations/:id` | Rename, pin, personality, project |
| DELETE | `/ecai/conversations/:id` | Delete |
| POST | `/ecai/conversations/search` | Private history search |
| GET | `/ecai/conversations/personalities` | Owned personalities |
| GET | `/ecai/projects` | Project list |

Direct sends `"indexes": "none"` and requires matching `selection.mode` and
`retrieval.selection.mode` values of `"none"` with `retrieval.count` equal to
zero. A missing capability stops the prompt before submission. An unconfirmed
reply requires checking saved history before resending.

## Modules and native changes

- `erm_chat`: on-demand OTP controller, native layout, request ownership and UI
  state. It becomes a temporary dynamic child of `erm_sup` when that supervisor
  is running; closing the window does not restart it.
- `erm_chat_api`: bounded HTTP/JSON client using the existing Gun/JSX dependencies.
- `erm_chat_markdown`: bounded pure Erlang Markdown parsing and safe Pango text.
- `erm_chat_terminal` detects reviewable snippets and launches the local confirmation prompt.
- `priv/chat/chat.css`: scoped dark GTK stylesheet.
- `gtknode4_chat.h`: opt-in keyboard, IME, clipboard, selection, secret-entry and
  scrolling support. The native node advertises `chat_ui => 2`.

Public lifecycle and automation calls:

```erlang
erm_chat:show().
{ok, Pid} = erm_chat:new_window().
erm_chat:open(Pid, ConversationId).
erm_chat:status(Pid).
erm_chat:stop(Pid).
erm_chat:hide().
erm_chat:new().
erm_chat:open(ConversationId).
erm_chat:send(<<"Explain this Erlang supervision tree.">>).
erm_chat:refresh().
erm_chat:stop_waiting().
erm_chat:status().
erm_chat:configure(#{base_url => NewUrl, token => NewToken}).
erm_chat:stop().
```

`erm_chat:open_in_new_window/0` opens the primary window's saved chat.
`erm_chat:start(#{new_window => true, indexes => none})` opens a separate
window using configured credentials. `erm_chat:send(Pid, Text)` targets that
specific window. The original zero-argument calls target the primary window.

`status/0` reports mode, counts, the selected conversation identifier, and whether
credentials are configured. It does not expose tokens, prompts, drafts, or
message content. The controller and HTTP workers use sensitive process flags
and the controller redacts its formatted state.

## Tests

The isolated UI, Markdown and terminal tests use Bash and util-linux `script`
for a local pseudoterminal. They require no live model or graphical session.

```sh
apps/erm/test/chat_isolated/run.sh
```

Run actual Gun HTTP tests against a local fixture after fetching normal Rebar
dependencies:

```sh
apps/erm/test/chat_api/run.sh
```

That runner discovers Gun, Cowlib and JSX under `_build/default/lib` or
`_build/erm/lib`; `ERM_CHAT_TEST_DEP_PATH` can provide a colon-separated list of
their `ebin` directories for another build profile.

Run actual GTK widget tests on a desktop with GTK4 development files and Erlang
EI headers available:

```sh
apps/erm/test/chat_native/run.sh
```

The native runner uses Xvfb when no display is set and it is available. Missing
native dependencies produce exit status 77 rather than a fake pass. The
included native tests exercise the production C widget implementation, including
IME/Enter behavior, markup, masked activation, clipboard and scroll cleanup.

On your real ECAI account, complete a normal sign-in/token setup, open a saved
conversation, send a message, switch chats during generation, and reload the
result. This final service check depends on your deployed API and credentials;
the included transport tests use a local HTTP fixture.


## Account sign-in modal

When ERM Chat starts without `ECAI_API_TOKEN` or a configured in-memory token,
it opens a separate native GTK4 sign-in window. Enter the ECAI gateway URL,
email and password. The client makes `POST /accounts/auth/` on the **same
configured origin**, with JSON `{"username":"...","password":"..."}` and
accepts `access_token` from the response. It then loads conversations through
the normal bearer-authenticated API. The modal can also be opened from **Sign in**
on the sidebar. **Use bearer token** opens the original Connection panel for
servers without the account auth route.

The password field is masked and cleared on submit, failure and dismissal. The
bearer token stays in memory in ERM. It is never put in a widget,
configuration file or diagnostic output. `ECAI_API_TOKEN` remains supported
for externally managed sessions. The login HTTP transport allows HTTPS, or
plaintext HTTP only for loopback, and rejects URL-embedded credentials and
redirects. Do not use a remote HTTP URL for password login.

If ECAI responds with HTTP 401 to a conversation request, Chat clears the
previous account's in-memory conversation data, cancels its outstanding calls,
retains only the current unsent prompt as a local draft, and reopens sign-in.
**Disconnect** clears the local token and conversation cache; it does not
invalidate the server's issued bearer. Revoke server tokens separately if
needed. Cancel hides the modal and leaves Chat disconnected.

The documented DamageBDD login endpoint and the ECAI conversation endpoints
must be exposed by the same gateway for password sign-in. When running a
standalone ECAI listener without `/accounts/auth/`, configure its gateway URL
instead or paste a bearer token via Connection.

This version requires `gtknode4` capability `chat_ui >= 2` for native transient/modal windows; rebuild the GTK C-node after applying the patch.
