// ECAI Chat uses the same identity and inference routes as the console.
const $ = id => document.getElementById(id);
const app = $("simpleChat");
const prompt = $("prompt");
const persistent = !app.hasAttribute("data-single-turn");
const conversations = "/ecai/conversations";
const limit = 16 * 1024;
let tokenManager, logout, session, ready = false, busy = false, checkingOrigin = false;
let conversationId, attachment, operation = new AbortController();
let directSupported = false;
const managed = () => session?.mode === "custodial";

function node(tag, text, className) {
  const el = document.createElement(tag);
  if (className) el.className = className;
  if (text != null) el.textContent = text;
  return el;
}

// Draw the interleaved curves once. No animation loop or remote assets.
function drawWave() {
  const group = $("strands");
  for (let i = 0; i < 42; i++) {
    const angle = 2 * Math.PI * i / 42;
    const a = Math.cos(angle), b = Math.sin(angle);
    const y = 73 + 12 * a;
    const path = document.createElementNS(group.namespaceURI, "path");
    path.setAttribute("d", `M 180 ${y}
      C ${80 + 40*b} ${-91 + 39*a} ${-101 + 32*b} ${187 + 58*a} 180 ${y}
      C ${441 - 35*b} ${-57 + 45*a} ${265 - 31*b} ${243 + 42*a} 180 ${y}`);
    path.setAttribute("opacity", 0.58 + a * 0.22);
    group.append(path);
  }
}

function controls() {
  $("send").disabled = !ready || busy || (!prompt.value.trim() && !attachment);
  prompt.readOnly = busy && $("pending").hidden;
  $("attach").disabled = $("removeFile").disabled = busy;
  $("knowledgeMode").disabled = busy;
  $("historyButton").disabled = busy;
  $("historyButton").hidden = !persistent || !managed() || !ready;
  $("signIn").hidden = !!session;
  $("signIn").disabled = !ready || checkingOrigin;
  $("signOut").hidden = !session;
  $("signOut").title = session?.email || session?.address || "";
  $("sessionNote").textContent = !session ? "Sign in to send a message." :
    !managed() ? "Use an email account for chat." :
    persistent ? "Chats are saved to your account." : "";
}

function resize() {
  prompt.style.height = "auto";
  prompt.style.height = prompt.scrollHeight + "px";
}

function notice(text = "") {
  $("notice").textContent = text;
}

function clearFile() {
  attachment = null;
  $("file").value = "";
  $("removeFile").hidden = true;
  $("removeFile").textContent = "";
}

function showThread(show) {
  app.classList.toggle("in-chat", show);
  $("welcome").hidden = $("suggestions").hidden = show;
  $("thread").hidden = !show;
  resize();
}

function reset() {
  // Aborting a browser request does not cancel a charge on the node.
  operation.abort();
  operation = new AbortController();
  busy = false;
  conversationId = null;
  $("historyDialog").close();
  $("historyList").replaceChildren();
  $("messages").replaceChildren();
  $("pending").hidden = true;
  prompt.value = "";
  $("composer").elements.indexes.value = "all";
  clearFile();
  notice();
  showThread(false);
  controls();
}

async function request(path, {body, key, signal} = {}) {
  const identity = session;
  if (!identity || tokenManager.session() !== identity) throw new Error("Session expired");
  // Only conversation requests use the current thread's cancellation signal.
  const timeout = AbortSignal.timeout(key ? 315000 : 20000);
  const headers = {Accept: "application/json", Authorization: "Bearer " + identity.access_token};
  if (body) headers["Content-Type"] = "application/json";
  if (key) headers["Idempotency-Key"] = key;
  const response = await fetch(path, {
    method: body ? "POST" : "GET", credentials: "same-origin", mode: "same-origin",
    redirect: "error", cache: "no-store", headers, body: JSON.stringify(body),
    signal: signal ? AbortSignal.any([signal, timeout]) : timeout
  });
  const result = await response.json().catch(() => null);
  if (signal?.aborted || identity !== tokenManager.session()) throw new DOMException("Session changed", "AbortError");
  if (!response.ok || !result || result.ok === false || result.status === "error") {
    throw Object.assign(new Error("Chat request failed"), {status: response.status, result});
  }
  return result;
}

