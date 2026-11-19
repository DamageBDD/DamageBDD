/* Lazy-mounted authenticated service panels in the existing dashboard shell.
 * No credentials, auth tokens, order mutation or money transfer passes this bridge.
 */
const containers = new Map([
  ['my-exchange-tab', '/dashboard/account/exchanges?embedded=1'],
  ['node-treasury-tab', '/dashboard/node/allocation?embedded=1'],
]);
const initialized = new WeakSet();
function mount(panel) {
  const source = containers.get(panel?.id);
  if (!source) return;
  const frame = panel.querySelector('iframe.dashboard-service-frame');
  if (!frame || initialized.has(frame)) return;
  initialized.add(frame);
  // Keep a strict local allowlist; never accept a URL from query parameters.
  const target = new URL(source, window.location.origin);
  if (target.origin !== window.location.origin) return;
  frame.addEventListener('load', () => {
    try {
      const doc = frame.contentDocument;
      if (!doc || doc.location.origin !== window.location.origin) return;
      const main = doc.querySelector('main');
      if (!main) return;
      const resize = () => {
        if (!frame.isConnected) return;
        const next = Math.max(600, Math.ceil(main.getBoundingClientRect().height) + 36);
        if (Math.abs(frame.getBoundingClientRect().height - next) > 2) frame.style.height = `${next}px`;
      };
      resize();
      if (typeof ResizeObserver === 'function') new ResizeObserver(resize).observe(main);
    } catch { /* The iframe retains its own access-control and failure UI. */ }
  });
  frame.src = target.pathname + target.search;
}
export function initExchangePanels() {
  document.addEventListener('damage:panelchange', event => mount(event.detail?.panel));
  // The existing navigation initializes independently and may have run first.
  for (const id of containers.keys()) {
    const panel = document.getElementById(id);
    if (panel && !panel.hidden) mount(panel);
  }
}
if (typeof document !== 'undefined') {
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', initExchangePanels, {once:true});
  else initExchangePanels();
}
