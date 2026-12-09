#!/usr/bin/env python3
"""Exercise the production dashboard and insect demo in a real Chromium browser.

All data and scripts are served from the checkout. Existing dashboard APIs are
mocked by the shared auth fixture; no live ECAI account or upstream dataset is
contacted. Use CHROMIUM=/path/to/chromium when Playwright's browser is absent.
Optional ECAI_SCREENSHOTS selects a directory for desktop/mobile screenshots.

Run from any directory:
  python3 apps/ecai/test/insect_brain/test_browser.py
Dependencies for this optional browser suite: Python Playwright + Chromium.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import mimetypes
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
from urllib.parse import urlsplit

from playwright.async_api import async_playwright

TEST_ROOT = Path(__file__).resolve().parents[1]
APP = TEST_ROOT.parent
STATIC = APP / "priv/static"
sys.path.insert(0, str(TEST_ROOT))
from test_dashboard_auth_browser import Backend, ORIGIN, render  # noqa: E402

OUT = Path(os.environ.get("ECAI_SCREENSHOTS", tempfile.mkdtemp(prefix="ecai-insect-browser-")))
OUT.mkdir(parents=True, exist_ok=True)
MODULE = "/static/js/ecai-insect-brain.js"
MODULE_URL = MODULE + "?v=insect-v1"


def full_dashboard_html():
    """Match ecai_dashboard:render_dashboard_page's template composition."""
    damage = APP.parent / "damage/priv/templates/ui/dashboard"
    templates = APP / "priv/templates/ui/dashboard"
    context = dict(node_version="insect browser fixture", brand_name="ECAI", brand_tagline="INTELLIGENCE FABRIC",
                   logo_image="/static/img/ecai-brain.svg", auth_brand_name="ECAI", auth_brand_label="INTELLIGENCE FABRIC",
                   auth_brand_alt="ECAI brain mark", auth_auto_open="false", auth_callback_path="/dashboard",
                   auth_allow_guest=True, auth_hide_node_wallet=True)
    context["browser_auth_modal"] = render((damage / "auth_modal.mustache").read_text(), context)
    context["bdd_routing"] = render((damage / "bdd_routing.mustache").read_text(), context)
    context["agents_panel"] = render((damage / "agents_tab.mustache").read_text(), context)
    for key, filename in {
        "market_maker_panel": "ecai_market_maker.mustache", "compute_settings_panel": "compute_settings.mustache",
        "math_paths_panel": "ecai_math_paths.mustache", "evaluation_panel": "ecai_eval.mustache",
        "supply_chain_panel": "ecai_supply_chain.mustache", "personalities_panel": "ecai_personalities.mustache",
        "ollama_keys_panel": "ollama_keys.mustache",
    }.items():
        context[key] = render((templates / filename).read_text(), context)
    return render((templates / "ecai_console.mustache").read_text(), context)


