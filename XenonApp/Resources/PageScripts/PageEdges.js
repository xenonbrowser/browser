authorDark => {
  const bridge = webkit.messageHandlers.darkPages;
  let siteDark, sent, schemeChanged = true;
  // While recolouring, the engine supplies the unmodified cascade. With it off,
  // use the main frame's existing paint schedule and leave subframes alone.
  function reportScheme(dark) {
    siteDark = dark;
    const generation = globalThis.__xenonSchemeGeneration;
    if (generation !== undefined && dark !== sent && !hidden) {
      sent = dark;
      bridge.postMessage({generation, siteDark});
    }
  }
  globalThis.__xenonReportScheme = reportScheme;
  // Commit and parsing can finish in either order. A background tab may have
  // no animation frame before its controls become available.
  function readScheme() {
    if (hidden || !document.documentElement) return;
    schemeChanged = false;
    reportScheme(globalThis.__xenonSetDark?.requested ? siteDark : authorDark());
  }
  globalThis.__xenonObserveScheme = () => {
    if (document.readyState !== 'loading') readScheme();
  };
  let previous, candidate, reported, bottom = null;
  const channels = color => color?.match(/[0-9.]+/g)?.map(Number) ?? [];
  // The colour a linear gradient of ordinary stops has at a point of its tile, as three channels.
  const gradientColor = (image, width, height, x, y) => {
    const gradient = /^linear-gradient\((?:(to top|to right|to bottom|to left|-?[0-9.]+deg), )?(.+)\)$/.exec(image);
    if (!gradient) return null;
    const stops = gradient[2].split(/, (?=rgb\()/).map(stop => /^rgb\(([^)]+)\)(?: ([0-9.]+)%)?$/.exec(stop));
    if (stops.length < 2 || stops.some(stop => !stop)) return null;
    const colors = stops.map(stop => channels(stop[1]));
    if (colors.some(color => color.length !== 3 || !color.every(Number.isFinite))) return null;
    const places = stops.map(stop => stop[2] === undefined ? null : stop[2] / 100);
    places[0] ??= 0;
    places[places.length - 1] ??= 1;
    for (let i = 1; i < places.length; i++) {
      if (places[i] === null) {
        const next = places.findIndex((place, index) => index > i && place !== null);
        places[i] = places[i - 1] + (places[next] - places[i - 1]) / (next - i + 1);
      }
      places[i] = Math.max(places[i], places[i - 1]);
    }
    const named = {'to top': 0, 'to right': 90, 'to bottom': 180, 'to left': 270};
    const angle = (gradient[1] ? named[gradient[1]] ?? parseFloat(gradient[1]) : 180) * Math.PI / 180;
    const [across, down] = [Math.sin(angle), -Math.cos(angle)];
    const place = 0.5 + ((x - width / 2) * across + (y - height / 2) * down) /
      (Math.abs(width * across) + Math.abs(height * down));
    let next = places.findIndex(stop => stop >= place - 1e-6);
    // At a hard stop the colour changes immediately to the last stop at that position.
    if (next >= 0 && places[next] <= place + 1e-6) {
      while (places[next + 1] === places[next]) next++;
    }
    if (next < 1) return colors.at(next);
    const span = places[next] - places[next - 1];
    if (span <= 0) return colors[next];
    const part = (place - places[next - 1]) / span;
    return colors[next].map((channel, index) =>
      Math.round(colors[next - 1][index] + (channel - colors[next - 1][index]) * part));
  };
  // The colour an element has along the page's top or bottom edge at `line`, or null when that is unclear.
  // A gradient at the bottom gives its colours from left to right.
  const edgeColor = (element, style, line, atBottom) => {
    if (style.backgroundImage === 'none') return style.backgroundColor;
    const bounds = element.getBoundingClientRect();
    let inset = atBottom ? line - bounds.bottom : bounds.top - line;
    // WebKit can move a pinned header past the hit-test line during
    // a viewport change. Its gradient is anchored to the header.
    if (inset < -1 && !atBottom) {
      for (let node = element; node && node !== document.body; node = node.parentElement) {
        const box = getComputedStyle(node);
        if (box.top === '0px' && (box.position === 'sticky' || box.position === 'fixed')) {
          inset = bounds.top - node.getBoundingClientRect().top;
          break;
        }
      }
    }
    if (inset < -1 || style.backgroundAttachment !== 'scroll') return null;
    const dimension = (value, span) => {
      if (value.endsWith('px')) return parseFloat(value);
      if (value.endsWith('%')) return parseFloat(value) * span / 100;
      return NaN;
    };
    const size = style.backgroundSize.split(' ');
    const width = size[0] === 'auto' ? bounds.width : dimension(size[0], bounds.width);
    const height = !size[1] || size[1] === 'auto' ? bounds.height : dimension(size[1], bounds.height);
    const left = dimension(style.backgroundPositionX, bounds.width - width);
    const top = dimension(style.backgroundPositionY, bounds.height - height);
    const repeat = style.backgroundRepeat;
    if (![width, height, left, top].every(Number.isFinite) || width <= 1 || height <= 1 ||
        !['no-repeat', 'repeat', 'repeat-x', 'repeat-y'].includes(repeat)) return null;
    const [tilesX, tilesY] = [repeat === 'repeat' || repeat === 'repeat-x', repeat === 'repeat' || repeat === 'repeat-y'];
    // Find the tile a pixel inside the edge, then read its colour at the edge itself.
    const wrap = (value, span) => (value % span + span) % span;
    let y = (atBottom ? bounds.height - 1 : 1) - top;
    if (tilesY) y = wrap(y, height);
    const middle = innerWidth / 2 - bounds.left - left;
    if (y < 0 || y >= height || (!tilesX && (middle < 0 || middle >= width))) return style.backgroundColor;
    y += atBottom ? 1 : -1;
    const at = x => gradientColor(style.backgroundImage, width, height,
      tilesX ? wrap(x, width) : Math.min(width, Math.max(0, x)), y);
    const color = at(middle);
    if (!color) return null;
    const across = [0, 0.25, 0.5, 0.75, 1].map(part => at(1 + part * (innerWidth - 2) - bounds.left - left));
    if (atBottom) return across.map(color => `rgb(${color.join(', ')})`).join(' ');
    // The band is one flat colour, so a gradient that changes across the top has none to give it.
    return across.some(other => other.some((channel, index) => Math.abs(channel - color[index]) > 8))
      ? null : `rgb(${color.join(', ')})`;
  };
  let scheduled = null, hidden = false;
  const refreshEdge = () => {
    if (!hidden) scheduled ??= requestAnimationFrame(sample);
  };
  function refreshScheme() {
    schemeChanged = true;
    refreshEdge();
  }
  const changes = new MutationObserver(refreshScheme);
  const rootAttributes = {attributes: true, childList: true};
  // Follow replacements along the two visible edges (including an empty app root).
  // A mutation deep in an unrelated part of the page needs no layout read.
  const attributes = {attributes: true, attributeFilter: ['style', 'class', 'bgcolor'], childList: true};
  const hitTest = y => {
    const hits = document.elementsFromPoint(innerWidth / 2, y);
    for (const element of hits) {
      if (element !== document.documentElement) changes.observe(element, attributes);
    }
    return hits;
  };
  function sample() {
    scheduled = null;
    changes.disconnect();
    if (!document.documentElement) return;
    if (document.body) changes.observe(document.body, attributes);
    // Sites also switch themes with custom attributes on the root.
    changes.observe(document.documentElement, rootAttributes);
    if (document.head) changes.observe(document.head, {childList: true, subtree: true, attributes: true, characterData: true});
    // During a pull-down WebKit reports a negative scroll position. Follow the
    // document edge instead of sampling the empty space above the page.
    const edgeY = Math.max(0, -scrollY);
    const x = innerWidth / 2, y = edgeY + 1;
    // A web component can paint the header inside a transparent host. WebKit's shadow
    // hit list includes the outer page too, so insert only the root's own layers.
    const topLayers = hitTest(y).flatMap(host => {
      const root = host.shadowRoot;
      if (!root) return host;
      const layers = root.elementsFromPoint(x, y).filter(hit => hit.getRootNode() === root);
      for (const layer of layers) changes.observe(layer, attributes);
      return [...layers, host];
    });
    // A layer at zero opacity, such as a header's backing before it fades in, still takes the hit.
    const wide = hits => hits.filter(element =>
      element !== document.body && element !== document.documentElement &&
      element.checkVisibility({opacityProperty: true}) &&
      element.getBoundingClientRect().width >= innerWidth * 0.85);
    // An image can hide both its own backing colour and the paint of its ancestors.
    // If the edge is ambiguous, use the page, then release the override to WebKit.
    const visibleColor = (elements, line = edgeY, atBottom = false) => {
      for (const element of elements) {
        if (!element) continue;
        const color = edgeColor(element, getComputedStyle(element), line, atBottom);
        if (color === null || color.startsWith('rgb(')) return color;
      }
      return null;
    };
    // A site's visible header takes precedence in both modes. Without
    // one, leave light pages to WebKit and the site's theme colour.
    const dark = globalThis.__xenonSetDark?.requested;
    if (schemeChanged) readScheme();
    const page = [document.body, document.documentElement];
    const color = visibleColor(wide(topLayers)) ?? (dark ? visibleColor(page) : null);
    // The page ends above the controls, and what shows below it continues its bottom edge.
    // ponytail: a long page is sampled from 200 px before its end, more than the controls take, so
    // its footer is known before anything shows below it.
    const end = document.documentElement.scrollHeight - scrollY;
    if (end < innerHeight + 200) {
      const line = Math.min(innerHeight, end);
      // Without a background of its own, a page that is not dark is WebKit's white. A page asked to be
      // dark is, by its own scheme or recoloured.
      bottom = visibleColor(wide(hitTest(line - 1)), line, true) ??
        visibleColor(page, line, true) ??
        (dark || siteDark ? null : 'rgb(255, 255, 255)');
    }
    const edges = `${color}|${bottom}`;
    // Sticky layout can briefly expose the body underneath the header.
    // Confirm a new colour on the next paint before changing the band.
    if (previous !== undefined && edges !== previous && scrollY > 0 && candidate !== edges) {
      candidate = edges;
      refreshEdge();
      return;
    }
    candidate = undefined;
    if (edges !== previous) {
      previous = edges;
      reported = bridge.postMessage([color, bottom].map(channels));
    }
  }
  globalThis.__xenonReportBackground = refreshScheme;
  globalThis.__xenonSettledBackground = async () => {
    await new Promise(requestAnimationFrame);
    previous = candidate = undefined;
    refreshEdge();
    await new Promise(requestAnimationFrame);
    await reported;
  };
  document.addEventListener('DOMContentLoaded', () => {
    readScheme();
    // A script can change the theme before the first edge sample starts observing.
    refreshScheme();
  }, {once: true});
  matchMedia('(prefers-color-scheme: dark)').addEventListener('change', refreshScheme);
  document.addEventListener('visibilitychange', refreshScheme);
  document.addEventListener('load', event => {
    if (event.target.localName === 'link') refreshScheme();
  }, true);
  addEventListener('scroll', refreshEdge, {passive: true});
  for (const event of ['resize', 'focusin', 'focusout', 'transitionend', 'change']) {
    addEventListener(event, refreshScheme, true);
  }
  addEventListener('pagehide', () => {
    hidden = true;
    globalThis.__xenonSchemeGeneration = sent = undefined;
    schemeChanged = true;
    changes.disconnect();
    cancelAnimationFrame(scheduled);
    scheduled = null;
    candidate = previous = undefined;
    bottom = null;
  });
  addEventListener('pageshow', async event => {
    hidden = false;
    if (event.persisted) {
      readScheme();
      await bridge.postMessage({restored: typeof globalThis.__xenonSetDark === 'function'});
      bridge.postMessage('pictured');
    }
    refreshEdge();
  });
  // A reload, dark or not, keeps the page it replaces on screen until this one has loaded, grown to
  // most of that page's height, stopped adding or removing elements for 6 frames, and drawn the
  // pictures in view: many sites build their content with scripts after load.
  // ponytail: height and quiet frames stand in for "the scripts are done"; the tab's 1 s deadline
  // shows a page that never gets there.
  (async () => {
    if (document.readyState !== 'complete') await new Promise(loaded => addEventListener('load', loaded, {once: true}));
    const height = await bridge.postMessage('rebuilding');
    if (!height || hidden) return;
    let changed = true;
    const changes = new MutationObserver(() => { changed = true; });
    changes.observe(document, {childList: true, subtree: true});
    const stop = () => changes.disconnect();
    addEventListener('pagehide', stop, {once: true});
    for (let frames = 0, quiet = 0;
         frames < 120 && (quiet < 6 || document.documentElement.scrollHeight < height * 0.75); frames++) {
      await new Promise(frame => requestAnimationFrame(frame));
      quiet = changed ? 0 : quiet + 1;
      changed = false;
    }
    stop();
    removeEventListener('pagehide', stop);
    // A carousel's other slides sit beside the view and may never load, so only pictures on screen count.
    const inView = [...document.images].filter(image => {
      const box = image.getBoundingClientRect();
      return box.top < innerHeight && box.bottom > 0 && box.left < innerWidth && box.right > 0;
    });
    await Promise.all(inView.map(image => image.decode().catch(() => {})));
    globalThis.__xenonSetDark?.settle();
    // Two frames draw the pictures. The band's colour is reported within them, before the page shows.
    await globalThis.__xenonSettledBackground();
    bridge.postMessage('pictured');
  })();
}