function report(error) {
  if (error.status === 401) {
    tokenManager.logout();
    notice("Your session expired. Sign in again and check your account before resending.");
    return;
  }
  const reason = error.result?.error;
  if (reason === "knowledge_unavailable" || reason === "funded_indexes_unavailable") {
    return notice("Knowledge indexes are unavailable. Check history, then choose No index to ask the model directly.");
  }
  if (reason === "invalid_index_selection") return notice("This node could not use the selected knowledge mode. Check your node version.");
  if (reason === "insufficient_damage") return notice("Your DAMAGE balance is too low. Check your account in the dashboard.");
  if (error.status === 402) return notice("Payment was not confirmed. Check your DAMAGE balance in the dashboard.");
  if (error.status === 403) return notice("This account cannot use that chat. Check your access in the dashboard.");
  if (error.status === 404) return notice("Chat unavailable. Refresh recent chats or start a new chat.");
  if (error.status === 413) return notice("The message is too large. Use less than 16 KiB of text.");
  if (error.status === 409) return notice("A request may still be processing. Check your account before sending again.");
  if (error.result?.billing) return notice("Generation failed. The node reported a charge. Check your compute receipts.");
  if (reason === "node_compute_unavailable") return notice("No chat model is available on this node. Check your provider settings in the dashboard.");
  if (reason === "account_provider_failed") return notice("Your model provider failed. Check your connection in the dashboard.");
  notice("No reply was confirmed. Check your account" + (persistent ? " and history" : "") + " before resending.");
}

// The server chooses compute and pricing. The displayed rate is informational.
async function showRate(identity) {
  try {
    const {data} = await request("/ecai/compute/connectors");
    if (session !== identity) return;
    if (data.mode === "account") {
      $("computeNote").textContent = "Using your provider account.";
    } else if (data.mode === "node" && data.billing?.available) {
      const {price_units: units, decimals, currency} = data.billing;
      if (currency !== "DAMAGE" || !Number.isSafeInteger(units) || units < 0 || decimals !== 8) return;
      const amount = String(units).padStart(9, "0");
      const fraction = amount.slice(-8).replace(/0+$/, "");
      const price = amount.slice(0, -8) + (fraction ? "." + fraction : "");
      $("computeNote").textContent = `${price} DAMAGE per request, charged before generation.`;
    }
  } catch { /* Retain the general metering notice when rates are unavailable. */ }
}

async function identityChanged() {
  const next = tokenManager.session();
  if (next === session) return;
  if (session) reset();
  session = next;
  directSupported = false;
  $("computeNote").textContent = "Node compute uses DAMAGE.";
  ready = !session;
  controls();
  if (!session) return;
  try {
    const check = await request("/ecai/auth/session");
    if (session !== next) return;
    if (check.authenticated !== true || check.public_key !== next.address) {
      tokenManager.logout();
      notice("Your identity could not be confirmed. Sign in again.");
      return;
    }
    ready = true;
    controls();
    if (managed()) void showRate(next);
  } catch {
    if (session === next) {
      tokenManager.logout();
      notice("Unable to check your session. Sign in again.");
    }
  }
}

async function signIn() {
  if (checkingOrigin) return;
  if (!window.DamageAuth || !window.MicroModal) return notice("Sign-in is unavailable. Reload the page or open the dashboard.");
  // One ECAI listener can serve multiple hosts but accepts login on one
  // configured origin. Never forward credentials or drafts across origins.
  const current = session;
  checkingOrigin = true;
  controls();
  try {
    const options = await window.DamageAuth.api("/accounts/auth/options", undefined, AbortSignal.timeout(10000));
    if (current !== session) return;
    if (options.origin !== location.origin) {
      const url = new URL(options.origin);
      if (url.protocol !== "https:" || url.origin !== options.origin) throw new Error();
      notice("This node accepts sign-in on another domain. ");
      const link = node("a", "Open chat on " + url.host);
      link.href = url.origin + "/chat";
      link.target = "_blank";
      link.rel = "noopener noreferrer";
      $("notice").append(link);
      return;
    }
  } catch {
    return notice("Unable to confirm this node’s sign-in address. Check the browser authentication settings.");
  } finally {
    checkingOrigin = false;
    controls();
  }
  notice();
  window.DamageAuth.open("login");
  if (session && !managed()) window.DamageAuth.status("Sign in with a managed email account to use chat.");
}

