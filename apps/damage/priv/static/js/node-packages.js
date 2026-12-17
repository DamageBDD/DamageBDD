// Arch package drafts only. Installation and authentication stay on the node.
const base = "/api/node_admin/packages";
const pageSize = 10;
const $ = id => document.getElementById("pkg-" + id);
const panel = document.getElementById("node-packages-tab");

function element(tag, text, cls) {
  const node = document.createElement(tag);
  if (text != null) node.textContent = text;
  if (cls) node.className = cls;
  return node;
}

function button(text, action, cls) {
  const node = element("button", text, cls);
  node.type = "button";
  node.onclick = action;
  return node;
}

const errors = {
  not_synced: "No inventory yet. Refresh inventory to scan this node.",
  inventory_changed: "Installed versions changed during verification. Refresh inventory to continue.",
  snapshot_changed: "The package snapshot changed. Refresh inventory to continue.",
  database_locked: "Pacman is busy. Try again after the transaction finishes.",
  pacman_missing: "Pacman is unavailable on this node.",
  upgrade_query_failed: "Cannot read upgrades. Check the node’s pacman sync databases.",
  held_package: "Check pacman ignore rules and release the hold before continuing.",
  holds_not_enabled: "Enable holds on the node with sudo /usr/local/libexec/erm-pkg-hold enable.",
  database_mismatch: "Set damage_pkg dbpath to the DBPath reported by pacman-conf.",
  invalid_holds: "Check the ERM hold file on the node.",
  not_held: "This hold has already changed. Refresh inventory.",
  not_available: "Package unavailable in the current repository cache.",
  already_installed: "Already installed. Refresh the inventory.",
  version_changed: "Reinstallation requires the same version. Review a full system upgrade.",
  no_changes: "No changes to review.",
  invalid_request: "Check the package name and try again.",
  plan_failed: "Pacman could not prepare this transaction. Review dependencies and refresh inventory.",
  forbidden: "Node administrator access is required."
};

async function request(url, body) {
  const response = await fetch(base + url, {
    credentials: "same-origin", cache: "no-store", signal: AbortSignal.timeout(130000),
    method: body ? "POST" : "GET",
    headers: body ? {Accept: "application/json", "Content-Type": "application/json", "X-Damage-Packages": "1"} : {Accept: "application/json"},
    body: body ? JSON.stringify(body) : undefined
  });
  const result = await response.json().catch(() => null);
  if (!response.ok || !result || result.error) {
    const code = [401, 403].includes(response.status) ? "forbidden" : result?.error;
    const error = new Error(Object.hasOwn(errors, code) ? errors[code] :
      "Package request failed (" + (code || response.status) + "). Refresh inventory to retry.");
    error.code = code;
    throw error;
  }
  return result;
}

const when = seconds => new Date(seconds * 1000).toLocaleString(undefined, {dateStyle: "medium", timeStyle: "short"});

function checkStatus(el, check) {
  const status = element("strong", {passed: "Passed", failed: "Failed"}[check.status] || "Unchecked");
  status.dataset.status = check.status;
  el.replaceChildren(status);
  if (check.checked_at) el.append(element("small", when(check.checked_at)));
  if (check.reason) el.append(element("small", check.reason));
}

