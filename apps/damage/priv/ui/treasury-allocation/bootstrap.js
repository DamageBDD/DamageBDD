// Classic, same-origin startup guard. Kept outside the module graph so that
// missing/denied module assets do not leave an indefinite "Loading" screen.
// This file performs no API requests and cannot authorize a transaction.
(() => {
  'use strict';
  const moduleURL = new URL('./app.js', document.currentScript.src).href;
  const root = document.documentElement;
  let failed = false;
  let timer;
  function showFailure(code) {
    if (failed) return;
    failed = true;
    clearTimeout(timer);
    root.dataset.treasuryBoot = 'failed';
    const set = (id, message) => { const el = document.getElementById(id); if (el) el.textContent = message; };
    const notice = document.getElementById('notice');
    set('notice', 'Treasury UI failed to start (' + code + '). Check app.js and model.js in the browser Network tab, then reload. No allocation action is available.');
    if (notice) notice.dataset.tone = 'error';
    for (const name of ['maker', 'refill', 'deposit', 'monitor']) {
      set(name + '-state', 'UI unavailable');
      set(name + '-meta', 'Worker state not observed by this page');
    }
    set('balance-health', 'UI unavailable');
    set('balance-updated', 'No wallet observation received — not a zero balance.');
    set('diagnostics', JSON.stringify({stage: 'bootstrap', error: code, funds_action: 'none'}, null, 2));
    document.querySelectorAll('button, fieldset, input, select').forEach(el => { el.disabled = true; });
  }
  root.dataset.treasuryBoot = 'loading';
  window.addEventListener('treasury:ready', () => {
    clearTimeout(timer);
    if (!failed) root.dataset.treasuryBoot = 'ready';
  }, {once: true});
  // The module-ready event fires before status/balance I/O. A module that
  // arrives after this deadline must NOT attach allocation event handlers.
  timer = setTimeout(() => showFailure('module_start_timeout'), 20000);
  import(moduleURL).then(() => {
    if (root.dataset.treasuryBoot === 'loading') showFailure('startup_not_signalled');
  }).catch(() => showFailure('module_load_failed'));
})();