async function startAuth() {
  try {
    const [auth, wallet] = await Promise.all([
      import("/ecai/auth-assets/js/auth-ui.js?v=ecai-browser-v1"),
      import("/ecai/auth-assets/js/wallet-switcher.js")
    ]);
    tokenManager = wallet.TokenManager;
    logout = wallet.logoutActiveSession;
    // Mount after the shared module loads so its automatic bootstrap cannot
    // register a page reload. Keep the guest's draft in memory during sign-in.
    document.body.append($("authTemplate").content);
    auth.initAuthUI({reload() {
      window.MicroModal.close("login-modal");
      prompt.focus();
    }});
    document.addEventListener("auth:changed", identityChanged);
    await tokenManager.ready;
    await identityChanged();
  } catch {
    notice("Unable to load sign-in. Reload the page or open the dashboard.");
  }
}

function copyButton(label, text) {
  const button = node("button", label);
  button.type = "button";
  button.setAttribute("aria-live", "polite");
  let timer;
  button.addEventListener("click", async () => {
    clearTimeout(timer);
    try {
      await navigator.clipboard.writeText(text);
      button.textContent = "Copied";
      timer = setTimeout(() => { button.textContent = label; }, 2000);
    } catch {
      // Clipboard permissions vary by browser. Offer exactly the original
      // plain text for manual copy, including indentation and Markdown.
      if (!button.isConnected) return;
      const field = node("textarea", null, "manual-copy");
      field.readOnly = true;
      field.value = text;
      field.setAttribute("aria-label", "Selected text for manual copy");
      button.parentElement.after(field);
      button.textContent = "Copy selected text";
      field.addEventListener("blur", () => { field.remove(); button.textContent = label; }, {once: true});
      field.focus();
      field.select();
    }
  });
  return button;
}

function codeBlock(language, text) {
  const block = node("figure", null, "code-block");
  block.dir = "ltr";
  const caption = node("figcaption", language || "Code");
  caption.append(copyButton("Copy code", text));
  const pre = node("pre");
  pre.append(node("code", text));
  block.append(caption, pre);
  return block;
}

// A small subset of Markdown, with text nodes for all untrusted content.
function formatReply(container, text) {
  const lines = text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const fence = /^ {0,3}(`{3,}|~{3,})\s*([\w+.#-]{0,32})/.exec(line);
    if (fence) {
      const start = ++i;
      const end = new RegExp("^ {0,3}" + fence[1][0] + "{" + fence[1].length + ",}\\s*$");
      while (i < lines.length && !end.test(lines[i])) i++;
      container.append(codeBlock(fence[2], lines.slice(start, i).join("\n")));
    } else {
      let offset = 0;
      for (const match of line.matchAll(/\*\*([^*]+)\*\*|`([^`]+)`/g)) {
        container.append(line.slice(offset, match.index), match[1] ? node("strong", match[1]) : node("code", match[2]));
        offset = match.index + match[0].length;
      }
      container.append(line.slice(offset) + "\n");
    }
  }
}