function start() {
  let inventory, selected, matches, filter = "all", offset = 0, history = [];
  let detailRequest = 0, busy = false;
  const chart = $("chart");

  function drawEdges() {
    const svg = chart.querySelector("svg");
    if (!svg || !svg.clientWidth) return;
    const bounds = svg.getBoundingClientRect();
    const center = chart.querySelector(".pkg-center").getBoundingClientRect();
    svg.replaceChildren();
    for (const node of chart.querySelectorAll(".pkg-node")) {
      const box = node.getBoundingClientRect();
      const left = box.left < center.left;
      const fromX = (left ? box.right : center.right) - bounds.left;
      const toX = (left ? center.left : box.left) - bounds.left;
      const fromY = (left ? box : center).top + (left ? box : center).height / 2 - bounds.top;
      const toY = (left ? center : box).top + (left ? center : box).height / 2 - bounds.top;
      const mid = (fromX + toX) / 2;
      const path = document.createElementNS(svg.namespaceURI, "path");
      path.setAttribute("d", "M" + fromX + " " + fromY + " C" + mid + " " + fromY + " " + mid + " " + toY + " " + toX + " " + toY);
      svg.append(path);
    }
  }
  new ResizeObserver(drawEdges).observe(chart);

  function graphSide(label, rows) {
    const side = element("div", null, "pkg-side");
    let page = 0;
    function render() {
      side.replaceChildren(element("b", label + " · " + rows.length));
      if (!rows.length) side.append(element("span", "None"));
      for (const {spec, providers} of rows.slice(page, page + 5)) {
        const node = element("div", null, "pkg-node");
        if (!providers.length) node.append(element("span", spec), element("small", "No provider indexed"));
        for (const provider of providers) {
          const btn = button(provider, () => {
            history.push(selected.name);
            jump(provider);
          });
          if (spec !== provider) btn.append(element("small", spec));
          node.append(btn);
        }
        side.append(node);
      }
      if (rows.length > 5) {
        const next = button(page + 5 >= rows.length ? "First 5" : "Next 5 →", () => {
          page = page + 5 >= rows.length ? 0 : page + 5;
          render();
          side.lastChild.focus({preventScroll: true});
          drawEdges();
        }, "pkg-more");
        side.append(next);
      }
    }
    render();
    return side;
  }

  async function showDetail(row) {
    const token = ++detailRequest;
    selected = row;
    $("inspector").hidden = !row;
    $("back").hidden = !history.length;
    if (!row) return;
    $("name").textContent = row.name;
    $("version").replaceChildren(element("span", row.version));
    if (row.upgrade) $("version").append(element("strong", " → " + row.upgrade + " pending " + (row.upgrade_flags || []).join(" ")));
    else if (row.affected) $("version").append(" · Potentially affected");
    $("hold").textContent = row.held ? "Unhold" : "Hold";
    $("policy").textContent = row.held ? "Held by ERM" : row.excluded ? "Ignored by pacman" : "";
    checkStatus($("files"), row.files);
    $("provides").textContent = "";
    chart.replaceChildren(element("p", "Loading dependencies…"));
    try {
      const params = new URLSearchParams({snapshot: inventory.snapshot, name: row.name});
      const details = await request("/detail?" + params);
      if (token !== detailRequest) return;
      if (details.name !== row.name || details.version !== row.version) throw new Error(errors.snapshot_changed);
      const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
      svg.setAttribute("aria-hidden", "true");
      const center = element("div", row.name, "pkg-center");
      center.append(element("small", row.version));
      const reverse = details.dependents.map(name => ({spec: name, providers: [name]}));
      chart.replaceChildren(svg, graphSide("Required by", reverse), center, graphSide("Requires", details.requires));
      if (details.provides.length) $("provides").textContent = "Provides " + details.provides.join(", ");
      drawEdges();
    } catch (error) {
      if (token === detailRequest) clear(error.message);
    }
  }

  function jump(name) {
    setFilter("all");
    $("search").value = "";
    list(name);
    $("name").focus({preventScroll: true});
  }

  function setFilter(key) {
    filter = key;
    for (const btn of $("filters").children) btn.setAttribute("aria-pressed", btn.dataset.filter === key);
  }

  function list(prefer) {
    if (!inventory) return;
    const term = $("search").value.trim().toLowerCase();
    matches = inventory.packages.filter(p =>
      p.name.toLowerCase().includes(term) &&
      (filter === "all" || (filter === "pending" && p.upgrade) ||
        (filter === "affected" && p.affected) || (filter === "failed" && p.files.status === "failed")));
    const index = matches.findIndex(p => p.name === prefer);
    offset = Math.max(0, Math.floor(index / pageSize) * pageSize);
    showDetail(matches[Math.max(0, index)]);
    renderPage();
  }

  function renderPage() {
    const el = $("list");
    el.replaceChildren();
    if (!matches.length) el.append(element("p", "No matching packages."));
    for (const p of matches.slice(offset, offset + pageSize)) {
      const row = button(null, () => {
        history = [];
        showDetail(p);
        for (const item of el.children) item.setAttribute("aria-pressed", String(item === row));
        if ($("inspector").getBoundingClientRect().top > window.innerHeight * 0.7) $("name").focus();
      }, "pkg-row");
      row.setAttribute("aria-pressed", String(p === selected));
      const name = element("span", p.name);
      name.append(element("small", p.version));
      if (p.upgrade) name.lastChild.append(element("strong", " → " + p.upgrade + " " + (p.upgrade_flags || []).join(" ")));
      if (p.held) name.lastChild.append(element("strong", " · Held"));
      const status = p.files.status;
      const tag = element("span", {passed: "Passed", failed: "Failed"}[status] || "Unchecked");
      tag.dataset.status = status;
      tag.title = "File presence";
      row.append(name, tag);
      el.append(row);
    }
    $("results").textContent = matches.length ? (offset + 1) + "–" + Math.min(offset + pageSize, matches.length) + " of " + matches.length : "0 matches";
    el.scrollTop = 0;
    $("prev").disabled = !offset;
    $("next").disabled = offset + pageSize >= matches.length;
  }

  // A closed or replaced dialog cannot be repopulated by an older response.
  const dialog = $("dialog"), body = $("body"), feedback = $("feedback"), open = $("open");
  const labels = {install: "Install", remove: "Uninstall", reinstall: "Reinstall",
                  hold: "Hold", unhold: "Unhold", upgrade: "Upgrade system"};
  let generation = 0, deadline = 0, timer;
  function reset() {
    generation++;
    clearTimeout(timer);
    open.hidden = true;
    open.removeAttribute("href");
    body.replaceChildren();
    feedback.classList.remove("pkg-tip");
    feedback.textContent = "";
  }
  function close() {
    if (dialog.open) dialog.close();
    reset();
  }
  function begin(title) {
    reset();
    $("title").textContent = title;
    if (!dialog.open) dialog.showModal();
    $("title").focus();
    return generation;
  }
  $("close").onclick = $("cancel").onclick = close;
  dialog.oncancel = () => reset();
  function problem(error, token) {
    if (token !== generation) return;
    if (["inventory_changed", "snapshot_changed", "not_synced", "forbidden"].includes(error.code)) {
      clear(error.message);
    } else {
      feedback.textContent = error.message;
    }
  }
  function item(name, version, control) {
    const line = element("div", null, "pkg-item");
    line.append(element("strong", name));
    if (version) line.append(element("code", version));
    if (control) line.append(control);
    return line;
  }

  $("install").onclick = () => {
    begin("Install a package");
    const form = element("form"), input = element("input");
    input.id = "pkg-query";
    input.type = "search";
    input.autocomplete = "off";
    input.maxLength = 80;
    input.placeholder = "Package name";
    input.required = true;
    input.setAttribute("aria-label", "Package name");
    const submit = button("Search", null, "workspace-button");
    submit.type = "submit";
    form.append(input, submit);
    const results = element("div", null, "pkg-items");
    body.append(element("p", "Search the repositories in this node’s pacman cache."), form, results);
    input.focus();
    input.oninput = () => {
      generation++;
      results.replaceChildren();
      feedback.textContent = "";
    };
    form.onsubmit = async event => {
      event.preventDefault();
      const q = input.value.trim();
      if (!/^[A-Za-z0-9_+.@-]{2,80}$/.test(q)) {
        feedback.textContent = "Enter 2 to 80 package name characters.";
        return;
      }
      const token = ++generation;
      results.replaceChildren();
      feedback.textContent = "Searching…";
      try {
        const data = await request("/search?" + new URLSearchParams({q, snapshot: inventory.snapshot}));
        if (token !== generation) return;
        const installed = new Set(inventory.packages.map(p => p.name));
        for (const row of data.results) {
          const control = installed.has(row.name)
            ? button("Installed", () => { close(); jump(row.name); }, "workspace-button")
            : button("Install", () => plan("install", row.name), "workspace-button");
          results.append(item(row.repo + "/" + row.name, row.version, control));
        }
        feedback.textContent = data.truncated ? "More matches available. Narrow your search." :
          data.results.length ? "" : "No matching packages.";
      } catch (error) {
        problem(error, token);
      }
    };
  };

  $("holds").onclick = () => {
    begin("Held packages");
    const results = element("div", null, "pkg-items");
    for (const name of inventory.managed_holds) {
      results.append(item(name, null, button("Unhold", () => plan("unhold", name), "workspace-button")));
    }
    body.append(element("p", "These holds belong to ERM. Other pacman rules may still exclude a package."), results);
  };
  $("hold").onclick = () => plan(selected.held ? "unhold" : "hold", selected.name);
  $("remove").onclick = () => plan("remove", selected.name);
  $("reinstall").onclick = () => plan("reinstall", selected.name);
  $("upgrade").onclick = () => plan("upgrade", "");

  function validTime() {
    if (Date.now() < deadline) return true;
    reset();
    feedback.textContent = "Plan expired. Close and request a new review.";
    return false;
  }
  open.onclick = event => {
    if (!validTime()) event.preventDefault();
    else feedback.textContent = "Check the local prompt on the node.";
  };

  async function plan(action, name) {
    const token = begin(labels[action] + (name ? " " + name : ""));
    feedback.textContent = "Preparing plan…";
    deadline = Date.now() + 300000;
    const snapshot = inventory.snapshot;
    try {
      const draft = await request("/plan", {snapshot, action, name});
      if (token !== generation) return;
      if (!Number.isSafeInteger(draft.expires_at)) throw new Error("Invalid plan expiry.");
      deadline = Math.min(deadline, draft.expires_at * 1000);
      if (!validTime()) return;
      const ticket = draft.ticket;
      if (draft.action !== action || draft.snapshot !== snapshot || draft.name !== name ||
          typeof ticket !== "string" || !/^[A-Za-z0-9_-]{32,2048}$/.test(ticket)) {
        throw new Error("Invalid package plan. Close and try again.");
      }
      if (draft.targets.length) {
        const targets = element("div", null, "pkg-items");
        const installed = new Map(inventory.packages.map(p => [p.name, p.version]));
        for (const target of draft.targets) {
          const current = installed.get(target.name);
          const version = current && target.version && target.version !== current
            ? current + " → " + target.version : target.version;
          targets.append(item(target.name, version));
        }
        body.append(element("strong", "Planned packages · " + draft.targets.length), targets);
      }
      if (action === "upgrade") body.append(element("p", "A full upgrade refreshes the repository databases. Review the final package list in pacman."));
      for (const warning of draft.warnings) body.append(element("p", warning, "pkg-warning"));
      body.append(element("p", "Review and confirm on the Arch node within five minutes. Enter credentials only in the local prompt. After the operation, refresh inventory and verify the result."));
      const details = element("details"), line = element("div", null, "pkg-copy");
      const command = "/usr/local/bin/erm-pkg review " + ticket;
      const copy = button("Copy", async () => {
        if (!validTime()) return;
        try {
          await navigator.clipboard.writeText(command);
          copy.textContent = "Copied";
        } catch {
          copy.textContent = "Select and copy";
        }
      }, "workspace-button");
      line.append(element("code", command), copy);
      details.append(element("summary", "Review from the node’s terminal"), line);
      body.append(details);
      feedback.classList.add("pkg-tip");
      feedback.textContent = "Awaiting local review";
      open.href = "erm-pkg://review/" + ticket;
      open.hidden = false;
      timer = setTimeout(validTime, deadline - Date.now() + 10);
    } catch (error) {
      problem(error, token);
    }
  }

  function clear(message) {
    close();
    $("install").disabled = $("upgrade").disabled = true;
    inventory = selected = matches = null;
    history = [];
    detailRequest++;
    $("data").hidden = true;
    $("notice").textContent = message;
    $("scan").textContent = "Inventory from this node’s pacman cache";
    $("scan").removeAttribute("title");
    $("list").replaceChildren();
    chart.replaceChildren();
  }

  async function load(url = "", body) {
    if (busy) return;
    close();
    $("install").disabled = $("upgrade").disabled = true;
    busy = true;
    detailRequest++;
    $("notice").textContent = body?.check ? "Checking " + (body.name || "database") + "…" : "Reading package inventory…";
    $("data").inert = true;
    $("sync").disabled = true;
    try {
      const data = await request(url, body);
      if (inventory?.snapshot !== data.snapshot) history = [];
      inventory = data;
      data.packages.sort((a,b) => Number(!!b.upgrade) - Number(!!a.upgrade) || a.name.localeCompare(b.name));
      $("notice").textContent = "";
      $("scan").title = data.snapshot;
      $("scan").textContent = "Pacman cache · Scanned " + when(data.scanned_at) + " · " + data.snapshot.slice(0, 10);
      for (const key of ["installed", "updates", "affected"]) $(key).textContent = data[key].toLocaleString();
      checkStatus($("database"), data.database);
      $("install").disabled = $("upgrade").disabled = false;
      $("holds").hidden = !data.managed_holds?.length;
      $("holds").textContent = "Held by ERM · " + (data.managed_holds?.length || 0);
      $("data").hidden = false;
      if (body?.check === "files" && filter === "failed") setFilter("all");
      list(selected?.name);
    } catch (error) {
      clear(error.message);
    } finally {
      busy = false;
      $("data").inert = false;
      $("sync").disabled = false;
    }
  }

  $("sync").onclick = () => load("/sync", {});
  $("db").onclick = () => load("/verify", {snapshot: inventory.snapshot, check: "database"});
  $("check").onclick = () => load("/verify", {snapshot: inventory.snapshot, check: "files", name: selected.name});
  $("back").onclick = () => jump(history.pop());
  $("search").oninput = () => { history = []; list(); };
  for (const btn of $("filters").children) btn.onclick = () => { history = []; setFilter(btn.dataset.filter); list(); };
  function changePage(delta) {
    offset += delta;
    history = [];
    showDetail(matches[offset]);
    renderPage();
  }
  $("prev").onclick = () => changePage(-pageSize);
  $("next").onclick = () => changePage(pageSize);
  document.addEventListener("damage:panelchange", event => {
    if (event.detail?.id === panel.id) load();
    else close();
  });
  window.addEventListener("pagehide", close);
  window.addEventListener("auth:changed", () => {
    if (dialog.open) close();
  });
  if (!panel.hidden) load();
}

if (panel) start();
