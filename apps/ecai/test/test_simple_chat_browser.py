#!/usr/bin/env python3
"""Run with Python Playwright + Chromium in the DamageBDD checkout.

Real chat and shared auth assets, intercepted HTTP only. No account, inference,
payment service or live ECAI node is contacted.
"""
import asyncio
import os
import re
import shutil
from urllib.parse import urlsplit

from playwright.async_api import async_playwright, expect
from test_dashboard_auth_browser import APP, DAMAGE, ORIGIN, Backend, render

CHATS = "/ecai/conversations"
THREAD = CHATS + "/" + "a" * 32
TURNS = THREAD + "/messages"
REPLY = 'Answer 1 <img src=x onerror="window.injected=true">'
CODE = 'example() ->\n    <<"<em>text</em>">>.'
CODE_REPLY = f"Example\n```erlang\n{CODE}\n```\n\n```text\nSecond snippet\n```"


def chat_html(history=True):
    ctx = dict(brand_name="ECAI", has_chat_history=history,
               logo_image="/static/img/ecai-brain.svg", auth_brand_name="ECAI",
               auth_brand_label="INTELLIGENCE FABRIC", auth_brand_alt="ECAI brain mark",
               auth_callback_path="/", auth_auto_open="false", auth_allow_guest=True,
               auth_hide_node_wallet=True)
    templates = "priv/templates/ui/dashboard"
    ctx["browser_auth_modal"] = render((DAMAGE / templates / "auth_modal.mustache").read_text(), ctx)
    return render((APP / templates / "ecai_chat.mustache").read_text(), ctx)


class ChatBackend(Backend):
    def __init__(self, history=True):
        super().__init__()
        self.history = history
        self.thread = dict(id="a" * 32, title="My saved chat", updated_at=1700000000000,
                           personality_ref="default", project_id=None)
        self.messages = []
        self.turns = []
        self.direct_available = True
        self.release = asyncio.Event()

    async def route(self, route):
        req = route.request
        url = urlsplit(req.url)
        path = url.path
        if url.netloc != urlsplit(ORIGIN).netloc:
            return await route.abort()
        if path in ("/", "/chat"):
            return await route.fulfill(body=chat_html(self.history), content_type="text/html")
        if path == "/api/themes/css":
            return await route.fulfill(body="", content_type="text/css")
        if path.startswith("/static/") and path.endswith(".svg"):
            return await route.fulfill(path=APP / "priv" / path.lstrip("/"), content_type="image/svg+xml")
        if path == "/ecai/chat" and req.method == "GET":
            self.requests.append((req.method, path))
            return await route.fulfill(json=dict(status="ok", retrieval=dict(direct_chat=self.direct_available)))
        if not (path.startswith(CHATS) or path == "/ecai/compute/connectors"
                or (path == "/ecai/chat" and req.method == "POST")):
            return await super().route(route)

        self.requests.append((req.method, path))
        session = self.session(req)
        if not session or req.headers.get("authorization") != "Bearer " + session["access_token"]:
            return await route.fulfill(status=401, json={"error": "authenticated_account_required"})
        if path == "/ecai/compute/connectors":
            billing = dict(available=True, currency="DAMAGE", price_units=100000000, decimals=8)
            return await route.fulfill(json=dict(ok=True, data=dict(mode="node", billing=billing)))
        if path == "/ecai/chat":
            body = req.post_data_json
            self.turns.append((body, req.headers.get("idempotency-key")))
            first = len(self.turns) == 1
            if first:
                await self.release.wait()
            selection = dict(mode=body.get("indexes", "all"), indexes=[])
            return await route.fulfill(json=dict(status="ok", reply="Old answer" if first else "New answer",
                                                 selection=selection, retrieval=dict(selection=selection, count=0),
                                                 session_id=body["session_id"]))
        if path == CHATS and req.method == "GET":
            return await route.fulfill(json=dict(ok=True, conversations=[self.thread] if self.messages else []))
        if path == CHATS and req.method == "POST":
            return await route.fulfill(status=201, json=dict(ok=True, conversation=self.thread))
        if path == THREAD and req.method == "GET":
            return await route.fulfill(json=dict(ok=True, conversation=self.thread, messages=self.messages))
        if path == TURNS and req.method == "POST":
            body = req.post_data_json
            msg = body["message"]
            self.turns.append((body, req.headers.get("idempotency-key")))
            n = len(self.turns)
            self.messages.append(dict(role="user", content=msg))
            if n == 1:
                await self.release.wait()
            if msg == "Payment test":
                return await route.fulfill(status=402, json=dict(ok=False, error="insufficient_damage"))
            if msg == "Missing confirmation":
                return await route.fulfill(json=dict(ok=True, reply="Unconfirmed answer"))
            selection = dict(mode=body.get("indexes", "all"))
            if msg == "Unsaved":
                return await route.fulfill(json=dict(ok=True, reply="Visible reply", history_saved=False,
                                                     selection=selection, retrieval=dict(count=0, fallback="model")))
            if msg == "Whitespace":
                return await route.fulfill(json=dict(ok=True, reply="   "))
            if msg == "Learning":
                learning = dict(count=1, status="ok")
                meta = dict(retrieval_selection=selection, learning=learning)
                self.messages.append(dict(role="assistant", content="Learning reply", meta=meta))
                return await route.fulfill(json=dict(ok=True, reply="Learning reply", selection=selection,
                                                     retrieval=dict(count=0, learning=learning, selection=selection)))
            reply = CODE_REPLY if msg == "Show code" else REPLY if n == 1 else f"Answer {n}"
            self.messages.append(dict(role="assistant", content=reply, meta=dict(retrieval_selection=selection)))
            count = 0 if selection["mode"] == "none" else 2
            return await route.fulfill(json=dict(ok=True, conversation=self.thread, reply=reply, selection=selection,
                                                 retrieval=dict(count=count, partial=False, selection=selection)))
        return await route.fulfill(status=404, json=dict(error="unexpected_mock_route"))


