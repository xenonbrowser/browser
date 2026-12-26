() => {
  const open = window.open;
  window.open = function(...args) {
    const active = navigator.userActivation.isActive;
    const result = Reflect.apply(open, this, args);
    if (result === null && !active && args[0]) {
      try {
        const target = String(args[1] ?? '').toLowerCase();
        if (!['_self', '_parent', '_top'].includes(target)) {
          const url = new URL(args[0], document.baseURI);
          window.webkit.messageHandlers.xenonBlockedPopUp.postMessage(url.href);
        }
      } catch {}
    }
    return result;
  };
}