function addMessage(role, content, retrieval) {
  if (!["user", "assistant"].includes(role) || typeof content !== "string") return;
  const turn = node("article", null, "turn " + role);
  turn.setAttribute("aria-label", role === "user" ? "You" : "ECAI");
  if (role === "user") {
    turn.dir = "auto";
    turn.textContent = content;
  } else {
    const head = node("div", "ECAI", "answer-head");
    head.prepend(document.querySelector(".brand img").cloneNode());
    const text = node("div", null, "answer-text");
    text.dir = "auto";
    formatReply(text, content);
    const tools = node("div", null, "answer-tools");
    tools.append(copyButton("Copy", content));
    if (retrieval?.selection?.mode === "none") {
      tools.append("No index");
    } else if (retrieval?.fallback === "model") {
      tools.append(node("span", "Model reply without matching sources"));
    } else {
      if (Number.isInteger(retrieval?.count) && retrieval.count > 0) {
        tools.append(node("span", `${retrieval.count} knowledge source${retrieval.count === 1 ? "" : "s"}`));
      }
      const learned = retrieval?.learning?.count;
      if (Number.isInteger(learned) && learned > 0) {
        tools.append(node("span", `ECAI learning · ${learned} match${learned === 1 ? "" : "es"}`));
      }
    }
    if (retrieval?.partial) tools.append(node("span", "Partial retrieval"));
    turn.append(head, text, tools);
  }
  $("messages").append(turn);
  return turn;
}

function validId(value) {
  if (typeof value !== "string" || !/^[a-f0-9]{32}$/.test(value)) throw new Error("Missing conversation ID");
  return value;
}

async function send(event) {
  event.preventDefault();
  if (busy || !ready) return;
  const draft = prompt.value.trim();
  if (!draft && !attachment) return;
  if (!managed()) return signIn();

  const message = attachment ? `${draft}\n\nFile: ${attachment.name}\n${attachment.text}`.trim() : draft;
  if (new TextEncoder().encode(message).length > limit) return notice("Message and file must fit within 16 KiB of UTF-8 text.");
  const direct = $("noIndex").checked;
  const body = direct ? {message, indexes: "none"} : {message};
  const {signal} = operation;
  busy = true;
  notice();
  controls();
  try {
    // Verify support before creating a conversation or starting paid work.
    if (direct && !directSupported) {
      const health = await request("/ecai/chat", {signal});
      if (signal.aborted) return;
      if (health.retrieval?.direct_chat !== true) {
        notice("This node does not support No index mode. Your message was not sent.");
        return;
      }
      directSupported = true;
    }
    const key = crypto.randomUUID();
    if (persistent && !conversationId) {
      const created = await request(conversations, {body: {personality_ref: "default"}, signal});
      if (signal.aborted) return;
      conversationId = validId(created.conversation?.id);
    }
    prompt.value = "";
    clearFile();
    showThread(true);
    addMessage("user", message);
    $("pending").hidden = false;
    controls();
    $("thread").scrollTop = $("thread").scrollHeight;

    const response = persistent
      ? await request(`${conversations}/${conversationId}/messages`, {body, key, signal})
      : await request("/ecai/chat", {body: {...body, session_id: key}, key, signal});
    if (signal.aborted) return;
    if (direct && (response.selection?.mode !== "none" || response.retrieval?.count !== 0 ||
        response.retrieval.selection?.mode !== "none" || response.selection.indexes?.length ||
        response.retrieval.selection.indexes?.length)) {
      notice("The node did not confirm No index mode. Check your account before resending.");
      return;
    }
    if (typeof response.reply !== "string" || !response.reply.trim()) throw new Error("Empty reply");
    const turn = addMessage("assistant", response.reply, direct ? {selection: response.selection} : response.retrieval);
    if (persistent && response.history_saved === false) {
      turn.querySelector(".answer-tools").append(node("span", "Unsaved reply"));
      notice("Copy this reply before leaving. It could not be saved to history.");
    }
    turn.scrollIntoView({block: "nearest"});
  } catch (error) {
    // The server can save the prompt and meter an attempt before returning an
    // error. Never silently retry or resubmit the prompt on the other route.
    if (!signal.aborted) report(error);
  } finally {
    if (!signal.aborted) {
      $("pending").hidden = true;
      busy = false;
      controls();
      if (matchMedia("(pointer: fine)").matches) prompt.focus();
    }
  }
}