async def check_composer(page):
    assert await page.evaluate("document.documentElement.scrollWidth <= innerWidth")
    for selector in ("#prompt", "#send", "#newWindow", "#knowledgeMode"):
        await expect(page.locator(selector)).to_be_in_viewport(ratio=0.99)


async def mount(browser, backend, signed_in=False):
    context = await browser.new_context(viewport={"width": 1440, "height": 900}, service_workers="block")
    if signed_in:
        session = backend.issue("custodial")
        await context.add_cookies([dict(name="sessionid", value=session["access_token"],
                                        url=ORIGIN, httpOnly=True, secure=True)])
    await context.route("**/*", backend.route)
    page = await context.new_page()
    page.set_default_timeout(8000)
    errors = []
    page.on("pageerror", lambda err: errors.append(str(err)))
    return context, page, errors


async def exercise(browser):
    backend = ChatBackend()
    context, page, errors = await mount(browser, backend)
    await page.goto(ORIGIN + "/")
    prompt, send = page.locator("#prompt"), page.locator("#send")
    messages, notice = page.locator("#messages"), page.locator("#notice")
    modal = page.locator("#login-modal [role=dialog]")
    await expect(modal).to_be_hidden()
    await check_composer(page)
    await page.locator("#suggestions button").first.click()
    await expect(prompt).not_to_have_value("")
    await expect(modal).to_be_hidden()

    draft = "Explain how ECAI retrieves knowledge."
    await prompt.fill(draft)
    await send.click()
    await expect(modal).to_be_visible()
    await page.locator("#login-username").fill("operator@example.test")
    await page.locator("#password").fill("FixtureOnly!123")
    await page.locator("#loginSubmitBtn").click()
    await expect(page.locator("#signOut")).to_be_visible()
    await expect(modal).to_be_hidden()
    await expect(prompt).to_have_value(draft)
    await expect(page.locator("#computeNote")).to_contain_text("1 DAMAGE")
    assert backend.count(CHATS, "POST") == 0 and not backend.turns
    assert not await page.evaluate("s => JSON.stringify([localStorage, sessionStorage]).includes(s)", draft)

    # Fewer than 16,384 characters, but over 16 KiB when encoded as UTF-8.
    await prompt.fill("€" * 5500)
    await prompt.press("Enter")
    await expect(notice).to_contain_text(re.compile("16|long|large|limit", re.I))
    assert backend.count(CHATS, "POST") == 0
    await prompt.fill(draft)
    async with page.expect_request(ORIGIN + TURNS):
        await prompt.press("Enter")
    await expect(send).to_be_disabled()
    await expect(page.locator("#noIndex")).to_be_disabled()
    await send.evaluate("button => button.click()")
    await page.keyboard.press("Enter")
    backend.release.set()
    await expect(messages).to_contain_text(REPLY)
    await expect(messages.locator("img[src=x]")).to_have_count(0)
    assert not await page.evaluate("!!window.injected")

    await prompt.fill("Follow up")
    await prompt.press("Shift+Enter")
    await page.keyboard.insert_text("please")
    await send.click()
    await expect(messages).to_contain_text("Answer 2")
    assert [body for body, _ in backend.turns] == [dict(message=draft), dict(message="Follow up\nplease")]
    keys = [key for _, key in backend.turns]
    assert all(keys) and len(set(keys)) == len(keys)
    assert backend.count(CHATS, "POST") == 1

    await page.set_viewport_size({"width": 360, "height": 740})
    await check_composer(page)
    await page.locator("#newChat").click()
    await expect(messages).not_to_contain_text(draft)
    await check_composer(page)
    await page.locator("#historyButton").click()
    await expect(page.locator("#historyDialog")).to_be_visible()
    await page.locator("#historyList").get_by_text("My saved chat").click()
    await expect(messages).to_contain_text(REPLY)
    assert backend.count(THREAD, "GET") == 1
    await check_composer(page)
    await prompt.fill("Payment test")
    await send.click()
    await expect(notice).to_contain_text(re.compile("DAMAGE|balance|credit|payment", re.I))
    await prompt.fill("Try another question")
    await send.click()
    await expect(messages).to_contain_text("Answer 4")
    assert backend.count(CHATS, "POST") == 1 and backend.count(TURNS, "POST") == 4
    assert not any(backend.count(path, "POST") for path in ("/ecai/chat", "/ecai/search", "/v1/chat/completions"))

    await page.locator("#signOut").click()
    await expect(page.locator("#signIn")).to_be_visible()
    await expect(messages).not_to_contain_text(REPLY)
    assert backend.count("/accounts/session/logout", "POST") == 1
    await page.locator("#signIn").click()
    await expect(modal).to_be_visible()
    await page.locator("[data-auth-dismiss]").click()
    await page.route(ORIGIN + "/accounts/auth/options",
                     lambda route: route.fulfill(json={"origin": "https://other.test"}))
    await prompt.fill("Private text")
    await send.click()
    await expect(notice.locator("a")).to_have_attribute("href", "https://other.test/chat")
    await expect(modal).to_be_hidden()
    assert backend.count("/accounts/login") == 1
    assert not errors, errors
    await context.close()


