() => {
  if (window === top) return;
  // Track the document, not the navigation that happened to create it. A removed
  // embed gives its slot back and a cached one registers again on restore.
  const bridge = webkit.messageHandlers.darkPages;
  const id = crypto.getRandomValues(new Uint32Array(4)).join('-');
  globalThis.__xenonDarkFrame = id;
  const register = async () => {
    const setDark = globalThis.__xenonSetDark;
    const active = await bridge.postMessage({id, active: true, unthemed: !setDark});
    setDark?.(active);
  };
  register();
  addEventListener('pageshow', event => { if (event.persisted) register(); });
  addEventListener('pagehide', () => bridge.postMessage({id, active: false}));
}
