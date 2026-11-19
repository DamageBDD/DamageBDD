/* Layout hint only. Authentication and money-moving actions remain server-gated. */
(() => {
  const url = new URL(window.location.href);
  if (url.searchParams.get('embedded') !== '1' || window.parent === window) return;
  document.documentElement.classList.add('dashboard-embedded');
})();
