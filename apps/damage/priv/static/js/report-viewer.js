/* The public IPFS pages deliberately have no dashboard, account or CDN dependencies. */
(() => {
  'use strict';
  const {cid, base, file} = document.body.dataset;
  const byId = id => document.getElementById(id);
  const el = (tag, cls = '', text = '') => {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    node.textContent = text;
    return node;
  };
  const paths = {
    check: 'M5 12l4 4L19 6',
    x: 'M6 6l12 12M6 18L18 6',
    skip: 'M5 6l8 6-8 6zM17 6v12',
    dry: 'M8 3h8M10 3v7L4 20h16l-6-10V3M8 14h8',
    unknown: 'M8 8a4 4 0 1 1 6 3.5Q12 13 12 15M12 19v.1',
    link: 'M10 13a5 5 0 0 0 7 .2l3-3a5 5 0 0 0-7-7l-2 2M14 11a5 5 0 0 0-7-.2l-3 3a5 5 0 0 0 7 7l2-2',
    copy: 'M9 8h10q2 0 2 2v9q0 2-2 2H9q-2 0-2-2v-9q0-2 2-2ZM16 5q0-2-2-2H5q-2 0-2 2v9q0 2 2 2',
    down: 'M6 9l6 6 6-6', right: 'M9 6l6 6-6 6', arrow: 'M4 12h16m-6-6 6 6-6 6',
    download: 'M12 3v12m-5-5 5 5 5-5M4 15v4q0 2 2 2h12q2 0 2-2v-4',
    print: 'M6 8V3h12v5M6 17H3V8h18v9h-3M6 14h12v7H6zM17 11h1',
    moon: 'M21 14a9.5 9.5 0 0 1-11-11 9.5 9.5 0 1 0 11 11Z',
    sun: 'M17 12a5 5 0 1 1-10 0 5 5 0 1 1 10 0ZM12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5',
    feature: 'M5 21V4m0 0c6-5 8 5 15 0v10c-7 5-9-5-15 0',
    time: 'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0ZM12 7v5l3 2',
    date: 'M5 5h14q2 0 2 2v12q0 2-2 2H5q-2 0-2-2V7q0-2 2-2ZM7 3v4m10-4v4M3 10h18',
    hash: 'M10 3 6 21m12-18-4 18M4 9h17M3 15h17',
    info: 'M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0ZM12 11v5m0-9v.3',
    stack: 'M2 7l10-5 10 5-10 5zM2 12l10 5 10-5M2 17l10 5 10-5',
    list: 'M9 6h12M9 12h12M9 18h12M3 6h1M3 12h1M3 18h1',
    search: 'M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0ZM15 15l6 6',
    collapse: 'M7 4l5 5 5-5M7 20l5-5 5 5', expand: 'M7 9l5-5 5 5M7 15l5 5 5-5',
    jump: 'M6 9l6 6 6-6M12 2v13M5 20h14',
    code: 'M7 7l-5 5 5 5m10-10 5 5-5 5M14 4l-4 16',
    terminal: 'M4 6l6 6-6 6m9 0h7',
    doc: 'M5 3h10l5 5v13H5ZM14 3v6h6M9 13h7m-7 4h5',
    folder: 'M3 6q0-2 2-2h5l3 3h6q2 0 2 2v9q0 2-2 2H5q-2 0-2-2Z'
  };
  function svgNode(tag, attrs) {
    const n = document.createElementNS('http://www.w3.org/2000/svg', tag);
    for (const [key, value] of Object.entries(attrs)) n.setAttribute(key, value);
    return n;
  }
  function icon(name) {
    const svg = svgNode('svg', {viewBox: '0 0 24 24', class: 'icon', 'aria-hidden': 'true'});
    svg.append(svgNode('path', {d: paths[name]}));
    return svg;
  }
  function button(label, symbol, handler, cls = '') {
    const b = el('button', cls);
    b.type = 'button';
    if (symbol) b.append(icon(symbol));
    if (cls.includes('icon-only')) {
      b.setAttribute('aria-label', label);
      b.title = label;
    } else b.append(el('span', '', label));
    if (handler) b.addEventListener('click', handler);
    return b;
  }
  function link(label, href, cls = '') {
    const a = el('a', cls, label);
    a.href = href;
    return a;
  }
  const labels = {passed: 'Passed', failed: 'Failed', skipped: 'Skipped', dry: 'Dry run', unknown: 'Unknown'};
  const symbols = {passed: 'check', failed: 'x', skipped: 'skip', dry: 'dry', unknown: 'unknown'};
  function mark(status) {
    const n = el('span', 'mark ' + status);
    n.append(icon(symbols[status]), el('span', 'sr', labels[status]));
    return n;
  }
  function statusOf(value) {
    switch (String(value).trim().toLowerCase()) {
      case 'success': case 'passed': case 'pass': case 'ok': return 'passed';
      case 'fail': case 'failed': case 'error': case 'notfound': case 'invalid_context': return 'failed';
      case 'skip': case 'skipped': return 'skipped';
      case 'dry': case 'dry_run': return 'dry';
      default: return 'unknown';
    }
  }
  function combined(states) {
    const found = new Set(states);
    if (found.has('failed')) return 'failed';
    // A preview and its execution can share one report. Dry steps do not
    // contradict a pass. Keep skips and unknown results inconclusive.
    if (found.size === 2 && found.has('dry') && found.has('passed')) return 'passed';
    return found.size === 1 ? states[0] : 'unknown';
  }
  function manifestStatus(m) {
    const declared = statusOf(m.status);
    if (declared !== 'unknown') return declared;
    // Match the historical run history model for pre-v2 manifests.
    if (m.result === 'success') return 'passed';
    return m.result && m.result !== 'unknown' ? 'failed' : 'unknown';
  }

  // Read only the formatter's row boundaries. Never parse a stored report as a
  // DOM tree: even a historical step or stdout chunk can contain active HTML.
  const entities = {'&lt;': '<', '&gt;': '>', '&quot;': '"', '&#39;': "'", '&amp;': '&'};
  const decode = s => s.replace(/&(?:lt|gt|quot|#39|amp);/g, m => entities[m]);
  function legacy(value) {
    let v = value.trim();
    if (/^(?:\[\]|<<>>|\[<<>>\]|undefined)$/.test(v)) return '';
    v = v.replace(/^\[?(<<".*?">>)\]?$/s, '$1').replace(/^<<(".*?")>>$/s, '$1');
    if (v.startsWith('"') && v.endsWith('"')) {
      try { return JSON.parse(v); } catch { return v.slice(1, -1); }
    }
    return v;
  }
  // Old ~p feature cells are a binary or a list of binaries, one per line.
  // Match the entire value, including pretty-printer whitespace. Do not
  // interpret arbitrary Erlang terms or search for bytes inside prose.
  function legacyDescription(value) {
    const raw = value.trim();
    if (!/^(?:\[\s*)?<</.test(raw)) return legacy(raw);
    const list = raw.startsWith('[');
    if (list && !raw.endsWith(']')) return raw;
    const source = list ? raw.slice(1, -1).trim() : raw;
    const item = /<<\s*(?:("(?:[^"\\]|\\.)*")(?:\/utf8)?\s*|(\d{1,3}(?:\s*,\s*\d{1,3})*)\s*)?>>\s*(,|$)\s*/y;
    const lines = [];
    const utf8 = new TextDecoder('utf-8', {fatal: true});
    try {
      while (item.lastIndex < source.length) {
        const part = item.exec(source);
        if (!part) return raw;
        const [, quoted, numbers, comma] = part;
        if (numbers) {
          const bytes = numbers.split(',').map(Number);
          if (bytes.some(n => n > 255)) return raw;
          lines.push(utf8.decode(Uint8Array.from(bytes)));
        } else {
          lines.push(quoted ? JSON.parse(quoted) : '');
        }
        if (!comma) return lines.join('\n');
        if (!list) return raw;
      }
    } catch { /* Preserve malformed strings and invalid UTF-8 as written. */ }
    return raw;
  }
  const tags = value => [...new Set(value.split(/[,\s]+/).filter(Boolean))];
  function parseReport(raw) {
    const report = {title: '', description: '', tags: [], groups: [], summary: ''};
    let group, lastStep;
    function begin(title, line, tagText) {
      group = {title, line, tags: tags(tagText), events: []};
      report.groups.push(group);
      lastStep = null;
    }
    function output(label, text) {
      if (!group) begin('', '', '');
      const prev = group.events.at(-1);
      if (prev?.label === label) prev.text += (label === 'Output' ? '\n' : '') + text;
      else group.events.push({label, text});
    }
    const start = /<(tr|code|h2)\b([^>]*)>/gi;
    let match;
    while ((match = start.exec(raw))) {
      const kind = match[1].toLowerCase(), attrs = match[2];
      if (kind === 'h2') {
        report.summary = decode(raw.slice(match.index).replace(/<h2>Summary<\/h2>/i, '')
          .replace(/<br\s*\/?>/gi, '\n')).trim();
        break;
      }
      const close = `</${kind}>`;
      const end = raw.indexOf(close, start.lastIndex);
      if (end < 0) break;
      const content = raw.slice(start.lastIndex, end);
      start.lastIndex = end + close.length;
      if (kind === 'code') {
        output(attrs.includes('stderr') ? 'stderr' : 'stdout', decode(content));
        continue;
      }
      const cells = Array.from(content.matchAll(/<td\b[^>]*>([\s\S]*?)<\/td>/gi), m => m[1]);
      const v2 = /data-report=["']2["']/.test(attrs);
      if (attrs.includes('failure')) {
        const reason = decode(content.match(/<pre\b[^>]*>([\s\S]*?)<\/pre>/i)?.[1] ?? cells[0] ?? '');
        if (lastStep?.status === 'failed') lastStep.reason = reason;
        else {
          if (!group) begin('', '', '');
          group.events.push({keyword: 'Error', text: reason, status: 'failed'});
        }
      } else if (cells.length === 1) {
        const text = v2 ? cells[0] : cells[0].replace(/<\/?p>|<br\s*\/?>/gi, '\n').replace(/\n+/g, '\n').trim();
        output('Output', decode(text));
      } else if (cells.length >= 4) {
        const [key, body, data, pos, result = ''] = cells.map(decode);
        const keyword = key.trim();
        const line = /^\d+$/.test(pos.trim()) ? pos.trim() : '';
        if (keyword === 'Feature' || keyword === 'Scenario') {
          const list = v2 ? data : legacy(data.replace(/^tags:\s*/i, ''));
          if (keyword === 'Feature') {
            report.title = body.trim();
            report.tags = tags(list);
            report.description = v2 ? result : legacyDescription(result);
            group = lastStep = null;
          } else begin(body.trim(), line, list);
        } else {
          if (!group) begin('', '', '');
          if (keyword === 'Status' && cells.length === 4) {
            lastStep = {keyword: 'Error', text: legacy(pos.replace(/^Message:\s*/, '')),
              line: data.match(/\d+/)?.[0], status: 'failed'};
          } else {
            lastStep = {keyword, line, text: v2 ? body : legacy(body), args: v2 ? data : legacy(data),
              status: statusOf(result), result: result.trim()};
          }
          group.events.push(lastStep);
        }
      }
    }
    return report;
  }

  const report = file ? parseReport(byId('source').querySelector('pre').textContent) : null;
  const steps = report?.groups.flatMap(g => g.events.filter(e => e.status)) || [];
  const counts = Object.fromEntries(Object.keys(labels).map(k => [k, steps.filter(s => s.status === k).length]));
  const localStatus = combined(steps.map(s => s.status));
  let manifest = null;
  const shorten = s => s.length > 22 ? s.slice(0, 10) + '…' + s.slice(-7) : s;
  const message = el('div', 'toast');
  message.setAttribute('role', 'status');
  document.body.append(message);
  let toastTimer;
  async function copy(text) {
    try {
      await navigator.clipboard.writeText(text);
      message.textContent = 'Copied to clipboard';
      clearTimeout(toastTimer);
      toastTimer = setTimeout(() => { message.textContent = ''; }, 2200);
    } catch {
      const field = el('textarea');
      field.readOnly = true;
      field.value = text;
      field.setAttribute('aria-label', 'Text to copy');
      dialog('Copy manually', field);
      field.select();
    }
  }
  function dialog(title, body) {
    const d = el('dialog');
    const top = el('div', 'dialog-top');
    top.append(el('h2', '', title), button('Close', 'x', () => d.close(), 'icon-only'));
    d.setAttribute('aria-label', title);
    d.append(top, body);
    d.addEventListener('close', () => d.remove(), {once: true});
    d.addEventListener('click', e => { if (e.target === d) d.close(); });
    document.body.append(d);
    d.showModal();
  }
  function details() {
    const body = el('div', 'info');
    const m = manifest || {};
    const facts = [
      ['Report CID', cid], ['File', file], ['Run ID', m.run_id], ['Run status', m.status],
      ['Result', m.result],
      ['Started', isoTime(m.start_time_hires)], ['Finished', isoTime(m.end_time_hires || m.completed_at)],
      ['Duration', duration(m.execution_time_hires)], ['Version', m.release?.version],
      ['Commit', m.release?.git_sha], ['Erlang/OTP', m.release?.otp_release],
      ['Node', m.node_public_key], ['Run account', m.public_key]
    ];
    for (const [key, val] of facts) {
      if (!val || !['number', 'string'].includes(typeof val)) continue;
      const row = el('div', 'fact');
      row.append(el('span', '', key), el('code', '', val),
        button('Copy ' + key, 'copy', () => copy(String(val)), 'icon-only'));
      body.append(row);
    }
    if (report?.summary) body.append(el('pre', '', report.summary));
    if (manifest) body.append(button('View run.meta', 'code', () =>
      dialog('run.meta', el('pre', '', JSON.stringify(manifest, null, 2)))));
    else body.append(el('p', 'muted', 'No run metadata is available.' + (file ? ' Results are local to this file.' : '')));
    dialog('Run details', body);
  }
  function save(data, ext, mime) {
    const url = URL.createObjectURL(new Blob([data], {type: mime}));
    const a = link('', url);
    a.download = 'damagebdd-' + file.replace(/\.html$/, '') + ext;
    a.click();
    setTimeout(() => URL.revokeObjectURL(url), 30000);
  }
  function copySummary() {
    const lines = [
      document.querySelector('h1').textContent + ' — ' + byId('outcome').textContent,
      file + ' · ' + Object.entries(counts).filter(([, n]) => n)
        .map(([state, n]) => n + ' ' + labels[state].toLowerCase()).join(' · ')
    ];
    for (const group of report.groups) {
      const failed = group.events.filter(event => event.status === 'failed');
      if (!failed.length) continue;
      lines.push('', group.title || 'Reported steps');
      for (const step of failed) {
        const line = step.line ? 'L' + step.line + ' ' : '';
        lines.push(line + step.keyword + ' ' + step.text);
        if (step.reason) lines.push(step.reason);
      }
    }
    lines.push('', location.href);
    copy(lines.join('\n'));
  }
  function actions() {
    const bar = byId('actions');
    const root = document.documentElement;
    function theme(name) {
      root.dataset.theme = name;
      const dark = name === 'dark';
      const label = dark ? 'Switch to light mode' : 'Switch to dark mode';
      toggle.title = label;
      toggle.setAttribute('aria-label', label);
      toggle.replaceChildren(icon(dark ? 'sun' : 'moon'));
    }
    const toggle = button('Toggle theme', null, () => {
      theme(root.dataset.theme === 'dark' ? 'light' : 'dark');
      try { localStorage.setItem('damage.report.theme', root.dataset.theme); } catch { /* optional */ }
    }, 'icon-only');
    toggle.id = 'theme';
    let stored;
    try { stored = localStorage.getItem('damage.report.theme'); } catch { /* storage disabled */ }
    theme(stored || (matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'));
    bar.append(toggle, button('Copy link', 'link', () => copy(location.href), 'border share'));
    if (!report) return;
    const menu = el('details', 'export');
    const trigger = el('summary', 'primary');
    trigger.append(icon('download'), el('span', '', 'Export'), icon('down'));
    const items = el('div', 'options');
    items.append(
      button('Copy summary', 'copy', copySummary),
      button('Report JSON', 'code', () => save(JSON.stringify({cid, file, manifest, ...report}, null, 2),
        '.json', 'application/json')),
      button('Report source', 'doc', () => save(byId('source').querySelector('pre').textContent,
        '.html.txt', 'text/plain')),
      button('Print / PDF', 'print', () => window.print())
    );
    menu.append(trigger, items);
    bar.append(menu);
    items.addEventListener('click', () => { menu.open = false; });
    document.addEventListener('click', e => { if (!menu.contains(e.target)) menu.open = false; });
    document.addEventListener('keydown', e => {
      if (e.key === 'Escape' && menu.open) { menu.open = false; trigger.focus(); }
    });
  }

  function isoTime(seconds) {
    if (!(Number(seconds) > 0)) return '';
    const d = new Date(Number(seconds) * 1000);
    return Number.isFinite(d.getTime()) ? d.toISOString() : '';
  }
  function duration(s) {
    if (typeof s !== 'number' || !Number.isFinite(s) || s < 0) return '';
    if (s < 1) return Math.round(s * 1000) + ' ms';
    if (s < 60) return +s.toFixed(2) + ' s';
    return Math.floor(s / 60) + ' min ' + Math.floor(s % 60) + ' s';
  }
  function renderDescription(text) {
    const p = byId('description');
    if (!p.hidden) return; // Keep the user's choice when metadata arrives.
    p.hidden = false;
    p.textContent = text;
    const firstBreak = text.indexOf('\n');
    if (firstBreak <= 0 || text.split('\n', 4).length < 4) return;
    const rest = el('span', '', text.slice(firstBreak));
    rest.id = 'description-rest';
    rest.hidden = true;
    p.replaceChildren(text.slice(0, firstBreak), rest);
    p.classList.add('expandable');
    const toggle = button('Show full description', 'down', () => {
      rest.hidden = !rest.hidden;
      toggle.setAttribute('aria-expanded', String(!rest.hidden));
      toggle.querySelector('span').textContent = rest.hidden ? 'Show full description' : 'Show less';
    }, 'description-toggle');
    toggle.setAttribute('aria-controls', rest.id);
    toggle.setAttribute('aria-expanded', 'false');
    p.after(toggle);
  }
  function identity() {
    const m = manifest || {};
    const heading = document.querySelector('h1');
    heading.textContent = report?.title || (typeof m.feature_title === 'string' && m.feature_title) ||
      (file ? 'Run report' : 'Run artifacts');
    document.title = heading.textContent + ' · ' + (file || 'Run artifacts') + ' · DamageBDD';
    const type = byId('type');
    type.replaceChildren(icon(file ? 'feature' : 'folder'),
      el('strong', '', file ? (report.title || m.feature_title ? 'Feature' : 'Report') : 'Artifacts'));
    const tagList = report?.tags.length ? report.tags : (Array.isArray(m.tags) ? m.tags : []);
    for (const tag of tagList) if (typeof tag === 'string') type.append(el('span', 'tag', tag));
    if (report?.description) renderDescription(report.description);
    const status = manifestStatus(m);
    // A dry run can complete successfully without executing a single step.
    const overall = localStatus === 'dry' && status === 'passed' ? 'dry' :
      status === 'unknown' ? localStatus : status;
    const badge = byId('outcome');
    badge.hidden = !report && overall === 'unknown';
    badge.dataset.runStatus = overall;
    badge.className = 'badge ' + overall;
    const text = status === 'unknown' && ['passed', 'failed'].includes(overall)
      ? 'File ' + overall : labels[overall];
    badge.replaceChildren(icon(symbols[overall]), el('span', '', text));
    const facts = byId('meta');
    facts.replaceChildren();
    const timestamp = isoTime(m.start_time_hires) || isoTime(m.completed_at);
    if (timestamp) {
      const date = el('time');
      date.dateTime = timestamp;
      date.title = (m.start_time_hires ? 'Started ' : 'Completed ') + timestamp;
      date.append(icon('date'), new Date(timestamp).toLocaleString('en-GB',
        {day: 'numeric', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit'}));
      facts.append(date);
    }
    const elapsed = duration(m.execution_time_hires);
    if (elapsed) {
      const timer = el('span');
      timer.title = 'Run duration';
      timer.append(icon('time'), elapsed);
      facts.append(timer);
    }
    const run = typeof m.run_id === 'string' && m.run_id;
    const id = run || cid;
    const ref = button((run ? 'Run ' : 'CID ') + shorten(id), 'hash', () => copy(id), 'ref');
    ref.title = 'Copy ' + (run ? 'run ID' : 'report CID') + ' · ' + id;
    ref.append(icon('copy'));
    facts.append(ref, button('Run details', 'info', details, 'more'));
    byId('notice')?.remove();
    if (report && ((status === 'failed' && !counts.failed) ||
        (overall === 'passed' && localStatus !== 'passed'))) {
      const note = el('div', 'notice');
      note.id = 'notice';
      note.append(status === 'failed' ? 'The run failed. This file has no failed steps. ' :
        'The run is marked as passed. This file has a different result. ',
        link('View all artifacts', base));
      byId('identity').after(note);
    }
  }

  // The pass rate and its ring exclude previews. All records remain visible.
  function metrics() {
    const card = byId('summary');
    if (!steps.length) return;
    const rated = steps.length - counts.dry;
    const ring = svgNode('svg', {viewBox: '0 0 48 48', class: 'ring', 'aria-hidden': 'true'});
    let offset = 0;
    for (const [state, count] of Object.entries(counts)) {
      if (!count || (rated && state === 'dry')) continue;
      const part = count / (rated || steps.length) * 100;
      ring.append(svgNode('circle', {cx: 24, cy: 24, r: 20, pathLength: 100, class: state,
        'stroke-dasharray': `${part} 100`, 'stroke-dashoffset': -offset}));
      offset += part;
    }
    const percent = rated ? counts.passed * 100 / rated : 0;
    const pct = percent > 99.9 && percent < 100 ? '>99.9' : percent > 0 && percent < 0.1 ? '<0.1' :
      +percent.toFixed(1);
    function metric(value, label, symbol, cls) {
      const block = el('div', 'metric ' + cls);
      const caption = el('span');
      if (symbol) caption.append(icon(symbol));
      caption.append(label);
      block.append(el('strong', '', value), caption);
      card.append(block);
      return block;
    }
    const caption = counts.dry && rated ? `${counts.passed} of ${rated} passed` : 'Step pass rate';
    const rate = metric(counts.passed + counts.failed ? pct + '%' : '—', caption, null, 'rate');
    rate.prepend(ring);
    rate.title = rated ? `${counts.passed} of ${rated} steps passed in ${file}` +
      (counts.dry ? ' (dry runs excluded)' : '') : 'Dry run only';
    metric(report.groups.filter(g => g.title).length, 'Scenarios', 'stack', '');
    metric(steps.length, 'Total steps', 'list', '');
    for (const key of Object.keys(labels)) {
      if (counts[key] || key === 'passed' || key === 'failed' || key === 'skipped') {
        metric(counts[key], labels[key], symbols[key], key);
      }
    }
  }
  function outputBlock(label, text, opened = false) {
    const box = el('details', opened ? 'output failure' : 'output');
    const head = el('summary');
    head.append(icon('right'), label);
    const code = el('div', 'snippet');
    code.append(el('pre', '', text), button('Copy ' + label, 'copy', () => copy(text), 'icon-only'));
    box.append(head, code);
    box.open = opened;
    return box;
  }
  function statement(text) {
    const body = el('span', 'statement');
    // Highlight only the literal values. Preserve the original step for copy.
    const pattern = /https?:\/\/[^\s"<>]+|"(?:[^"\\]|\\.)*"|\b(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS|TRACE|[1-5]\d{2})\b|(?<=\s)\/\S*/g;
    let index = 0;
    for (const item of text.matchAll(pattern)) {
      body.append(text.slice(index, item.index), el('code', '', item[0]));
      index = item.index + item[0].length;
    }
    body.append(text.slice(index));
    return body;
  }
  function stepRow(step, id) {
    const row = el('div', 'step');
    row.id = id;
    row.tabIndex = -1;
    row.dataset.status = step.status;
    const key = el('span', 'keyword', step.keyword);
    key.dataset.key = step.keyword.toLowerCase();
    const body = el('div', 'body');
    body.append(key, statement(step.text));
    const actions = el('div', 'tools');
    if (step.line) {
      const line = link('L' + step.line, '#' + id, 'line');
      line.title = 'Permalink to line ' + step.line;
      actions.append(line);
    }
    const gherkin = step.keyword + ' ' + step.text + (step.args ? '\n' + step.args : '');
    actions.append(button('Copy step' + (step.line ? ' at line ' + step.line : ''),
      'copy', () => copy(gherkin), 'icon-only'));
    row.append(mark(step.status), body, actions);
    if (step.args) body.append(outputBlock('Arguments', step.args));
    const reason = step.reason || (step.result === 'notfound' ? 'No matching step definition was found.' :
      step.result === 'invalid_context' ? 'The step returned an invalid context.' : '');
    if (reason) body.append(outputBlock('Failure', reason, true));
    if (step.status === 'unknown' && step.result) body.append(el('code', 'other', step.result));
    return row;
  }

  function scenario(group, i) {
    const box = el('details', 'scenario');
    const items = group.events.filter(x => x.status);
    const state = combined(items.map(x => x.status));
    box.open = counts.failed ? state === 'failed' : report.groups.length <= 8 || i === 0;
    const head = el('summary');
    const title = el('div', 'scenario-name');
    title.append(el('strong', '', group.title || (items.length ? 'Reported steps' : 'Run output')));
    for (const t of group.tags) title.append(el('span', 'tag', t));
    const stats = el('div', 'scenario-stats');
    if (state === 'dry') stats.append(el('span', '', labels.dry));
    if (items.length) stats.append(el('span', '', items.length + (items.length === 1 ? ' step' : ' steps')));
    if (group.line) stats.append(el('span', 'line', 'L' + group.line));
    head.append(icon('right'), mark(state), title, stats);
    box.append(head);
    const events = el('div', 'events');
    group.events.forEach((event, j) => events.append(event.status ?
      stepRow(event, `step-${i + 1}-${j + 1}`) : outputBlock(event.label, event.text)));
    if (!group.events.length) events.append(el('p', 'empty', 'No steps recorded for this scenario.'));
    box.append(events);
    return {box, state, search: [group.title, ...group.tags, ...group.events.flatMap(e =>
      [e.keyword, e.text, e.args, e.result, e.reason, e.line && 'L' + e.line])].join(' ').toLowerCase()};
  }

  function results() {
    const host = byId('results');
    const back = link("Run artifacts", base, "mobile-back");
    back.prepend(icon("arrow"));
    byId("identity").before(back);
    const rows = report.groups.map(scenario);
    if (!rows.length) {
      const empty = el('p', 'empty', 'No scenarios or steps were found in this file. ');
      empty.append(link('Browse run artifacts', base));
      host.append(empty);
      return;
    }
    const toolbar = el('div', 'toolbar');
    const heading = el('h2', '', report.groups.some(g => g.title) ? 'Scenarios' : 'Execution');
    const filters = el('div', 'filters');
    filters.setAttribute('role', 'group');
    filters.setAttribute('aria-label', 'Filter scenarios by status');
    let selected = 'all';
    for (const key of ['all', ...Object.keys(labels)]) {
      if (key !== 'all' && !rows.some(r => r.state === key)) continue;
      const option = button(labels[key] || 'All', null, () => { selected = key; apply(true); });
      option.dataset.filter = key;
      filters.append(option);
    }
    const searchBox = el('label', 'search');
    const search = el('input');
    search.id = 'search';
    search.type = 'search';
    search.placeholder = 'Search scenarios or steps';
    search.setAttribute('aria-label', 'Search scenarios, steps and output');
    searchBox.append(icon('search'), search, el('kbd', '', '/'));
    const collapse = button('Collapse all', 'collapse', () => {
      const open = !rows.some(r => !r.box.hidden && r.box.open);
      for (const {box} of rows) if (!box.hidden) box.open = open;
    }, 'border');
    function expansion() {
      const open = rows.some(r => !r.box.hidden && r.box.open);
      collapse.replaceChildren(icon(open ? 'collapse' : 'expand'), el('span', '', open ? 'Collapse all' : 'Expand all'));
    }
    toolbar.append(heading);
    if (counts.failed) {
      const jump = button('First failure', 'jump', () => {
        const first = host.querySelector('.step[data-status="failed"]');
        if (location.hash === '#' + first.id) reveal();
        else location.hash = first.id;
      }, 'jump');
      jump.id = 'jump';
      toolbar.append(jump);
    }
    toolbar.append(searchBox, collapse);
    if (filters.children.length > 2) toolbar.append(filters);
    const empty = el('div', 'empty', 'No matching scenarios. ');
    empty.append(button('Clear filters', null, () => { reset(); search.focus(); }));
    const live = el('span', 'sr');
    live.setAttribute('role', 'status');
    host.append(toolbar, live, empty);
    for (const {box} of rows) {
      box.addEventListener('toggle', scheduleExpansion);
      host.append(box);
    }
    let frame;
    function scheduleExpansion() {
      if (!frame) frame = requestAnimationFrame(() => { frame = null; expansion(); });
    }
    function apply(expand = false) {
      const q = search.value.trim().toLowerCase();
      let count = 0;
      for (const r of rows) {
        r.box.hidden = (selected !== 'all' && selected !== r.state) || !r.search.includes(q);
        if (!r.box.hidden) {
          count++;
          if (expand) r.box.open = true;
          if (q) {
            for (const detail of r.box.querySelectorAll('.output')) {
              if (detail.textContent.toLowerCase().includes(q)) detail.open = true;
            }
          }
        }
      }
      for (const b of filters.children) b.setAttribute('aria-pressed', b.dataset.filter === selected);
      empty.hidden = count !== 0;
      collapse.disabled = !count;
      live.textContent = `${count} of ${rows.length} shown`;
      expansion();
    }
    function reset() { selected = 'all'; search.value = ''; apply(); }
    function reveal() {
      if (!/^#step-\d+-\d+$/.test(location.hash)) return;
      const step = byId(location.hash.slice(1));
      if (!step) return;
      reset();
      step.closest('.scenario').open = true;
      const failure = step.querySelector('.failure');
      if (failure) failure.open = true;
      step.focus({preventScroll: true});
      step.scrollIntoView({block: 'center'});
    }
    search.addEventListener('input', () => apply(true));
    document.addEventListener('keydown', e => {
      if (e.key === '/' && !e.altKey && !e.metaKey && !e.ctrlKey && e.target !== search &&
          !document.querySelector('dialog[open]')) {
        e.preventDefault();
        search.focus();
      }
    });
    window.addEventListener('hashchange', reveal);
    apply();
    reveal();
    let restore;
    window.addEventListener('beforeprint', () => {
      const closed = [...host.querySelectorAll('details:not([open])')];
      const hidden = [...host.querySelectorAll('.scenario[hidden]')];
      closed.forEach(d => { d.open = true; });
      hidden.forEach(d => { d.hidden = false; });
      restore = () => {
        closed.forEach(d => { d.open = false; });
        hidden.forEach(d => { d.hidden = true; });
      };
    });
    window.addEventListener('afterprint', () => restore?.());
  }

  function artifacts() {
    const files = byId('files');
    const entries = [...files.querySelectorAll('li > a')];
    const heading = el('div', 'toolbar');
    const title = el('h2', '', 'Files');
    title.append(el('span', 'number', entries.length));
    heading.append(title);
    files.before(heading);
    if (!entries.length) files.after(el('p', 'empty', 'No report files were published for this run.'));
    const isReport = a => a.textContent.endsWith('.html');
    entries.sort((a, b) => Number(isReport(b)) - Number(isReport(a)));
    for (const a of entries) {
      const item = a.parentElement;
      const name = a.textContent;
      const html = isReport(a);
      const color = name.endsWith('.color.txt');
      const type = html ? 'Interactive report' : color ? 'Terminal output' :
        name.endsWith('.txt') ? 'Plain text' : 'File';
      const symbol = el('span', 'file-icon');
      symbol.append(icon(html ? 'code' : color ? 'terminal' : 'doc'));
      const text = el('div', 'file-text');
      text.append(el('strong', '', type), el('code', '', name));
      const action = el('span', 'open', html ? 'View report' : 'Open');
      action.append(icon('arrow'));
      a.replaceChildren(symbol, text, action);
      item.classList.toggle('html', html);
      item.append(button('Copy link to ' + name, 'link', () => copy(a.href), 'icon-only'));
      files.append(item);
    }
  }

  actions();
  identity();
  if (report) {
    metrics();
    results();
    byId('source').open = false;
  } else artifacts();

  // Optional metadata is at the CID root, outside the per-worker files.
  // A missing manifest must never block a report or promote a partial file.
  async function loadManifest() {
    try {
      const res = await fetch(base + 'run.meta', {credentials: 'omit',
        headers: {Accept: 'application/json'}, signal: AbortSignal.timeout(8000)});
      if (!res.ok) return;
      const data = await res.json();
      if (data && typeof data === 'object' && !Array.isArray(data)) {
        manifest = data;
        identity();
      }
    } catch { /* Older CIDs and offline reports still have the file itself. */ }
  }
  loadManifest();
})();
