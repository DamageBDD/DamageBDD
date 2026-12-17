"""Offline Chromium regression of conversation index selector and layout.

Runs from generated HTML/CSS fixtures without a network connection; it does
not claim a live model or indexer has been verified.
"""
import os
from pathlib import Path
from shutil import which
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[1]
STATIC = ROOT / "priv" / "static"
TEMPLATE = ROOT / "priv" / "templates" / "ui" / "dashboard" / "ecai_console.mustache"


def main():
    source = TEMPLATE.read_text()
    start = source.index('<section class="view" data-panel="chat"')
    stop = source.index('<section class="view" data-panel="indexing"', start)
    chat = source[start:stop].replace('class="view" data-panel="chat"', 'class="view is-visible" data-panel="chat"')
    chat = chat.replace('aria-labelledby="chatTitle" hidden', 'aria-labelledby="chatTitle"')
    html = '''<html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head><body>
      <div id="ecaiConsole" data-active-view="chat" class="console-shell">
        <div class="console-body"><main class="console-main">''' + chat + '''</main></div>
      </div></body></html>'''
    css = ''.join((STATIC / "css" / name).read_text() for name in [
        'ecai-console.css', 'ecai-knowledge-workspace.css', 'ecai-conversation-indexes.css'])
    theme = ''':root {--theme-color-scheme:dark;--theme-bg:#0c1421;--theme-surface:#182636;
        --theme-surface-alt:#213247;--theme-text:#e4eefd;--theme-muted:#b2c2d9;
        --theme-border:#53617a;--theme-accent:#9cd579;--theme-accent-soft:#253c36;
        --theme-control-border:#60718b;--theme-on-accent:#0d1b14;}'''
    # Exercise the production selector, capability check and send function.
    # Stub the unrelated account controls and HTTP responses.
    model = (STATIC / "js" / "ecai-knowledge-search.js").read_text().replace('export function ', 'function ')
    console = (STATIC / "js" / "ecai-console.js").read_text()
    chooser = console[console.index('  const chatIndexChooser ='):console.index('  initIndexSamples({')]
    turns = console[console.index('  function addChatMessage('):console.index('  function renderChatMessages(')]
    send = console[console.index('  async function sendChat('):console.index('  function openChatSearch(')]
    init = '''
      const state = {authEpoch:1, chatViewEpoch:1, authenticated:true, chatAttachments:[], view:"chat"};
      const $ = id => document.getElementById(id), put = (id, text) => $(id).textContent = text;
      const chatPersonalityAvailable = () => true, chatOutbound = text => text;
      const showError = error => error.message, expectSuccess = data => data;
      const sizeChatPrompt = () => {}, renderChatThreadControls = () => {}, renderChatAttachments = () => {};
      const ensurePersistentConversation = async () => "saved", refreshChatWorkspace = async () => {};
      function element(tag, className, text) {
        const el = document.createElement(tag);
        el.className = className;
        el.textContent = text;
        return el;
      }
      window.__posts = [];
      window.__health = {retrieval:{index_selection:true}, inference:{authentication_required:true}};
      window.__indexes = [
          {id:'shared',label:'Shared live index',kind:'shared',scope:'public',state:'ready'},
          {id:'wikimedia',label:'Wikimedia',kind:'wikimedia',scope:'public',state:'unavailable'},
          {id:'public-ipfs',label:'public-ipfs',kind:'disk',scope:'public',state:'ready'}
      ];
      async function request(path, options) {
        if (path === "/ecai/knowledge/indexes") return {ok:true,indexes:__indexes};
        if (options.method !== "POST") return structuredClone(__health);
        const body = options.body;
        __posts.push({path,body});
        const selection = body.indexes === "none"
          ? {mode:window.__wrongMode ? "all" : "none",indexes:[]}
          : {mode:"selected",indexes:body.indexes};
        return {ok:true,reply:window.__wrongMode ? "Unexpected reply" : "Reply",
          selection,retrieval:{selection,count:window.__count || 0}};
      }
      window.__scope = () => chatIndexChooser.body();
      window.__send = async () => {
        $("chatPrompt").value = "Hello";
        await sendChat(new Event("submit"));
      };
    '''
    with sync_playwright() as p:
        binary = os.getenv('CHROMIUM_EXECUTABLE') or which('chromium') or which('chromium-browser') or which('google-chrome')
        launch_opts = {'headless': True, 'args': ['--no-sandbox']}
        if binary: launch_opts['executable_path'] = binary
        browser = p.chromium.launch(**launch_opts)
        try:
            page = browser.new_page(viewport={'width':1400,'height':880})
            page.set_content(html)
            page.add_style_tag(content=css + theme)
            page.add_script_tag(content=model + init + chooser + turns + send)
            page.wait_for_function('Boolean(window.__scope)')
            assert not page.locator('#chatIndexes').evaluate('(e) => e.open'), 'accordion must start closed'
            assert page.evaluate('JSON.stringify(window.__scope())') == '{}'
            assert page.locator('#chatIndexSummary').inner_text() == 'All indexes'
            page.locator('#chatIndexes > summary').click()
            direct = page.get_by_role('button', name='Direct · no index')
            direct.click()
            assert page.evaluate('__scope()') == {'indexes': 'none'}
            assert page.locator('#chatIndexSummary').inner_text() == 'Direct · no index'
            page.get_by_role('checkbox',name='Search Shared live index').check()
            assert page.evaluate('JSON.stringify(window.__scope())') == '{"indexes":["shared"]}'
            assert '1 selected' in page.locator('#chatIndexSummary').inner_text()
            page.evaluate('__send()')
            assert page.evaluate('__posts[0].body.indexes') == ['shared']
            # Even a successful selected-index request cannot authorize direct mode.
            direct.click()
            page.evaluate('__send()')
            assert page.evaluate('__posts.length') == 1
            assert page.locator('#chatPrompt').input_value() == 'Hello'
            assert 'does not support direct chat' in page.locator('#chatStatus').inner_text()
            page.evaluate('__indexes = []; __health.retrieval.direct_chat = true')
            page.get_by_role('button', name='Refresh list').click()
            assert 'No indexes' in page.locator('#chatIndexChoices').inner_text()
            page.evaluate('__send()')
            assert page.evaluate('__posts[1]') == {
                'path': '/ecai/conversations/saved/messages', 'body': {'message': 'Hello', 'indexes': 'none'}}
            assert page.locator('#chatRetrievalStatus').inner_text() == 'Direct · no index retrieval'
            page.evaluate("""Object.defineProperty(navigator, 'clipboard',
                {value:{writeText: async text => { window.copied = text; }}})""")
            page.get_by_role('button', name='Copy', exact=True).last.click()
            assert page.evaluate('window.copied') == 'Reply'
            assert page.locator('.chat-history-actions a[target="_blank"]').get_attribute("href") == "/dashboard#chat"
            # Reject a successful HTTP response if the backend ignored the selected mode.
            page.evaluate('__wrongMode = true; __send()')
            assert 'did not confirm direct chat' in page.locator('#chatMessages').inner_text()
            assert 'Unexpected reply' not in page.locator('#chatMessages').inner_text()
            page.evaluate('__wrongMode = false; __count = 1; __send()')
            assert page.locator('#chatStatus').inner_text().startswith('Request failed')
            page.evaluate('state.authenticated = false; state.authEpoch++; __count = 0; __send()')
            assert 'Sign in' in page.locator('#chatStatus').inner_text()
            assert page.evaluate('__posts.length') == 4
            assert page.locator('#chatPrompt').input_value() == 'Hello'
            # A node advertising guest inference can use the temporary session endpoint.
            page.evaluate('__health.inference.authentication_required = false; __send()')
            assert page.evaluate('__posts[4].path') == '/ecai/chat'
            assert page.evaluate('__posts[4].body.indexes') == 'none'
            page.get_by_role('button',name='All indexes').click()
            assert page.evaluate('JSON.stringify(window.__scope())') == '{}'
            assert page.locator('.chat-workspace').bounding_box()['width'] > 800
            page.set_viewport_size({'width': 540, 'height': 760})
            assert page.locator('#chatIndexes').bounding_box()['width'] <= 540
            assert page.evaluate('document.documentElement.scrollWidth <= window.innerWidth + 2')
            print('Browser checks passed: catalog, all/selected/direct, capability and reply checks, mobile layout')
        finally:
            browser.close()


if __name__ == '__main__':
    main()
