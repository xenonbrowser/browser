(channel, bridge) => {
  const send = document.dispatchEvent.bind(document);
  const {CustomEvent: Signal} = window;
  if (bridge) {
    const random = () => crypto.getRandomValues(new Uint32Array(4)).join('-');
    const name = random();
    const token = random() + ':';
    document.addEventListener(name, ({detail}) => {
      if (typeof detail === 'string' && detail.startsWith(token)) {
        bridge.postMessage(detail.slice(token.length));
      }
    });
    // Either world can run first. The page hook acknowledges the one-time
    // handoff synchronously, before any site script runs.
    const offer = () => send(new Signal(channel, {detail: name + '/' + token, cancelable: true}));
    if (offer()) document.addEventListener(channel + '?', offer, {once: true});
    return;
  }

  const {open, URL: Address, String: string} = window;
  const {apply} = Reflect;
  const {getOwnPropertyDescriptor: describe} = Object;
  const active = describe(Object.getPrototypeOf(navigator.userActivation), 'isActive').get.bind(navigator.userActivation);
  const base = describe(Node.prototype, 'baseURI').get.bind(document);
  const href = describe(Address.prototype, 'href').get;
  const lower = String.prototype.toLowerCase;
  document.addEventListener(channel, event => {
    event.preventDefault();
    const [name, token] = event.detail.split('/');
    window.open = function(...args) {
      const tapped = active();
      const result = apply(open, this, args);
      if (result === null && !tapped && args[0]) {
        try {
          const target = apply(lower, string(args[1] ?? ''), []);
          if (target !== '_self' && target !== '_parent' && target !== '_top') {
            const url = new Address(args[0], base());
            send(new Signal(name, {__proto__: null, detail: token + apply(href, url, [])}));
          }
        } catch {}
      }
      return result;
    };
  }, {once: true});
  send(new Event(channel + '?'));
}