class DemoBackend(Backend):
    def __init__(self):
        super().__init__()
        self.assets: list[str] = []
        self.external: list[str] = []
        self.fail_module = 0
        self.corrupt_data = 0
        self.module_delay = 0

    async def route(self, route):
        parsed = urlsplit(route.request.url)
        path = parsed.path
        if parsed.netloc == urlsplit(ORIGIN).netloc and path in {"/", "/dashboard"}:
            return await route.fulfill(body=full_dashboard_html(), content_type="text/html")
        if parsed.netloc == urlsplit(ORIGIN).netloc and path == "/api/themes/css":
            return await route.fulfill(body="/* Test fixture uses the dashboard's own theme. */", content_type="text/css")
        if parsed.netloc == urlsplit(ORIGIN).netloc and path.startswith("/ecai/agent-assets/"):
            file = APP.parent / "damage/priv/static" / path.removeprefix("/ecai/agent-assets/")
            if file.is_file():
                return await route.fulfill(body=file.read_bytes(), content_type="text/javascript" if file.suffix == ".js" else "text/css")
            return await route.fulfill(status=404, body="agent asset missing")
        if parsed.netloc == urlsplit(ORIGIN).netloc and path.startswith("/static/"):
            self.assets.append(route.request.url)
            if path == MODULE and self.fail_module:
                self.fail_module -= 1
                return await route.fulfill(status=503, body="module temporarily unavailable", content_type="text/javascript")
            if path == MODULE and self.module_delay:
                await asyncio.sleep(self.module_delay)
            file = STATIC / path.removeprefix("/static/")
            if not file.is_file():
                return await route.fulfill(status=404, body="asset missing")
            body = file.read_bytes()
            if path.startswith("/static/data/insect-brain/brain") and path.endswith(".json") and self.corrupt_data:
                self.corrupt_data -= 1
                offset = min(100, len(body) - 1)
                body = body[:offset] + bytes([body[offset] ^ 1]) + body[offset + 1:]
            mime = "text/javascript" if file.suffix in {".js", ".mjs"} else mimetypes.guess_type(file.name)[0] or "application/octet-stream"
            return await route.fulfill(body=body, content_type=mime)
        if parsed.netloc not in {urlsplit(ORIGIN).netloc, "wallet.superhero.com"}:
            self.external.append(route.request.url)
        return await super().route(route)

    def asset_count(self, fragment):
        return sum(fragment in path for path in self.assets)


async def mount(browser, backend=None, *, viewport=None, reduced_motion="no-preference", fallback=False):
    backend = backend or DemoBackend()
    context = await browser.new_context(
        viewport=viewport or {"width": 1512, "height": 1120},
        reduced_motion=reduced_motion,
        accept_downloads=True,
    )
    if fallback:
        await context.add_init_script("""
          const original = HTMLCanvasElement.prototype.getContext;
          HTMLCanvasElement.prototype.getContext = function(type, ...args) {
            return /^webgl/.test(type) ? null : original.call(this, type, ...args);
          };
        """)
    page = await context.new_page()
    page_errors = []
    page.on("pageerror", lambda error: page_errors.append(error.stack or str(error)))
    await page.route("**/*", backend.route)
    return context, page, backend, page_errors


async def ready(page, fragment="insect-brain"):
    await page.goto(ORIGIN + "/dashboard#" + fragment, wait_until="domcontentloaded")
    if fragment == "insect-brain":
        await page.locator('#insectBrain[data-status="ready"]').wait_for(timeout=30000)
    else:
        await page.locator('[data-panel="' + fragment + '"]:visible').wait_for(timeout=15000)


async def wait_ready(page):
    await page.locator('#insectBrain[data-status="ready"]').wait_for(timeout=30000)


async def state(page):
    return await page.evaluate("""async moduleUrl => {
      const module = await import(moduleUrl);
      return module.initInsectBrain({root: document.querySelector('#insectBrain')}).getState();
    }""", MODULE_URL)


async def pause(page):
    if await page.locator("#insectBrain").get_attribute("data-playing") == "true":
        await page.locator("#ibPlay").click()
    await page.wait_for_timeout(180)


async def input_range(page, selector, value):
    await page.locator(selector).evaluate("(element, value) => { element.value = String(value); element.dispatchEvent(new Event('input', {bubbles:true})); }", value)


