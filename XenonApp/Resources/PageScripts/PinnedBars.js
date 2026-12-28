// How tall a bar fixed or sticky under the top edge of the page's window is, and with `bottom` one over its
// bottom edge, each as a share of the window's width, which holds at any zoom, or -1 for none. Something
// pinned that fills the window, such as a backdrop, is no bar: one as tall as half the `pane`, whose height
// does not change as the page is ended above the controls. A bar can overflow a pinned wrapper of no height,
// so what shows is measured too.
(bottom, pane) => {
  const maxHeight = (pane || innerHeight) / 2;
  const isBar = element => ['fixed', 'sticky'].includes(getComputedStyle(element).position);
  const pinned = hits => {
    for (const hit of hits) {
      let element = hit;
      while (element && element !== document.documentElement && !isBar(element)) element = element.parentElement;
      if (!element || element === document.documentElement) continue;
      const height = element.getBoundingClientRect().height;
      if (height < maxHeight) return Math.max(height, hit.getBoundingClientRect().height) / innerWidth;
    }
    return -1;
  };
  // The background probe already sampled the middle at the top, including any overscroll.
  // Check the sides as well for partial-width bars. WebKit only hit-tests the visible viewport.
  const edge = (y, centre) => {
    let result = pinned(centre ?? document.elementsFromPoint(innerWidth / 2, y));
    for (const x of [innerWidth / 4, innerWidth * 3 / 4]) {
      if (result >= 0) break;
      result = pinned(document.elementsFromPoint(x, y));
    }
    return result;
  };
  const bottomBar = () => {
    const height = document.documentElement.clientHeight || innerHeight;
    const y = Math.min(innerHeight, height) - 1;
    const hits = document.elementsFromPoint(innerWidth / 2, y);
    const visible = edge(y, hits);
    if (visible >= 0 || innerHeight >= height) return visible;

    // Before obscured insets, the status band can push a whole footer below WebKit's last
    // hit-testable row. Look for bars at the ends of the containers under that row, including
    // the body. Bound the work even if the container is an article with thousands of children.
    const candidates = new Set();
    for (const parent of [document.body, ...hits.slice(0, 3)]) {
      if (!parent || parent === document.documentElement) continue;
      let first = parent.firstElementChild, last = parent.lastElementChild;
      for (let i = 0; i < 4 && first && last; i++) {
        candidates.add(last);
        candidates.add(first);
        first = first.nextElementSibling;
        last = last.previousElementSibling;
      }
    }
    for (const element of candidates) {
      if (!isBar(element)) continue;
      const box = element.getBoundingClientRect();
      if (box.top <= height - 1 && box.bottom > height - 1 && box.right > 0 && box.left < innerWidth
          && box.height < maxHeight) return box.height / innerWidth;
    }
    return -1;
  };
  return [edge(Math.max(0, -scrollY) + 1, globalThis.__xenonReportBackground?.()), bottom ? bottomBar() : -1];
}
