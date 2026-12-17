#!/usr/bin/env python3
"""Run with Python and Playwright. Set CHROMIUM to override /usr/bin/chromium."""
from html import escape
import json
import os
from pathlib import Path
from urllib.parse import urlsplit

from playwright.sync_api import expect, sync_playwright


PRIV = Path(__file__).resolve().parents[2] / 'priv'
ORIGIN = 'https://reports.test'
HASH = 'Qm' + 'a' * 44
BASE = f'/reports/{HASH}/'
FILES = ('74.html', '74.plain.txt', '74.color.txt')
LEGACY = """
<tr><td>Feature</td><td>Public documentation</td><td>tags: <<>></td><td>1</td><td>[]</td></tr>
<tr><td>Scenario</td><td>Home page</td><td>tags: [<<>>]</td><td>2</td><td>[]</td></tr>
<tr><td>Given</td><td>"I am using server https://example.test"</td><td><<>></td><td>3</td><td>success</td></tr>
<tr><td>Scenario</td><td>Help page</td><td>tags: [<<"@api">>]</td><td>4</td><td>[]</td></tr>
<tr><td>When</td><td>"I request help"</td><td><<>></td><td>5</td><td>success</td></tr>
<tr><td>Then</td><td>"I expect 200"</td><td><<>></td><td>6</td><td>fail</td></tr>
<tr class='failure'><td colspan='5'><strong>Failure:</strong><pre>Expected 200 &amp; received 503</pre></td></tr>
<tr><td>And</td><td>"I print the response"</td><td><<>></td><td>7</td><td>skip</td></tr>
<code class='stderr'>Old log </textarea></pre><img src="/probe" onerror="window.injected=true">
<script>window.injected=true</script></code>
"""


def row(*cells):
    return '<tr data-report="2">' + ''.join(f'<td>{escape(c)}</td>' for c in cells) + '</tr>'


def render(template, fragment):
    """Substitute the same escaped fields and prebuilt list markup as the two handlers."""
    items = ''.join(f'<li><a href="{BASE}{name}">{name}</a></li>' for name in FILES)
    html = (PRIV / 'templates' / template).read_text(encoding='utf-8')
    return (html.replace('{{hash}}', HASH).replace('{{path}}', FILES[0])
            .replace('{{report_url}}', BASE).replace('{{{reports_list}}}', items)
            .replace('{{report_fragment}}', escape(fragment)))


def fits(page):
    assert page.evaluate('document.documentElement.scrollWidth <= innerWidth'), page.url


