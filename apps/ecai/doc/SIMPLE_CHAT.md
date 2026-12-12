# ECAI Chat

The ECAI listener serves the simple interface at the root of `ecai.chat` and at
`/chat` on any ECAI host. `/dashboard#chat` opens the full console with projects,
personality choices and knowledge index controls. Other hosts retain their
configured start page. The standalone page loads its own CSS and JavaScript and
uses the same DamageBDD authentication modal as the console.

## Deploy

Apply this patch from the DamageBDD repository root. Release the changed Erlang
module, template and assets together, including the existing DamageBDD browser
auth assets. There is no frontend build step. Build with `rebar3 compile` and
deploy using the node's usual release process.

For a node whose public chat address is `https://ecai.chat`, merge these entries
into its existing `ecai` settings.

```erlang
{ecai, [
    {browser_auth_origin, "https://ecai.chat"},
    {conversation_history_enabled, true}
]}
```

Preserve the public Host header through the reverse proxy. Route the entire
origin to the ECAI listener, including `/static/`, `/accounts/`, `/ecai/` and
`/api/themes/`. Use HTTPS. If caching HTML, include the host in the cache key.
Purge the old chat HTML at deployment. The new CSS and JS have versioned URLs.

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
- With history enabled, the first message creates a conversation. Further turns
  use its ID at `/ecai/conversations/:id/messages`. History opens recent
  account conversations, including those created in the console. The server
  supplies saved project and personality context. Retrieval uses the default
  scope across authorised indexes. To select specific indexes, use the console.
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

## Check the release

From a full checkout with the shared DamageBDD assets, run the following checks.
The browser suite needs Python Playwright and Chromium. Set `CHROMIUM` to the
browser executable if it is outside PATH.

```sh
rebar3 eunit --module=ecai_simple_chat_tests
node --check apps/ecai/priv/static/js/ecai-chat.js
python3 apps/ecai/test/test_simple_chat_browser.py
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
