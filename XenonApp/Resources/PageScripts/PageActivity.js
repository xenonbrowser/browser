() => {
  // Report only changes in eligibility. Neither field values nor media URLs leave the frame.
  const frame = crypto.getRandomValues(new Uint32Array(4)).join('-');
  const playing = new Set();
  let edited = false, reported = false;
  function report(active = edited || playing.size > 0) {
    if (reported === active) return;
    reported = active;
    webkit.messageHandlers.xenonField.postMessage({frame, active});
  }
  function edit(event) {
    const field = event.composedPath()[0];
    if (!field?.isContentEditable && !field?.matches?.('input,textarea,select')) return;
    edited = true;
    report();
  }
  addEventListener('input', edit, true);
  addEventListener('change', edit, true);
  for (const name of ['play', 'pause', 'ended', 'emptied']) {
    addEventListener(name, event => {
      const media = event.target;
      if (!(media instanceof HTMLMediaElement)) return;
      if (!media.paused && !media.ended) playing.add(media);
      else playing.delete(media);
      report();
    }, true);
  }
  addEventListener('pagehide', () => report(false));
  addEventListener('pageshow', () => report());
}