def check(page):
    errors = []
    page.on('pageerror', lambda error: errors.append(str(error)))
    fragment, metadata = LEGACY, None

    def respond(route):
        url = urlsplit(route.request.url)
        path = url.path
        if url.netloc == 'reports.test' and route.request.method == 'GET':
            if path in (BASE, BASE + FILES[0]):
                template = 'report.mustache' if path == BASE else 'report_html.mustache'
                return route.fulfill(content_type='text/html; charset=utf-8', body=render(template, fragment))
            if path == BASE + 'run.meta':
                return route.fulfill(json=metadata) if metadata else route.fulfill(status=404)
            if path in ('/static/css/report-viewer.css', '/static/js/report-viewer.js',
                        '/static/img/logo.png', '/static/img/favicon.ico'):
                return route.fulfill(path=PRIV / path[1:])
        errors.append(f'Unexpected request: {route.request.url}')
        route.abort()

    page.route('**/*', respond)
    page.goto(ORIGIN + BASE + FILES[0])
    expect(page.locator('h1')).to_contain_text('Public documentation')
    outcome = page.locator('#outcome')
    expect(outcome).to_have_attribute('data-run-status', 'failed')
    scenarios = page.locator('details.scenario')
    expect(scenarios).to_have_count(2)
    expect(page.locator('.step[data-status=passed]')).to_have_count(2)
    expect(page.locator('.step[data-status=skipped]')).to_have_count(1)
    expect(scenarios.last).to_contain_text('Expected 200 & received 503')
    assert '<<>>' not in scenarios.first.text_content()
    assert not page.evaluate('Boolean(window.injected)')
    expect(page.locator('img[src="/probe"]')).to_have_count(0)
    summary = scenarios.last.locator('summary').first
    summary.focus()
    if not scenarios.last.evaluate('el => el.open'):
        page.keyboard.press('Enter')
    page.keyboard.press('Enter')
    expect(scenarios.last).to_have_js_property('open', False)
    page.locator('#jump').click()
    expect(page.locator('.step[data-status=failed]')).to_be_visible()
    page.locator('[data-filter=failed]').click()
    expect(page.locator('details.scenario:visible')).to_have_count(1)
    expect(page.locator('details.scenario:visible .step')).to_have_count(3)
    page.locator('[data-filter=all]').click()
    page.locator('#search').fill('using server')
    expect(scenarios.first).to_be_visible()
    expect(scenarios.last).to_be_hidden()
    page.locator('#search').fill('received 503')
    expect(scenarios.first).to_be_hidden()
    expect(scenarios.last).to_be_visible()
    page.locator('#search').clear()
    expect(scenarios.first).to_be_visible()
    expect(scenarios.last).to_be_visible()
    page.locator('#search').fill('Old log')
    expect(page.locator('details.output pre').filter(has_text='Old log')).to_be_visible()
    page.keyboard.press('Escape')
    page.locator('#search').clear()
    page.locator('a.line').last.click()
    assert page.url.endswith('#step-2-3')
    page.reload()
    expect(page.locator('.step:target')).to_contain_text('I print the response')
    page.locator('.export summary').click()
    with page.expect_download() as result:
        page.get_by_role('button', name='Report JSON').click()
    data = json.loads(result.value.path().read_bytes())
    assert data['groups'][1]['events'][1]['reason'] == 'Expected 200 & received 503'
    page.get_by_role('button', name='Run details').click()
    expect(page.get_by_role('dialog')).to_contain_text(HASH)
    page.keyboard.press('Escape')
    expect(page.get_by_role('dialog')).not_to_be_visible()
    page.locator('#theme').click()
    expect(page.locator('html')).to_have_attribute('data-theme', 'dark')
    fits(page)

    # Historical ~p output wraps decimal UTF-8 bytes between quoted lines.
    def with_description(value):
        return LEGACY.replace('<td>[]</td>', f'<td>{value}</td>', 1)

    old = ('[<<240,159,\n       167,170,32,76,52,48,50>>, <<"What this test does">>,\n'
           ' <<>>, <<78,87,67,32,226,134,146,32,52,48,50>>, '
           r'<<"Use \"wallet\", then <img src=/inert>"/utf8>>]')
    expected = '🧪 L402\nWhat this test does\n\nNWC → 402\nUse "wallet", then <img src=/inert>'
    fragment = with_description(old)
    page.reload()
    description = page.locator('#description')
    assert description.inner_text() == '🧪 L402'
    assert description.text_content() == expected
    assert old in page.locator('#source pre').text_content()
    expect(description.locator('img')).to_have_count(0)
    toggle = page.locator('.description-toggle')
    expect(toggle).to_have_attribute('aria-expanded', 'false')
    toggle.press('Enter')
    expect(toggle).to_have_attribute('aria-expanded', 'true')
    assert description.inner_text() == expected
    toggle.press('Space')
    expect(toggle).to_have_attribute('aria-expanded', 'false')
    page.emulate_media(media='print')
    assert description.inner_text() == expected
    expect(toggle).to_be_hidden()
    page.emulate_media(media='screen')
    page.locator('.export summary').click()
    with page.expect_download() as result:
        page.get_by_role('button', name='Report JSON').click()
    assert json.loads(result.value.path().read_bytes())['description'] == expected

    for raw, shown in [('<<65,66>>', 'AB'), ('[<<"One">>,<<"Two">>]', 'One\nTwo'),
                       ('[<<256>>]', None), ('[<<255>>]', None), ('[<<65>>,bad]', None),
                       ('literal <<65>>', None), ('[<<65>>,]', None)]:
        fragment = with_description(raw)
        page.reload()
        assert description.text_content() == (shown if shown is not None else raw)
        expect(toggle).to_have_count(0)
    # Version 2 descriptions are always literal, even if they resemble old terms.
    fragment = row('Feature', 'Literal', '', '1', '[<<65>>,<<"Two">>]')
    page.reload()
    assert description.text_content() == '[<<65>>,<<"Two">>]'

    # A single worker can have all passing steps in a failed run.
    page.set_viewport_size({'width': 320, 'height': 760})
    metadata = {'status': 'failed', 'run_id': 'worker-test', 'execution_time_hires': 1.25}
    fragment = (row('Feature', 'Café & docs', '@api', '1', '') +
                row('Scenario', 'Long URL', '', '2', '') +
                row('Given', 'Match <title> & ' + 'a' * 400, '', '3', 'success'))
    page.reload()
    expect(page.locator('h1')).to_contain_text('Café & docs')
    expect(page.locator('.step[data-status=passed]')).to_contain_text('Match <title> &')
    expect(outcome).to_have_attribute('data-run-status', 'failed')
    fits(page)
    metadata = {'result': 'assertion_failure'}
    page.reload()
    expect(outcome).to_have_attribute('data-run-status', 'failed')
    metadata = {'status': 'passed'}
    fragment = row('Given', 'Preview', 'example payload', '8', 'dry')
    page.reload()
    expect(outcome).to_have_attribute('data-run-status', 'dry')
    expect(page.locator('#summary .rate strong')).to_have_text('—')
    page.locator('#search').fill('example payload')
    expect(page.locator('.output pre')).to_be_visible()
    fits(page)

    # The same file may contain both the preview and the actual run.
    fragment = (row('Scenario', 'Payment', '', '7', '') + fragment +
                row('Scenario', 'Payment', '', '7', '') +
                row('Given', 'Execute', '', '8', 'success'))
    page.reload()
    expect(outcome).to_have_attribute('data-run-status', 'passed')
    expect(page.locator('#summary .rate strong')).to_have_text('100%')
    expect(page.locator('#summary .rate span')).to_have_text('1 of 1 passed')
    expect(page.locator('#summary .ring .dry')).to_have_count(0)
    expect(page.locator('#summary .dry strong')).to_have_text('1')
    expect(page.locator('.scenario-stats').first).to_contain_text('Dry run')
    expect(page.locator('#notice')).to_have_count(0)
    fits(page)
    fragment += row('Then', 'Failed check', '', '9', 'fail')
    page.reload()
    expect(page.locator('#summary .rate strong')).to_have_text('50%')
    expect(page.locator('#notice')).to_contain_text('different result')
    metadata = None
    page.reload()
    expect(outcome).to_have_attribute('data-run-status', 'failed')
    fragment = row('Then', 'Unexecuted', '', '9', 'dry') + row('And', 'New state', '', '10', 'other')
    page.reload()
    expect(page.locator('.step[data-status=dry]')).to_have_count(1)
    expect(page.locator('.step[data-status=unknown]')).to_have_count(1)
    expect(page.locator('.step[data-status=passed]')).to_have_count(0)
    expect(outcome).not_to_have_attribute('data-run-status', 'passed')
    fragment = row('Then', 'An unmatched step', '', '11', 'notfound')
    page.reload()
    expect(outcome).to_have_attribute('data-run-status', 'failed')
    expect(page.locator('.failure pre')).to_contain_text('No matching step')
    fragment = '<tr><td>Status</td><td>Fail</td><td>LineNo: 5</td><td>Message:Syntax error</td></tr>'
    page.reload()
    expect(page.locator('.step')).to_contain_text('Syntax error')
    expect(outcome).to_have_attribute('data-run-status', 'failed')
    fragment = ''
    page.reload()
    expect(page.locator('.step')).to_have_count(0)
    expect(page.locator('h1')).to_be_visible()
    expect(outcome).not_to_have_attribute('data-run-status', 'passed')
    fits(page)
    page.goto(ORIGIN + BASE)
    for name in FILES:
        expect(page.locator(f'a[href="{BASE}{name}"]').first).to_be_visible()
    fits(page)
    assert not errors, errors


if __name__ == '__main__':
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path=os.environ.get('CHROMIUM', '/usr/bin/chromium'))
        page = browser.new_page(viewport={'width': 1280, 'height': 840}, color_scheme='light')
        page.set_default_timeout(4000)
        check(page)
        browser.close()
    print('Report viewer browser checks passed')
