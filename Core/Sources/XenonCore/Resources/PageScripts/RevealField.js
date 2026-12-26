async ({scrollers, backwards, roomy, drawn, glide}) => {
  const focused = () => {
    let field = document.activeElement;
    while (field?.shadowRoot?.activeElement) field = field.shadowRoot.activeElement;
    return field;
  };
  const field = focused(), shell = globalThis.__xenonShell;
  // As much room as the keyboard covers of the scroller.
  const fit = () => {
    const covered = shell.room.parentNode.getBoundingClientRect().bottom - shell.visible;
    shell.room.style.cssText = `flex:none;height:${Math.max(0, covered)}px`;
  };
  if (!field || field === document.body || field.localName === 'iframe') return;
  if (rising) {
    const node = shell && roomy(field);
    if (!node) return;
    shell.visible = visible;
    shell.room ??= document.createElement('div');
    if (shell.room.parentNode !== node) node.append(shell.room);
    fit();
    // The one on its way takes aim at the new edge.
    if (shell.rising === field) return;
    shell.rising = field;
  }
  const view = () => shell?.room ? {offsetTop: 0, height: shell.visible} : visualViewport;
  // WebKit is still scrolling as the keyboard arrives, and a page can lay itself out again some time later.
  const settled = async () => {
    for (let last, tries = 0; tries < 8; tries++) {
      const now = [visualViewport.height, visualViewport.offsetTop, field.getBoundingClientRect().top].join();
      if (now === last) return;
      last = now;
      await new Promise(done => setTimeout(done, 150));
    }
  };
  // The observer knows what every scroller around the field clips, and not what the keyboard covers.
  // Of an editor taller than a line or two, a part in sight is enough. A field kept off to the side is one the
  // page never shows.
  const hidden = async () => {
    const {boundingClientRect: box, intersectionRect: seen} = await drawn(field), {offsetTop: top, height} = view();
    return box.right > 0 && box.left < innerWidth &&
      Math.min(seen.bottom, top + height) - Math.max(seen.top, top) < Math.min(box.height, 60) - 1;
  };
  // The document's own scroll is WebKit's, and moving it would cut the page's measure of the keyboard short again.
  const reveal = () => glide(field, () => focused() === field, move => {
    if (shell?.room?.isConnected) fit();
    // The nearest scroller with room centres the field. `ahead` is what it still brings, and one around it moves
    // only for a field that would even then be out of sight.
    const box = field.getBoundingClientRect(), half = box.height / 2, {offsetTop, height} = view();
    let ahead = 0, centred = false;
    for (const node of scrollers(field)) {
      const frame = node.getBoundingClientRect(), end = Math.max(0, node.scrollHeight - node.clientHeight);
      const top = Math.max(frame.top, offsetTop), bottom = Math.min(frame.bottom, offsetTop + height);
      const middle = box.top + half - ahead;
      const aim = centred ? Math.max(top + half, Math.min(bottom - half, middle)) : (top + bottom) / 2;
      centred ||= end > 0;
      // A scroller that is itself out of sight holds the field at its near edge until the one around it moves.
      const place = Math.max(frame.top + half, Math.min(frame.bottom - half, aim));
      const [low, high] = backwards(node) ? [-end, 0] : [0, end];
      const way = Math.max(low, Math.min(high, node.scrollTop + middle - place)) - node.scrollTop;
      ahead += way;
      move(node, way);
    }
  });
  if (rising) {
    if (await hidden()) await reveal();
    if (shell.rising === field) shell.rising = null;
    return;
  }
  // The page can measure before WebKit is done, and lay itself out again after the field is revealed.
  // A touch meanwhile leaves the page to its reader.
  let touched = false;
  addEventListener('touchstart', () => { touched = true; }, {capture: true, once: true, passive: true});
  for (let tries = 0; tries < 5; tries++) {
    await settled();
    if (touched || focused() !== field || !await hidden()) return;
    visualViewport.dispatchEvent(new Event('resize'));
    if (await hidden() && await reveal() !== 'done') return;
  }
}