async function openThread(id) {
  if (busy) return;
  const {signal} = operation;
  busy = true;
  controls();
  $("historyDialog").close();
  try {
    const response = await request(`${conversations}/${validId(id)}`, {signal});
    if (signal.aborted) return;
    if (response.conversation?.id !== id || !Array.isArray(response.messages)) throw new Error("Invalid history");
    reset();
    conversationId = id;
    for (const {role, content, meta} of response.messages) {
      addMessage(role, content, {selection: meta?.retrieval_selection, learning: meta?.learning, fallback: meta?.fallback});
    }
    showThread(response.messages.length > 0);
    $("thread").scrollTop = $("thread").scrollHeight;
  } catch (error) {
    if (!signal.aborted) {
      if (error.status === 401) report(error);
      else notice("Could not open this conversation. Check your recent chats or start a new one.");
    }
  } finally {
    if (!signal.aborted) { busy = false; controls(); }
  }
}

async function history() {
  const list = $("historyList");
  list.textContent = "Loading chats…";
  $("historyDialog").showModal();
  const {signal} = operation;
  try {
    const {conversations: items} = await request(conversations, {signal});
    if (signal.aborted || !$("historyDialog").open) return;
    list.replaceChildren();
    for (const item of items) {
      const button = node("button", item.title || "New chat");
      if (item.id === conversationId) button.setAttribute("aria-current", "true");
      button.addEventListener("click", () => openThread(item.id));
      list.append(button);
    }
    if (!items.length) list.textContent = "No saved chats yet.";
  } catch (error) {
    if (signal.aborted) return;
    if (error.status === 401) report(error);
    else list.textContent = "Could not load your chats. Close this window and try again.";
  }
}

$("file").addEventListener("change", async () => {
  const file = $("file").files[0];
  if (!file || busy) return;
  clearFile();
  const {signal} = operation;
  busy = true;
  controls();
  try {
    if (file.size > limit || !file.size) return notice("Choose a non-empty text file under 16 KiB.");
    const text = new TextDecoder("utf-8", {fatal: true}).decode(await file.arrayBuffer());
    if (signal.aborted) return;
    if (text.includes("\0")) throw new Error("Binary file");
    attachment = {text, name: file.name};
    $("removeFile").textContent = file.name;
    $("removeFile").hidden = false;
    notice();
  } catch {
    if (!signal.aborted) notice("Choose a UTF-8 text file.");
  } finally {
    if (!signal.aborted) { busy = false; controls(); }
  }
});
$("attach").addEventListener("click", () => $("file").click());
$("removeFile").addEventListener("click", () => { clearFile(); notice(); controls(); prompt.focus(); });
$("signIn").addEventListener("click", signIn);
$("signOut").addEventListener("click", async () => {
  $("signOut").disabled = true;
  try { await logout(); }
  catch { notice("Sign-out could not be confirmed. Please try again."); }
  finally { $("signOut").disabled = false; }
});
$("newChat").addEventListener("click", () => {
  const pending = !$("pending").hidden;
  reset();
  if (pending) notice("The previous request may still finish and incur a charge.");
  prompt.focus();
});
$("newWindow").addEventListener("click", event => {
  if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
  event.preventDefault();
  window.open("/chat", "_blank", "popup,noopener,noreferrer,width=1000,height=800");
});
$("historyButton").addEventListener("click", history);
$("closeHistory").addEventListener("click", () => $("historyDialog").close());
$("suggestions").addEventListener("click", event => {
  const button = event.target.closest("[data-prompt]");
  if (!button || busy) return;
  prompt.value = button.dataset.prompt;
  prompt.focus();
  resize();
  controls();
  notice();
});
prompt.addEventListener("input", () => { resize(); controls(); });
prompt.addEventListener("keydown", event => {
  if (event.key === "Enter" && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    if (!event.repeat) $("composer").requestSubmit();
  }
});
$("composer").addEventListener("submit", send);
window.addEventListener("resize", resize);
window.addEventListener("pageshow", event => { if (event.persisted) location.reload(); });
drawWave();
controls();
startAuth();
