() => {
  // The page's own scrollers around a field, nearest first. A fixed box moves with no scroller outside it.
  const scrollers = field => {
    const found = [];
    for (let node = field; node && getComputedStyle(node).position !== 'fixed';) {
      node = node.assignedSlot ?? node.parentElement ?? node.getRootNode().host;
      if (node && node !== document.scrollingElement && getComputedStyle(node).overflowY !== 'visible') found.push(node);
    }
    return found;
  };
  // One laid out from its end counts back from zero.
  const backwards = node => node.scrollTop < 0 || getComputedStyle(node).flexDirection === 'column-reverse';
  // The scroller that can bring a field up, given room at its end.
  const roomy = field => scrollers(field).find(node => /auto|scroll/.test(getComputedStyle(node).overflowY) && !backwards(node));
  // Answers once a frame, before it is drawn, with what every scroller around the node leaves of it.
  const drawn = node => new Promise(done => new IntersectionObserver(([entry], watch) => {
    watch.disconnect();
    done(entry);
  }).observe(node));
  // Moves the page's scrollers over a third of a second. `aim` calls `move` with each scroller and how far it still
  // has to go, and is asked again each frame, as the page can lay itself out again on the way.
  //
  // A smooth scroll of WebKit's stops short on screen when the page changes under it, and the page is not told. Two
  // at once would undo each other, so the latest takes over. A page can run its own scroll to the field at the same
  // time, and may stop short. It writes before the observer answers, so what it wrote is put back before the frame
  // is drawn, until it has stopped writing or 90 frames have been drawn. Its scroll advances with each frame, however
  // long that takes, so frames are counted and not seconds. A touch ends the glide. Answers how it ended.
  const glide = async (field, wanted, aim) => {
    const mine = globalThis.__xenonGlide = {field}, placed = new Map(), begun = performance.now();
    const drop = () => { mine.touched = true; };
    addEventListener('touchstart', drop, {capture: true, once: true, passive: true});
    let spent = matchMedia('(prefers-reduced-motion: reduce)').matches ? 350 : 0, last = begun;
    // `left` is how much of the way is still to go.
    for (let left = 1, calm = 0, frames = 0; calm < 4 && !mine.touched && globalThis.__xenonGlide === mine && wanted()
         && (left > 0 || frames < 90); frames++) {
      const now = performance.now();
      // The page's own layout can hold a frame up. The glide waits for it rather than skip ahead, for a second, and
      // then takes the rest in one step.
      spent += now - begun > 1000 ? 350 : Math.min(34, now - last);
      last = now;
      const rest = Math.max(0, 1 - spent / 350) ** 3;
      let moved = false;
      for (const [node, top] of placed) {
        if (Math.abs(node.scrollTop - top) <= 1) continue;
        node.scrollTo({top, behavior: 'instant'});
        moved = true;
      }
      aim((node, way) => {
        node.scrollBy({top: left > 0 ? way * (1 - rest / left) : way, behavior: 'instant'});
        placed.set(node, node.scrollTop);
      });
      left = rest;
      calm = rest > 0 || moved ? 0 : calm + 1;
      await drawn(field);
    }
    removeEventListener('touchstart', drop, {capture: true});
    if (globalThis.__xenonGlide !== mine) return 'replaced';
    globalThis.__xenonGlide = null;
    return mine.touched ? 'touched' : 'done';
  };
  return {scrollers, backwards, roomy, drawn, glide};
}
