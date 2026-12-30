() => {
  const bridge = webkit.messageHandlers.darkPages;
  const loading = () => globalThis.DarkReader?.isEnabled() && document.querySelector('.darkreader--fallback')?.textContent;
  globalThis.__xenonThemeReady = () => {
    if (!loading()) return;
    return new Promise(resolve => {
      const observer = new MutationObserver(() => { if (!loading()) finish(); });
      function finish() {
        observer.disconnect();
        removeEventListener('pagehide', finish);
        resolve();
      }
      observer.observe(document.head ?? document.documentElement, {childList: true, subtree: true});
      addEventListener('pagehide', finish, {once: true});
    });
  };
  // A page-cache restore reuses the original script and its theme, including one-off toggles.
  if (window !== top) {
    const id = crypto.getRandomValues(new Uint32Array(4)).join('-');
    globalThis.__xenonDarkFrame = id;
    // Register before loading subresources so a toggle during load reaches this frame.
    const register = async () => {
      const active = await bridge.postMessage({id, active: true});
      __xenonSetDark(active);
    };
    register();
    addEventListener('pageshow', event => { if (event.persisted) register(); });
    addEventListener('pagehide', () => bridge.postMessage({id, active: false}));
  } else {
    // Dark Reader empties its loading placeholder for good once the parsed page is themed. The tab
    // keeps the dark page it left on screen until then. Watching ends when the document is ready.
    const reportThemed = () => {
      if (document.readyState === 'loading') return;
      if (loading()) return;
      // A check still waiting can turn Dark Reader on, which then has its own styles to load.
      __xenonSetDark.settle();
      if (loading()) return;
      themed.disconnect();
      document.removeEventListener('readystatechange', reportThemed);
      // A page using its own dark scheme is already ready without a fallback.
      if (__xenonSetDark.requested) bridge.postMessage('themed');
    };
    if (document.readyState !== 'loading') return;
    const themed = new MutationObserver(reportThemed);
    themed.observe(document, {childList: true, subtree: true, characterData: true});
    document.addEventListener('readystatechange', reportThemed);
  }
}
