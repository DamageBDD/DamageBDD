# ECAI Chat

The ECAI listener serves the simple interface at the root of `ecai.chat` and at
`/chat` on any ECAI host. `/dashboard#chat` opens the full console with projects,
personality choices and knowledge index controls. Other hosts retain their
configured start page. The standalone page loads its own CSS and JavaScript and
uses the same DamageBDD authentication modal as the console.

## Deploy

Apply this patch from the DamageBDD repository root. Release the changed Erlang
modules, templates and assets together, including the existing DamageBDD browser
auth assets. There is no frontend build step. Build with `rebar3 compile` and
deploy using the node's usual release process.

For a node whose public chat address is `https://ecai.chat`, merge these entries
into its existing `ecai` settings.

```erlang
{ecai, [
    {browser_auth_origin, "https://ecai.chat"},
    {conversation_history_enabled, true},
    {chat_learning_enabled, true},
    {chat_learning_timeout_ms, 250},
    {chat_retrieval_timeout_ms, 3000}
]}
```

Preserve the public Host header through the reverse proxy. Route the entire
origin to the ECAI listener, including `/static/`, `/accounts/`, `/ecai/` and
`/api/themes/`. Use HTTPS. If caching HTML, include the host in the cache key.
Purge cached chat HTML and scripts at deployment. The ECAI listener uses the
compute request deadline plus 60 seconds for idle connections, six minutes by
default. Check the proxy read timeout too. Browser sends wait up to 315 seconds.
If you raise the five-minute compute deadline, align the clients and proxy.
The default chat pool can run up to four workers. Configured pools and provider
capacity limits still apply.

The shared authentication service accepts one exact public origin per ECAI
instance. Keep the separate DamageBDD origin unchanged. If the same instance
already authenticates at `https://ecai.damagebdd.com`, changing its origin will
move login away from that host. To retain login on both, serve each through a
separately configured ECAI instance. Otherwise, when the configured HTTPS
origin differs, the page offers an explicit link to its `/chat` page. Drafts,
attachments and credentials stay on the original page. See [browser authentication](browser-auth.md).

## Chat behaviour

- Anyone can compose a draft. Sending requires a verified managed email session.
  The guest's draft stays in memory through email sign-in. The user then presses
  Send. A wallet-only session does not authorise metered inference.
- Enter sends, Shift+Enter adds a line and a starter fills the editor. One UTF-8
  text attachment is included in the message. The combined limit is 16 KiB.
  The node and the selected provider receive that text when the message is sent.
- **New window** opens a fresh chat in a separate tab or window. Drafts and
  attachments stay in the original page. **Copy** copies a complete reply.
  **Copy code** copies a single code block. Command execution is local to ERM.
- **Auto** searches authorised indexes and uses relevant ECAI learning.
  **All indexes** is the equivalent console setting. If retrieval finds no
  matches or exceeds its deadline, the model can still answer ordinary
  questions. It is instructed to acknowledge missing private facts. A model
  answer can be wrong. Verify project-specific claims against the sources.
- **No index** or **Direct · no index** skips knowledge retrieval, learned
  summaries and related chats for that turn. Direct keeps the current thread,
  account provider, metering and authentication. Select specific indexes in the
  console to keep the search restricted to those sources.
- With history enabled, the first message creates a conversation. Further turns
  use its ID at `/ecai/conversations/:id/messages`. History opens recent
  account conversations, including those created in the console. The server
  supplies saved project and personality context. Direct still uses the current
  thread and saves new messages to private history. To select specific indexes,
  use the console. Each new standalone chat starts in Auto mode.
  The old browser vault and stored passphrases are left untouched. They are
  not imported into account history.
- If history is disabled, each send uses `/ecai/chat` with an independent session.
  The visible transcript lasts until the page resets. No conversation API or
  history button is used.
- The node selects the configured compute provider. The footer shows the node
  rate when available or identifies provider-account use. Admitted node
  requests can be charged before generation, even if the reply fails. New chat
  clears the view and ignores late results. It cannot cancel a server-side
  charge. A reply error never triggers automatic resubmission.

## What the model receives

Auto can add up to three completed exchanges from other active conversations
in the same account and project. Unassigned chats only recall other unassigned
chats. The private term index matches message text. A saved reply links to
its question even when two tabs send at once. Previous records use adjacent
turns. Archived chats and unanswered questions are excluded from related
examples. The current thread supplies up to 12 recent messages by default.

For relevant ECAI, DamageBDD and ERM questions, Auto can include the learned
architecture card's `system_purpose` field, capped at 2,048 UTF-8 bytes.
This requires access to the existing code profile, the Ollama API enabled and
no explicit code index override. Other card fields stay out of Auto. The
selected inference provider receives the included text. Chat does not write
private exchanges into the global learning store or train model weights.

Set `chat_learning_enabled` to `false` to skip related chats and the summary.
Current-thread context and normal index queries still work. The summary lookup
and default index search have separate time budgets. The settings above use
milliseconds. They do not limit account authentication or history storage.

## API behaviour

Omit `indexes` for Auto. The response can include `retrieval.learning` with
`count` (exchanges plus summaries), `history_count` (messages),
`architecture_count` and `status` for the summary lookup. Knowledge hits
remain separate in `retrieval.count`. A default answer with no index hits
or extra learned context reports `retrieval.fallback = "model"`. It can
still use the current thread. No secondary billed request is made.

Conversation replies report `history_saved`. If false, show and copy the
returned `reply` even if there is no `assistant_message`. Confirm saved
history before resending. The server accepts 16 KiB user messages and saves
assistant replies up to 128 KiB. A blank provider response is a generation
error. Retain any billing receipt returned with the error.

## Direct API requests

Both authenticated POST routes accept `{"message":"Hello","indexes":"none"}`.
An array, including `[]`, remains an explicit index selection and skips
related chats and learned summaries. Knowledge Search is unchanged.
Before submitting a Direct prompt, clients check that `GET /ecai/chat`
advertises `retrieval.direct_chat` as true. A Direct reply reports `"none"`
in both `selection.mode` and `retrieval.selection.mode`, and zero in
`retrieval.count`. Check history and billing before resending an unconfirmed turn.

## Check the release

From a full checkout with the shared DamageBDD assets, run the following checks.
The browser suite needs Python Playwright and Chromium. Set `CHROMIUM` to the
browser executable if it is outside PATH.

```sh
rebar3 eunit --module=ecai_simple_chat_tests
rebar3 eunit --module=ecai_direct_chat_tests
node --check apps/ecai/priv/static/js/ecai-chat.js
python3 apps/ecai/test/test_simple_chat_browser.py
python3 apps/ecai/test/test_conversation_indexes_browser.py
```

After deployment, confirm that the first command returns the standalone
composer and the second reports the intended public origin. These are read-only
checks.

```sh
curl -fsS https://ecai.chat/ | grep 'id="composer"'
curl -fsS https://ecai.chat/accounts/auth/options
```

Open `/dashboard#chat` and check the full conversation workspace is still
available. The browser suite intercepts authentication and inference HTTP
requests, so it can run without a real account or charges.
