address => {
  const seen = new Set();
  let opaque = false;
  function loaded(sheet) {
    if (!sheet || seen.has(sheet)) return false;
    seen.add(sheet);
    if (sheet.href === address) return true;
    try {
      for (const rule of sheet.cssRules) {
        if (rule instanceof CSSImportRule && loaded(rule.styleSheet)) return true;
        if (rule instanceof CSSStyleRule) break;
      }
    } catch (error) {
      if (error.name === 'SecurityError') opaque = true;
    }
    return false;
  }
  if ([...document.styleSheets].some(loaded)) return true;
  if (!opaque || !document.head || new URL(address).origin === location.origin) return false;
  return new Promise(resolve => {
    const link = document.createElement('link');
    link.rel = 'preload';
    link.as = 'style';
    link.crossOrigin = 'anonymous';
    link.referrerPolicy = 'no-referrer';
    link.href = address;
    const pending = globalThis.__xenonPreloads ??= new Set();
    const changed = new MutationObserver(() => finish(false));
    function finish(allowed) {
      if (!pending.delete(cancel)) return;
      changed.disconnect();
      removeEventListener('pagehide', cancel);
      link.onload = link.onerror = null;
      link.removeAttribute('href');
      link.remove();
      resolve(allowed);
    }
    const cancel = () => finish(false);
    pending.add(cancel);
    link.onload = event => finish(event.isTrusted && link.href === address);
    link.onerror = cancel;
    addEventListener('pagehide', cancel, {once: true});
    changed.observe(link, {attributes: true});
    document.head.append(link);
  });
}
