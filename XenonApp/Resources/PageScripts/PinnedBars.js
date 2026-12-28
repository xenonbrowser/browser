// How tall a bar fixed or sticky under the top edge of the page's window is, and with `bottom` one over its
// bottom edge, each as a share of the window's width, which holds at any zoom, or -1 for none. Something
// pinned that fills the window, such as a backdrop, is no bar: one as tall as half the `pane`, whose height
// does not change as the page is ended above the controls. A bar can overflow a pinned wrapper of no height,
// so what shows is measured too.
(bottom, pane) => {
  const tall = element => element.getBoundingClientRect().height;
  const pinned = hits => {
    for (const hit of hits) {
      let element = hit;
      while (element && element !== document.documentElement
             && !['fixed', 'sticky'].includes(getComputedStyle(element).position)) element = element.parentElement;
      if (element && element !== document.documentElement && tall(element) < (pane || innerHeight) / 2) {
        return Math.max(tall(element), tall(hit)) / innerWidth;
      }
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
  const height = Math.min(innerHeight, document.documentElement.clientHeight || innerHeight);
  return [edge(Math.max(0, -scrollY) + 1, globalThis.__xenonReportBackground?.()),
          bottom ? edge(height - 1) : -1];
}
