() => {
  // Report only changes in eligibility. Neither field values nor media URLs leave the frame.
  const frame = crypto.getRandomValues(new Uint32Array(4)).join('-');
  const playing = new Set(), seen = new Set();
  let edited = false, reported = 'false,false';
  // A silent loop without controls is part of the page's design, as an animated image is.
  const watched = video => seen.has(video) && !(video.muted && video.loop && !video.controls);
  // Pages also play videos they have yet to show. This sees through to the window from any frame.
  const sight = new IntersectionObserver(entries => {
    for (const {target, isIntersecting} of entries) seen[isIntersecting ? 'add' : 'delete'](target);
    report();
  });
  // `watching` a video keeps the page as it is on screen when an iPhone Duo begins to close.
  function report(shown = true) {
    const active = shown && (edited || playing.size > 0), watching = shown && [...playing].some(watched);
    if (reported === `${active},${watching}`) return;
    reported = `${active},${watching}`;
    webkit.messageHandlers.xenonField.postMessage({frame, active, watching});
  }
  // A closed shadow root retargets composed input events to its host, so treat any edit event conservatively.
  function edit() {
    edited = true;
    report();
  }
  addEventListener('input', edit, true);
  addEventListener('change', edit, true);
  function follow({target: media}) {
    if (!(media instanceof HTMLMediaElement)) return;
    if (!media.paused && !media.ended) {
      playing.add(media);
      if (media instanceof HTMLVideoElement) sight.observe(media);
    } else {
      playing.delete(media);
      seen.delete(media);
      sight.unobserve(media);
    }
    report();
  }
  const listen = root => {
    for (const name of ['play', 'pause', 'ended', 'emptied', 'volumechange']) root.addEventListener(name, follow, true);
  };
  listen(globalThis);
  // Media events stop at a shadow root, and the tap that starts a player or turns its sound on does not.
  // ponytail: a video that starts by itself inside one, or any in a closed one, goes unnoticed. Finding those takes a
  // watch over every element a page adds.
  addEventListener('click', event => {
    for (const root of event.composedPath()) if (root instanceof ShadowRoot) listen(root);
  }, true);
  addEventListener('pagehide', () => report(false));
  // Back can show this document again before Xenon hears that it replaced the last one.
  addEventListener('pageshow', () => setTimeout(report));
}
