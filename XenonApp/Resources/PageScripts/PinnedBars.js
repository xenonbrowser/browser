// How tall a bar fixed or sticky under the top edge of the page's window is, and with `bottom` one over its
// bottom edge, each as a share of the window's width, which holds at any zoom, or -1 for none. Something
// pinned that fills the window, such as a backdrop, is no bar: one as tall as half the `pane`, whose height
// does not change as the page is ended above the controls. A bar can overflow a pinned wrapper of no height,
// so what shows is measured too. WebKit answers for no point outside what shows, and a page resting below
// the status band shows none of its bottom edge (`innerHeight` leaves the band out), so there the page's
// elements are measured instead.
// ponytail: the first 3,000 elements are measured, so a bar deeper in a large page goes unseen until the
// page scrolls and shows its bottom edge, and a second bar stacked under the top one is not counted in its
// height. A script that reports its pinned bars is the upgrade.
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
  const height = document.documentElement.clientHeight, middle = innerWidth / 2;
  const measured = y => Array.from(document.body.getElementsByTagName('*')).slice(0, 3000).filter(element => {
    const box = element.getBoundingClientRect();
    return box.top <= y && box.bottom > y && box.left <= middle && box.right > middle;
  });
  return [pinned(globalThis.__xenonReportBackground?.() ?? document.elementsFromPoint(middle, 1)),
          bottom ? pinned(innerHeight < height ? measured(height - 1)
                                               : document.elementsFromPoint(middle, height - 1)) : -1];
}
