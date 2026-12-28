channel => {
  // Retain the document-start implementations. Site code can replace the globals
  // and their prototypes before Dark Pages is first switched on.
  const {getOwnPropertyDescriptor: describe, defineProperty: define} = Object;
  const {apply} = Reflect;
  const {Event: Signal, queueMicrotask: enqueue} = window;
  const detail = describe(CustomEvent.prototype, 'detail').get;
  const {getPropertyValue} = CSSStyleDeclaration.prototype;
  const scheme = declaration => apply(getPropertyValue, declaration, ['color-scheme']);
  const send = document.dispatchEvent.bind(document);
  const {has, set, clear, forEach} = Map.prototype;
  const pending = new Map();
  const proto = CSSStyleRule.prototype;
  const style = describe(proto, 'style');
  if (!style?.get || !style.configurable) return;
  let changed, scheduled = false;

  function check() {
    scheduled = false;
    let edited = false;
    apply(forEach, pending, [(before, declaration) => {
      if (!edited && scheme(declaration) !== before) edited = true;
    }]);
    apply(clear, pending, []);
    if (edited && changed) send(new Signal(changed));
  }
  function readStyle() {
    const declaration = apply(style.get, this, []);
    if (changed && !apply(has, pending, [declaration])) {
      apply(set, pending, [declaration, scheme(declaration)]);
      if (!scheduled) {
        scheduled = true;
        enqueue(check);
      }
    }
    return declaration;
  }
  document.addEventListener(channel, event => {
    const current = describe(proto, 'style')?.get;
    const signal = apply(detail, event, []);
    if (typeof signal === 'string') {
      changed = signal;
      if (current === style.get) define(proto, 'style', {__proto__: null, ...style, get: readStyle});
    } else {
      changed = null;
      apply(clear, pending, []);
      if (current === readStyle) define(proto, 'style', {__proto__: null, ...style});
    }
  });
  send(new Signal(channel + '-ready'));
}
