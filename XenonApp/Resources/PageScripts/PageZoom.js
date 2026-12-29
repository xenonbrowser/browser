// Rewrites `<meta name=viewport>` for the zoom and keeps it rewritten as the page loads or changes it.
zoom => {
  if (zoom === 1) return globalThis.xenonZoom?.reset();
  const state = globalThis.xenonZoom ??= { pages: new Map() };
  state.zoom = zoom;
  const scaled = content => {
    const pairs = new Map(content.split(/[,;]/).map(pair => pair.split('=').map(part => part.trim().toLowerCase())));
    const times = (key, by) => pairs.has(key) && pairs.set(key, parseFloat(pairs.get(key)) * by);
    const width = pairs.get('width') ?? (pairs.has('initial-scale') ? 'device-width' : '980');
    if (width === 'device-width') {
      // With no width, WebKit lays the page out at the device's width over the initial scale.
      pairs.delete('width');
      pairs.set('initial-scale', (parseFloat(pairs.get('initial-scale')) || 1) * state.zoom);
    } else {
      pairs.set('width', width);
      times('width', 1 / state.zoom);
      times('initial-scale', state.zoom);
    }
    times('minimum-scale', state.zoom);
    times('maximum-scale', state.zoom);
    return [...pairs].filter(pair => pair[0]).map(pair => pair.join('=')).join(', ');
  };
  const apply = () => {
    const metas = [...document.querySelectorAll('meta[name=viewport]')];
    // ponytail: a page with no viewport of its own is zoomed once it has loaded, so it lays out twice.
    if (!metas.length && document.head && document.readyState !== 'loading') {
      state.created = document.head.appendChild(Object.assign(document.createElement('meta'), { name: 'viewport' }));
      metas.push(state.created);
    }
    for (const meta of metas) {
      const page = state.pages.get(meta);
      // Anything but what was written here last is the page's own.
      const own = page && meta.content === page.written ? page.own : meta.getAttribute('content');
      const written = scaled(own ?? '');
      state.pages.set(meta, { own, written });
      if (meta.content !== written) meta.content = written;
    }
  };
  apply();
  if (state.observer) return;
  state.observer = new MutationObserver(apply);
  const watch = node => {
    state.observer.disconnect();
    state.observer.observe(node, { subtree: true, childList: true, attributeFilter: ['content'] });
  };
  const ready = () => { apply(); watch(document.head ?? document); };
  // Cached documents can return at a different site or tab zoom. Leave the original
  // viewport in the cache so a return at 100% needs no script either.
  state.reset = () => {
    state.observer.disconnect();
    removeEventListener('DOMContentLoaded', ready);
    removeEventListener('pagehide', state.reset);
    for (const [meta, {own, written}] of state.pages) {
      if (meta.content !== written) continue;
      if (own !== null) meta.content = own;
      else if (meta === state.created) meta.remove();
      else meta.removeAttribute('content');
    }
    delete globalThis.xenonZoom;
  };
  addEventListener('pagehide', state.reset, {once: true});
  // The head is all that is watched once the page has one for good.
  if (document.readyState !== 'loading') return watch(document.head ?? document);
  watch(document);
  addEventListener('DOMContentLoaded', ready, { once: true });
}
