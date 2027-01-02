// Keeps the text being read at the same distance from the top when the page's width changes. WebKit holds the edge of an
// element instead, which is somewhere else once a long paragraph wraps anew, or only the scroll offset before iOS 27.
// What was on screen is noted while the page is at rest. With nothing noted the page is WebKit's to place.
() => {
  // `place` is a character, or an element and how much of it is above the line, with that line's distance from the
  // controls.
  // `at` is the scroll position it was noted at or last brought back to, and `past` holds those since it was noted.
  let place, at = 0, past = new Set(), width, changed = -Infinity, moved = 0, timer;
  // How much of the page's top is under the controls, in the page's own pixels at any page zoom.
  const cover = () => (globalThis.__xenonTopCover ?? 0) / visualViewport.scale;
  const parent = node => node.assignedSlot ?? node.parentElement ?? node.getRootNode().host;
  const line = ({node, offset, part}) => {
    let box = node;
    if (offset !== undefined) {
      if (offset >= node.length) return;
      box = document.createRange();
      box.setStart(node, offset);
      box.setEnd(node, offset + 1);
    }
    // Something taken out of the page or hidden at this width has no place.
    if (!node.isConnected || !box.getClientRects().length) return;
    const {top, height} = box.getBoundingClientRect();
    return {top: top + height * (part ?? 0), bottom: top + height};
  };
  // The first character on the line that the character at `offset` is on, or at least in the same run of text. Further
  // back, the text can be at the same height again in another column.
  const lineStart = (node, offset) => {
    const {top} = line({node, offset}) ?? {};
    let first = offset;
    for (let before = offset - 1; before >= 0; before--) {
      const other = line({node, offset: before});
      if (other && Math.abs(other.top - top) > 1) break;
      if (other && /\S/.test(node.data[before])) first = before;
    }
    return first;
  };
  const note = () => {
    place = undefined;
    at = scrollY;
    past = new Set([Math.round(at)]);
    width = document.documentElement.clientWidth;
    // At its top a page stays there, and one zoomed into is the person's to place.
    if (at <= 0 || visualViewport.width < width - 1) return;
    const x = innerWidth / 2;
    let y = cover() + 1, fallback;
    for (let tries = 0; tries < 24 && y < innerHeight; tries++) {
      let hit = document.elementFromPoint(x, y);
      for (let inner; (inner = hit?.shadowRoot?.elementFromPoint(x, y)) && inner !== hit;) hit = inner;
      let pinned, scroller;
      for (let node = hit; node && node !== document.body && node !== document.documentElement; node = parent(node)) {
        const style = getComputedStyle(node);
        if (style.position === 'fixed' || style.position === 'sticky') pinned = node;
        if (/auto|scroll/.test(style.overflowY) && node.scrollHeight > node.clientHeight) scroller = node;
      }
      if (pinned) {
        // A bar stays where it is, and what is read starts under it.
        y = Math.max(y, pinned.getBoundingClientRect().bottom, hit.getBoundingClientRect().bottom) + 1;
        continue;
      }
      const caret = !scroller && document.caretRangeFromPoint(x, y), node = caret?.startContainer;
      const offset = Math.min(caret?.startOffset, node?.length - 1);
      const box = node?.nodeType === Node.TEXT_NODE && hit?.contains(node) && line({node, offset});
      // A line cut off by the top is not the one being read.
      if (box && box.top >= y - 1 && box.top < innerHeight) {
        place = {node, offset: lineStart(node, offset), top: box.top - cover()};
        break;
      }
      if (hit && hit !== document.body && hit !== document.documentElement) {
        const {top, height} = (scroller ?? hit).getBoundingClientRect();
        if (height) fallback ??= {node: scroller ?? hit, part: (y - top) / height, top: y - cover()};
      }
      y = box && box.bottom > y ? box.bottom + 1 : y + 16;
    }
    place ??= fallback;
  };
  const keep = () => {
    let field = document.activeElement;
    while (field?.shadowRoot?.activeElement) field = field.shadowRoot.activeElement;
    // Which field has focus inside a frame or a closed shadow root is not told. The keyboard over the page is.
    if (!place || field?.matches(':read-write, iframe, frame') || visualViewport.height < innerHeight * 0.9) return;
    const now = line(place);
    if (!now) return;
    past.add(Math.round(scrollY));
    // To a place, not by a distance: WebKit can still be moving the page itself, and would add the two.
    scrollTo({top: scrollY + now.top - cover() - place.top, left: scrollX, behavior: 'instant'});
    // The end of the page can be nearer than that. The way back still starts from what was noted.
    at = scrollY;
    past.add(Math.round(at));
  };
  const recent = () => performance.now() - changed < 1000;
  // Whether someone or the page itself has scrolled. For a frame after a change WebKit can put the page back to where it
  // was, and only a page that is still there at rest was sent there.
  const sent = () => Math.abs(scrollY - at) >= 1 && !(recent() && past.has(Math.round(scrollY)));
  const rest = () => {
    const wait = moved + 200 - performance.now();
    timer = wait > 0 ? setTimeout(rest, wait) : undefined;
    if (!timer && !(place && Math.abs(scrollY - at) < 1)) note();
  };
  addEventListener('scroll', () => {
    // WebKit moves a page laid out at a new width to where it believes the place is, before that layout is told of.
    if (place && (Math.abs(scrollY - at) < 1 || document.documentElement.clientWidth !== width)) return;
    if (place && sent()) place = undefined;
    moved = performance.now();
    timer ??= setTimeout(rest, 200);
  }, {passive: true});
  // The page is laid out at a new width by now, and not yet drawn.
  new ResizeObserver(() => {
    const last = width, view = visualViewport.width;
    width = document.documentElement.clientWidth;
    if (width === last) return;
    // What is on screen still has the last width here, or already the new one. Any other is that of a page zoomed into.
    if (Math.abs(view - last) > 1 && Math.abs(view - width) > 1) place = undefined;
    changed = performance.now();
    keep();
  }).observe(document.documentElement);
  // The bars come and go with the width, which moves the page once more. The page's own handlers come after this one, so
  // a page that scrolls itself then has the last word. A busy page can hear of a resize before it is laid out. Asking
  // where anything is would lay it out here and again after its handlers, a quarter of a second on a heavy page.
  const settle = () => { if (place && recent() && !sent()) keep(); };
  globalThis.__xenonKeepPlace = settle;
  addEventListener('resize', settle);
}
