// Local Arch inventory. Only refresh and read-only verification use POST.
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
    throw new Error(Object.hasOwn(errors, code) ? errors[code] :
      "Package request failed (" + (code || response.status) + "). Refresh inventory to retry.");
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

  function clear(message) {
    inventory = selected = matches = null;
    history = [];
    detailRequest++;
    $("data").hidden = true;
    $("notice").textContent = message;
    $("scan").textContent = "Read-only inventory from this node’s pacman cache";
    $("scan").removeAttribute("title");
    $("list").replaceChildren();
    chart.replaceChildren();
  }

  async function load(url = "", body) {
    if (busy) return;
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
  });
  if (!panel.hidden) load();
}

if (panel) start();