async def test_dashboard_and_interactions(browser):
    context, page, backend, errors = await mount(browser)
    await ready(page, "overview")
    assert backend.asset_count("ecai-insect-brain.js") == 0, "Insect module loaded before its view was opened"
    await page.evaluate("location.hash = 'insect-brain'")
    await wait_ready(page)
    assert await page.locator("#insectBrain").get_attribute("data-renderer") == "WebGL 2", "Expected actual WebGL 2 rendering"
    assert await page.locator("#ibSiteCount").inner_text() == "20,050"
    assert await page.locator("#ibNeuronCount").inner_text() == "219"
    assert await page.locator("#ibEdgeCount").inner_text() == "1,328"
    await page.wait_for_function("Number(document.querySelector('#insectBrain').dataset.tick) > 10")
    assert backend.asset_count("/static/data/insect-brain/manifest.json") == 1
    assert await page.locator("#ibBrainCanvas").evaluate("c => c.getContext('webgl2') instanceof WebGL2RenderingContext")
    await pause(page)
    first = await state(page)
    await page.wait_for_timeout(350)
    assert (await state(page))["tick"] == first["tick"], "Pause changed simulation time"
    await page.locator("#ibScenario").select_option("landmark")
    assert (await state(page))["tick"] == 0
    assert (await state(page))["scenario"] == "landmark"
    await input_range(page, "#ibAngle", 95)
    await input_range(page, "#ibOdor", 35)
    await page.locator(".ib-toggle").click()
    assert not await page.locator("#ibLandmark").is_checked()
    snapshot = await state(page)
    assert abs(snapshot["stimulus"]["angle"] - 95 * 3.141592653589793 / 180) < 1e-8
    assert snapshot["stimulus"]["odor"] == .35 and snapshot["stimulus"]["landmark"] is False
    await page.locator("#ibAutoCue").click()
    assert (await state(page))["stimulus"]["angle"] is None
    await page.locator("#ibNeuronSelect").select_option(index=1)
    assert await page.locator("#ibNeuronLabel").is_visible()
    assert (await page.locator("#ibSelectedId").inner_text()).startswith("BODY ")
    await page.locator('[data-layer="connections"]').check()
    await page.locator('[data-layer="sites"]').uncheck()
    await page.locator('[data-layer="sites"]').check()
    await page.locator("#ibQuality").select_option("low")
    await page.locator("#ibSpeed").select_option("2")
    await page.locator("#ibPlay").click()
    await page.wait_for_function("Number(document.querySelector('#insectBrain').dataset.tick) > 20")
    await pause(page)
    await page.locator("#ibVerify").click()
    assert await page.locator("#insectBrain").get_attribute("data-replay") == "true"

    async with page.expect_download(timeout=15000) as info:
        await page.locator("#ibExport").click()
    download = await info.value
    saved = OUT / download.suggested_filename
    await download.save_as(saved)
    payload = json.loads(saved.read_text())
    assert payload["verification"]["valid"] is True
    result = await page.evaluate("""async payload => {
      const model = await import('/static/js/ecai-insect-model.js');
      const {sha256Hex} = await import('/static/js/ecai-math-3d.js');
      const before = model.verifyTrace(payload.evidence);
      const digest = await sha256Hex(JSON.stringify(payload.evidence));
      payload.evidence.frames[0].position[0] += .2;
      return {valid:before.valid, digest, tamper:model.verifyTrace(payload.evidence).valid};
    }""", payload)
    assert result == {"valid": True, "digest": payload["sha256"], "tamper": False}
    assert payload["evidence"]["dataset"]["sha256"] == json.loads((STATIC / "data/insect-brain/manifest.json").read_text())["sha256"]
    await page.locator("#ibReset").click()
    assert (await state(page))["tick"] == 0
    await page.locator("#ibScenario").select_option("foraging")
    await page.locator("#ibPlay").click()
    await page.wait_for_timeout(400)
    await page.evaluate("location.hash = 'overview'")
    await page.wait_for_timeout(180)
    hidden = (await state(page))["tick"]
    await page.wait_for_timeout(350)
    assert (await state(page))["tick"] == hidden, "Hidden dashboard view kept simulating"
    await page.evaluate("location.hash = 'insect-brain'")
    await page.wait_for_function("Number(document.querySelector('#insectBrain').dataset.tick) > " + str(hidden))
    assert backend.asset_count("/static/data/insect-brain/manifest.json") == 1, "View navigation duplicated dataset loading"
    await pause(page)
    await page.locator("#ibNeuronSelect").select_option("")
    await page.locator('[data-layer="connections"]').uncheck()
    await page.screenshot(path=str(OUT / "ecai-insect-desktop.png"), full_page=True)
    await page.locator("#ibAbout").click()
    assert await page.locator("#ibInfoDialog").is_visible()
    assert "does not drive" in await page.locator("#ibInfoDialog").inner_text()
    await page.keyboard.press("Escape")
    assert not await page.locator("#ibInfoDialog").is_visible()
    assert not errors, errors
    await context.close()
    print("PASS: real dashboard lazy load, WebGL 2, interactions, export/tamper replay and hidden lifecycle", flush=True)


