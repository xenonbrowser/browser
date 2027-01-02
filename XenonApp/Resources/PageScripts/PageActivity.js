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
  // A closed shadow root retargets composed input events to its host, so treat any edit event conservatively.
  function edit() {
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
  // Back can show this document again before Xenon hears that it replaced the last one.
  addEventListener('pageshow', () => setTimeout(report));
}
