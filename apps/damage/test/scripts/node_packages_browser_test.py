#!/usr/bin/env python3
"""Exercise the package panel with local API fixtures and the real dashboard shell."""
import argparse
from pathlib import Path
from playwright.sync_api import sync_playwright, expect
from bdd_composer_browser_test import APP, build_preview

FIXTURE = r"""
const empty = {status:"unchecked", checked_at:0, reason:""};
const passed = {status:"passed", checked_at:1797484500, reason:""};
const failed = {status:"failed", checked_at:1797484500, reason:"File check failed"};
const snapshot = "baf1b930dc4e77ba".repeat(4);
const names = ["openssl","pacman","systemd","zlib","glibc","curl","perl","gcc-libs",
               "ca-certificates","python","mpv","openssh","erlang","libarchive","readline","sqlite"];
const packages = names.map((name, i) => ({
  name, version:["3.6.0-1","7.1.0-3","259-1","1.3.1-2"][i] || "1.0-1",
  upgrade:["3.6.1-1","7.1.0-4","259-2","1.3.1-3"][i] || "",
  upgrade_flags:i===2 ? ["[ignored]"] : [],
  affected:i!==14, files:i===1 ? failed : i%3===0 ? passed : empty
}));
const overview = {snapshot, installed:16, updates:4, affected:15, database:passed, packages, scanned_at:1797484400};
window.posts = [];
window.fetch = async (url, options) => {
  const send = (json, status=200) => new Response(JSON.stringify(json), {status});
  if (window.stale) return send({error:"snapshot_changed"},409);
  if (options.method === "POST") {
    if (options.headers["X-Damage-Packages"] !== "1") return send({error:"forbidden"},403);
    const data = JSON.parse(options.body);
    window.posts.push(data);
    if (data.check === "database") overview.database = failed;
    if (data.check === "files") packages.find(p=>p.name===data.name).files = passed;
    return send(overview);
  }
  if (!url.startsWith("/api/node_admin/packages/detail?")) return send(overview);
  const params = new URL(url,"http://localhost").searchParams;
  if (params.get("snapshot") !== snapshot) return send({error:"snapshot_changed"},409);
  const name = params.get("name");
  const requires = ["glibc","gcc-libs","perl","zlib"].map(pkg=>({name:pkg,spec:pkg,providers:[pkg]}));
  return send({name,version:packages.find(p=>p.name===name).version,
     dependents:["curl","erlang","openssh","pacman","python","systemd"],
     requires, provides:name === "openssl" ? ["libcrypto.so=3-64","libssl.so=3-64"] : ["<img src=x onerror=alert()>"]});
};
"""


def run():
    parser = argparse.ArgumentParser()
    parser.add_argument("--chromium", default="/usr/bin/chromium")
    parser.add_argument("--screenshot", type=Path)
    args = parser.parse_args()
    html = build_preview(node_admin=True)
    assert 'id="dashboard-link-node-packages"' not in build_preview()
    errors = []
    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=args.chromium, headless=True)
        page = browser.new_page(viewport={"width": 1460, "height": 1040})
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.set_content(html)
        page.wait_for_function("!!window.dashboardNavigation?.activePanel")
        page.add_script_tag(content=FIXTURE)
        page.add_script_tag(type="module", content=(APP / "priv/static/js/node-packages.js").read_text())
        page.locator("#dashboard-link-node-packages").click()
        expect(page.locator("#pkg-name")).to_have_text("openssl")
        expect(page.locator("#pkg-chart path")).to_have_count(9)
        expect(page.locator("#pkg-updates")).to_have_text("4")
        expect(page.locator("#pkg-list")).to_contain_text("[ignored]")
        if args.screenshot:
            page.screenshot(path=str(args.screenshot))
        page.locator("#pkg-chart button", has_text="glibc").click()
        expect(page.locator("#pkg-name")).to_have_text("glibc")
        expect(page.locator("#pkg-provides")).to_contain_text("<img")
        assert not page.locator("#pkg-provides img").count()
        page.locator("#pkg-back").click()
        expect(page.locator("#pkg-name")).to_have_text("openssl")
        page.locator("#pkg-chart button", has_text="pacman").click()
        expect(page.locator("#pkg-files")).to_contain_text("Failed")
        page.locator("#pkg-check").click()
        expect(page.locator("#pkg-files")).to_contain_text("Passed")
        page.locator("#pkg-db").click()
        expect(page.locator("#pkg-database")).to_contain_text("Failed")
        page.locator("#pkg-sync").click()
        page.wait_for_function("window.posts.length === 3")
        assert page.evaluate("window.posts.map(p=>p.check)") == ["files", "database", None]
        page.locator("[data-filter=pending]").click()
        expect(page.locator(".pkg-row")).to_have_count(4)
        page.locator("[data-filter=all]").click()
        page.locator("#pkg-search").fill("readline")
        expect(page.locator("#pkg-name")).to_have_text("readline")
        page.set_viewport_size({"width": 360, "height": 760})
        assert page.locator("#node-packages-tab").evaluate("el=>el.scrollWidth <= el.clientWidth")
        page.evaluate("window.stale = true")
        page.locator("#pkg-check").click()
        expect(page.locator("#pkg-notice")).to_contain_text("snapshot changed")
        expect(page.locator("#pkg-data")).to_be_hidden()
        assert not errors, errors
        browser.close()
    print("Package dashboard integration passed (fixture)")


if __name__ == "__main__":
    run()
