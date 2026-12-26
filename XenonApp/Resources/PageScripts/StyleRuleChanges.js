() => {
  const proto = CSSStyleRule.prototype;
  const style = Object.getOwnPropertyDescriptor(proto, 'style');
  if (!style?.get || !style.configurable) return;
  const pending = new Map();
  function check() {
    let changed = false;
    for (const [declaration, before] of pending) {
      if (declaration.colorScheme !== before) { changed = true; break; }
    }
    pending.clear();
    if (changed) document.dispatchEvent(new Event('__xenonSchemeChanged'));
  }
  function readStyle() {
    const declaration = style.get.call(this);
    if (!pending.size) queueMicrotask(check);
    if (!pending.has(declaration)) pending.set(declaration, declaration.colorScheme);
    return declaration;
  }
  document.addEventListener('__xenonWatchScheme', () => {
    if (Object.getOwnPropertyDescriptor(proto, 'style')?.get === style.get)
      Object.defineProperty(proto, 'style', {...style, get: readStyle});
  });
  document.addEventListener('__xenonUnwatchScheme', () => {
    pending.clear();
    if (Object.getOwnPropertyDescriptor(proto, 'style')?.get === readStyle)
      Object.defineProperty(proto, 'style', style);
  });
  document.dispatchEvent(new Event('__xenonSchemeReady'));
}