async def exercise_single_turn(browser):
    backend = ChatBackend(history=False)
    context, page, errors = await mount(browser, backend, signed_in=True)
    # Simulate a transport that delivers a reply even after the user starts over.
    await page.add_init_script("""const request = fetch;
        window.fetch = (path, opts) => request(path, path === '/ecai/chat'
            ? {...opts, signal: undefined} : opts);""")
    await page.goto(ORIGIN + "/chat")
    await expect(page.locator("#signOut")).to_be_visible()
    await expect(page.locator("#historyButton")).to_be_hidden()
    prompt, send, messages = page.locator("#prompt"), page.locator("#send"), page.locator("#messages")
    await page.locator("#file").set_input_files(dict(name="bad.txt", mimeType="text/plain", buffer=b"a\x00b"))
    await expect(page.locator("#notice")).to_contain_text("UTF-8")
    await expect(send).to_be_disabled()
    await page.locator("#file").set_input_files(dict(name="note.txt", mimeType="text/plain", buffer=b"Test data"))
    await expect(page.locator("#removeFile")).to_contain_text("note.txt")
    assert not backend.turns
    await prompt.fill("Summarise")
    async with page.expect_request(ORIGIN + "/ecai/chat"):
        await send.click()
    await expect(page.locator("#removeFile")).to_be_hidden()
    await page.locator("#newChat").click()
    await prompt.fill("Next question")
    async with page.expect_response(ORIGIN + "/ecai/chat") as late:
        backend.release.set()
    assert (await (await late.value).json())["reply"] == "Old answer"
    await expect(prompt).to_have_value("Next question")
    await page.locator("#noIndex").check()
    await send.click()
    await expect(messages).to_contain_text("New answer")
    await expect(messages).not_to_contain_text("Old answer")
    (first, key1), (second, key2) = backend.turns
    assert key1 and key2 and key1 != key2
    assert first["session_id"] != second["session_id"]
    assert "Summarise" in first["message"] and "note.txt" in first["message"] and "Test data" in first["message"]
    assert second["message"] == "Next question" and second["indexes"] == "none"
    assert not any(path.startswith(CHATS) for _, path in backend.requests)
    assert not errors, errors
    await context.close()


