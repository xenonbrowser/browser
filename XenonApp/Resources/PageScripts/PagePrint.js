(channel, bridge) => {
  const {MouseEvent: Signal} = window;
  const {apply} = Reflect;
  const {dispatchEvent: dispatch} = EventTarget.prototype;
  // Pages write what they print into a frame of their own, and writing a document drops its listeners.
  // A node outside the document keeps them. Either world can run first, so both use the second one's node.
  let line;
  const join = node => {
    line = node;
    if (bridge) line.addEventListener(channel, () => bridge.postMessage(null));
  };
  join(document.createElement('i'));
  document.dispatchEvent(new Signal(channel, {relatedTarget: line}));
  document.addEventListener(channel, ({relatedTarget}) => join(relatedTarget), {once: true});
  if (!bridge) window.print = function print() { apply(dispatch, line, [new Signal(channel)]); };
}
