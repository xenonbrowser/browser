() => {
  const b = document.body;
  const r = b ? b.getBoundingClientRect() : null;
  return JSON.stringify({
    ready: document.readyState,
    href: location.href,
    title: document.title,
    hasCl: document.querySelector('.cl-single, .cl-feed') !== null,
    bodyLen: b ? b.innerHTML.length : -1,
    sheets: document.styleSheets.length,
    fonts: document.fonts ? [...document.fonts].map(f => f.family + ':' + f.status) : [],
    bg: b ? getComputedStyle(b).backgroundColor : 'no-body',
    rect: r ? [Math.round(r.width), Math.round(r.height)] : null,
    vp: [innerWidth, innerHeight]
  });
}