async def exercise_learning(browser):
    backend = ChatBackend()
    backend.release.set()
    context, page, errors = await mount(browser, backend, signed_in=True)
    await page.goto(ORIGIN + "/chat")
    await expect(page.locator("#historyButton")).to_be_visible()
    prompt, send = page.locator("#prompt"), page.locator("#send")
    tools, notice = page.locator(".answer-tools"), page.locator("#notice")
    await prompt.fill("Learning")
    await send.click()
    await expect(tools).to_contain_text("ECAI learning · 1 match")
    await page.locator("#newChat").click()
    await page.locator("#historyButton").click()
    await page.locator("#historyList").get_by_text("My saved chat").click()
    await expect(tools).to_contain_text("ECAI learning · 1 match")
    await prompt.fill("Unsaved")
    await send.click()
    await expect(page.locator(".answer-text").last).to_contain_text("Visible reply")
    await expect(tools.last).to_contain_text("Model reply without matching sources")
    await expect(tools.last).to_contain_text("Unsaved reply")
    await expect(notice).to_contain_text("Copy this reply")
    await prompt.fill("Whitespace")
    await send.click()
    await expect(notice).to_contain_text("No reply was confirmed")
    await expect(page.locator("#pending")).to_be_hidden()
    await expect(tools).to_have_count(2)
    assert [body for body, _ in backend.turns] == [dict(message=s) for s in ("Learning", "Unsaved", "Whitespace")]
    assert backend.count("/ecai/chat", "POST") == 0
    assert not errors, errors
    await context.close()


async def exercise_direct(browser):
    backend = ChatBackend()
    backend.release.set()
    context, page, errors = await mount(browser, backend, signed_in=True)
    await page.goto(ORIGIN + "/")
    await page.set_viewport_size(dict(width=320, height=640))
    await expect(page.locator("#historyButton")).to_be_visible()
    await check_composer(page)
    prompt, send = page.locator("#prompt"), page.locator("#send")
    await page.locator("#noIndex").check()
    await prompt.fill("Show code")
    async with context.expect_page() as popup:
        await page.locator("#newWindow").click()
    other = await popup.value
    await other.wait_for_url(ORIGIN + "/chat")
    await expect(other.locator("#prompt")).to_have_value("")
    await expect(other.locator("#noIndex")).not_to_be_checked()
    assert await other.evaluate("window.opener === null")
    await other.close()
    await expect(prompt).to_have_value("Show code")

    backend.direct_available = False
    await send.click()
    await expect(page.locator("#notice")).to_contain_text("No index")
    assert not backend.turns and backend.count(CHATS, "POST") == 0
    backend.direct_available = True
    await send.click()
    await expect(page.locator(".answer-tools")).to_contain_text("No index")
    assert backend.turns[0][0] == dict(message="Show code", indexes="none")
    await expect(page.locator("pre code").first).to_have_text(CODE)
    await expect(page.locator("pre em")).to_have_count(0)
    await page.evaluate("""Object.defineProperty(navigator, 'clipboard',
        {configurable:true, value:{writeText: async text => { window.copied = text; }}})""")
    copies = page.get_by_role("button", name="Copy code", exact=True)
    await expect(copies).to_have_count(2)
    await copies.first.click()
    assert await page.evaluate("window.copied") == CODE
    await page.get_by_role("button", name="Copy", exact=True).click()
    assert await page.evaluate("window.copied") == CODE_REPLY
    await page.evaluate("Object.defineProperty(navigator, 'clipboard', {value: undefined})")
    await copies.last.click()
    await expect(page.locator(".manual-copy")).to_have_value("Second snippet")
    await prompt.fill("Missing confirmation")
    await send.click()
    await expect(page.locator("#notice")).to_contain_text("did not confirm")
    await expect(page.locator("#messages")).not_to_contain_text("Unconfirmed answer")
    assert len(backend.turns) == 2 and backend.count("/ecai/chat", "POST") == 0
    await page.locator("#newChat").click()
    await expect(page.locator("#noIndex")).not_to_be_checked()
    assert not errors, errors
    await context.close()


async def main():
    async with async_playwright() as pw:
        browser = await pw.chromium.launch(executable_path=os.getenv("CHROMIUM") or shutil.which("chromium"))
        try:
            await exercise(browser)
            await exercise_single_turn(browser)
            await exercise_direct(browser)
            await exercise_learning(browser)
        finally:
            await browser.close()
    print("PASS simple chat · sign-in, turns, billing, history, mobile, files, new window, no index, clipboard, learning and unsaved replies")


if __name__ == "__main__":
    asyncio.run(main())
