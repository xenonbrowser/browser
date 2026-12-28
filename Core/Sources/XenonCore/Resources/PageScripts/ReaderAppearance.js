({paper='Canvas',ink='CanvasText',size=19,face='ui-serif,Georgia,serif',family,left=0,right=0,topInset=0}) => {
  const style = document.documentElement.style;
  const anchor = scrollY > 0 ? document.elementFromPoint(innerWidth / 2, innerHeight / 3) : null;
  const top = anchor?.getBoundingClientRect().top;
  style.setProperty('--left', left + 'px');
  style.setProperty('--right', right + 'px');
  style.setProperty('--top', topInset + 'px');
  style.setProperty('--paper', paper);
  style.setProperty('--ink', ink);
  style.setProperty('--size', size + 'px');
  // A device family is one literal name, even when it contains commas or quotes.
  style.setProperty('--face', family ? `"${CSS.escape(family)}", ${face}` : face);
  if (document.body.contains(anchor)) scrollBy({top:anchor.getBoundingClientRect().top - top,behavior:'instant'});
  for (const image of document.querySelectorAll('img[data-src]')) {
    image.src = image.dataset.src;
    image.removeAttribute('data-src');
  }
}
