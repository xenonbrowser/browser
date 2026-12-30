() => {
  if (window !== top || document.readyState !== 'loading') return;
  const bridge = webkit.messageHandlers.darkPages;
  // Dark Reader empties its loading placeholder for good once the parsed page is themed. The tab
  // keeps the dark page it left on screen until then. Watching ends when the document is ready.
  const reportThemed = () => {
    if (document.readyState === 'loading') return;
    const loading = () => globalThis.DarkReader?.isEnabled() && document.querySelector('.darkreader--fallback')?.textContent;
    if (loading()) return;
    // A check still waiting can turn Dark Reader on, which then has its own styles to load.
    __xenonSetDark.settle();
    if (loading()) return;
    themed.disconnect();
    document.removeEventListener('readystatechange', reportThemed);
    // A page using its own dark scheme is already ready without a fallback.
    if (__xenonSetDark.requested) bridge.postMessage('themed');
  };
  const themed = new MutationObserver(reportThemed);
  themed.observe(document, {childList: true, subtree: true, characterData: true});
  document.addEventListener('readystatechange', reportThemed);
}
