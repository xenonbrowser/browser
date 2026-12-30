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
  // Both waits belong to this document and can be cancelled by the same
  // navigation, preference or policy change.
  function waitForSheet(observe) {
    return new Promise(resolve => {
      const pending = globalThis.__xenonPreloads ??= new Set();
      const cancel = () => finish(false);
      function finish(allowed) {
        if (!pending.delete(cancel)) return;
        removeEventListener('pagehide', cancel);
        stop();
        resolve(allowed);
      }
      const stop = observe(finish, cancel);
      pending.add(cancel);
      addEventListener('pagehide', cancel, {once: true});
    });
  }
  // During parsing WebKit can expose link.sheet before listing it on the
  // document. The link alone never grants a read. Check the same sheet again.
  if (document.readyState === 'loading') {
    const link = [...document.querySelectorAll('link[rel~="stylesheet" i]')].find(node => node.href === address && node.sheet);
    if (link) {
      const sheet = link.sheet;
      return waitForSheet((finish, cancel) => {
        function check() {
          if (!link.isConnected || link.sheet !== sheet || link.href !== address) return cancel();
          const listed = sheet.href === address && [...document.styleSheets].includes(sheet);
          if (listed || document.readyState === 'complete') finish(listed);
        }
        document.addEventListener('readystatechange', check);
        return () => document.removeEventListener('readystatechange', check);
      });
    }
  }
  if (!opaque || !document.head || new URL(address).origin === location.origin) return false;
  return waitForSheet((finish, cancel) => {
    const link = document.createElement('link');
    link.rel = 'preload';
    link.as = 'style';
    link.crossOrigin = 'anonymous';
    link.referrerPolicy = 'no-referrer';
    link.href = address;
    const changed = new MutationObserver(cancel);
    link.onload = event => finish(event.isTrusted && link.href === address);
    link.onerror = cancel;
    changed.observe(link, {attributes: true});
    document.head.append(link);
    return () => {
      changed.disconnect();
      link.onload = link.onerror = null;
      link.removeAttribute('href');
      link.remove();
    };
  });
}