async def test_error_recovery(browser):
    backend = DemoBackend(); backend.corrupt_data = 1
    context, page, backend, errors = await mount(browser, backend)
    await page.goto(ORIGIN + "/dashboard#insect-brain")
    await page.locator('#insectBrain[data-status="error"]').wait_for(timeout=30000)
    assert "checksum mismatch" in (await page.locator("#ibLoadText").inner_text()).lower()
    assert await page.locator("#ibPlay").is_disabled()
    await page.locator("#ibRetry").click(); await wait_ready(page)
    assert await page.locator("#ibNeuronSelect option").count() == 6
    assert not errors, errors
    await context.close()

    backend = DemoBackend(); backend.fail_module = 1
    context, page, backend, errors = await mount(browser, backend)
    await page.goto(ORIGIN + "/dashboard#insect-brain")
    await page.get_by_role("button", name="Retry loading", exact=True).click(timeout=15000)
    await wait_ready(page)
    assert any("retry=1" in url for url in backend.assets if MODULE in url), "Failed import was not retried with fresh URL"
    assert not errors, errors
    await context.close()
    print("PASS: corrupted data rejection + recovery and failed module import retry", flush=True)


async def test_motion_mobile_fallback(browser):
    context, page, backend, errors = await mount(browser, viewport={"width": 390, "height": 844}, reduced_motion="reduce")
    await ready(page)
    assert await page.locator("#insectBrain").get_attribute("data-playing") == "false"
    assert (await state(page))["tick"] == 0
    assert await page.locator("#ibOrbit").get_attribute("aria-pressed") == "false"
    assert await page.evaluate("document.documentElement.scrollWidth <= innerWidth + 1"), "Mobile viewport has horizontal overflow"
    await page.screenshot(path=str(OUT / "ecai-insect-mobile.png"), full_page=True)
    await page.locator("#ibPlay").click()
    await page.wait_for_function("Number(document.querySelector('#insectBrain').dataset.tick) > 0")
    await pause(page)
    assert not errors, errors
    await context.close()

    context, page, backend, errors = await mount(browser, fallback=True)
    await ready(page)
    assert await page.locator("#insectBrain").get_attribute("data-renderer") == "Canvas 2D"
    assert await page.locator("#ibBrainCanvas").evaluate("c => !!c.getContext('2d')")
    await page.locator("#ibVerify").click()
    assert await page.locator("#insectBrain").get_attribute("data-replay") == "true"
    await pause(page)
    await page.screenshot(path=str(OUT / "ecai-insect-fallback.png"), full_page=True)
    assert not errors, errors
    await context.close()
    print("PASS: responsive mobile, reduced-motion start, and functional Canvas 2D fallback", flush=True)


async def main():
    async with async_playwright() as playwright:
        configured = os.environ.get("CHROMIUM")
        bundled = Path(playwright.chromium.executable_path)
        executable = configured or (str(bundled) if bundled.is_file() else shutil.which("chromium"))
        if not executable:
            raise RuntimeError("Chromium not installed. Set CHROMIUM or install Playwright's browser.")
        browser = await playwright.chromium.launch(
            executable_path=executable, headless=True,
            args=["--no-sandbox", "--disable-dev-shm-usage", "--enable-webgl", "--use-angle=swiftshader", "--enable-unsafe-swiftshader"],
        )
        try:
            await test_dashboard_and_interactions(browser)
            await test_error_recovery(browser)
            await test_motion_mobile_fallback(browser)
        finally:
            await browser.close()
    print("PASS: all insect dashboard browser checks; screenshots: " + str(OUT), flush=True)


if __name__ == "__main__":
    asyncio.run(main())
