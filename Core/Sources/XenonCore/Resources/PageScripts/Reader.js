speaking => {
  const shown = globalThis.__xenonReader;
  if (shown) {
    if (speaking) return shown.speech;
    if (typeof automatic !== 'undefined' && automatic) return true;
    document.body.replaceWith(shown.body);
    document.adoptedStyleSheets = shown.adopted;
    shown.disabled.forEach(sheet => sheet.disabled = false);
    globalThis.__xenonReader = null;
    scrollTo({left:shown.x,top:shown.y,behavior:'instant'});
    return false;
  }
  if (!document.body || typeof Readability !== 'function') return false;
  if (typeof automatic !== 'undefined' && automatic &&
      (location.href !== address || !isProbablyReaderable(document))) return false;

  function webURL(value) {
    if (value == null || !URL.canParse(value, document.baseURI)) return null;
    const url = new URL(value, document.baseURI);
    return /^https?:$/.test(url.protocol) ? url.href : null;
  }
  const copy = document.cloneNode(true);
  // Only the live page knows which srcset or picture source WebKit selected.
  // Pair images before pruning: Readability drops a picture's sourceless img.
  if (!speaking) {
    const originals = document.querySelectorAll('img');
    copy.querySelectorAll('img').forEach((image, index) => {
      if (!image.hasAttribute('srcset') && image.parentElement?.localName !== 'picture') return;
      const selected = webURL(originals[index].currentSrc || null);
      if (selected) image.setAttribute('src', selected);
    });
  }
  copy.querySelectorAll('button,nav,aside,form,.comments,#comments,.share-bar,.more,.byline time').forEach(node => node.remove());
  // Readability falls back to the document title for short headlines. On sites whose
  // title is only the masthead, give it the single article heading as the fallback.
  const headings = copy.querySelectorAll('h1');
  if (headings.length === 1 && copy.title.length < 15 && headings[0].textContent.trim()) {
    copy.title = headings[0].textContent.trim();
  }
  // Keep the DOM, not serialized HTML. Readability extracts content but does not sanitize it.
  const article = new Readability(copy, {serializer: node => node}).parse();
  if (!article || article.length < 80) return false;
  const {title, byline, siteName, publishedTime, content} = article;
  // Publishers may supply the same author as metadata and as a leading paragraph.
  const lead = content.querySelector('p');
  if (byline && lead?.textContent.trim() === byline) lead.remove();
  // A detached copy has no layout for innerText to follow. Mark block and line edges in a second copy,
  // after folding the source's own wrapping, so words split by inline tags stay whole.
  const spoken = content.cloneNode(true);
  const texts = document.createTreeWalker(spoken, NodeFilter.SHOW_TEXT);
  while (texts.nextNode()) {
    const node = texts.currentNode;
    if (!node.parentElement?.closest('pre')) node.data = node.data.replace(/[ \t\r\n\f]+/g, ' ');
  }
  spoken.querySelectorAll('address,article,aside,blockquote,br,caption,dd,details,div,dl,dt,figcaption,figure,' +
    'footer,h1,h2,h3,h4,h5,h6,header,hr,li,main,ol,p,pre,section,summary,table,td,th,tr,ul').forEach(node => {
    node.before('\n');
    node.after('\n');
  });
  const text = spoken.textContent.replace(/\s*\n\s*/g, '\n').trim();
  const speech = [title, byline, text].filter(Boolean).join('\n');
  if (speaking) return speech;

  const body = document.createElement('body');
  const header = document.createElement('header');
  body.append(header);
  function line(tag, text) {
    if (!text) return;
    const node = document.createElement(tag);
    node.textContent = text;
    header.append(node);
  }
  line('small', siteName || location.hostname);
  line('h1', title);
  line('p', byline);
  const date = new Date(publishedTime);
  const minutes = Math.max(1, Math.ceil(text.split(/\s+/).length / 220));
  line('div', [publishedTime && !isNaN(date) && date.toLocaleDateString(undefined,
    {year:'numeric',month:'long',day:'numeric'}), minutes + ' min read'].filter(Boolean).join(' · '));

  // Construct only passive HTML. Never adopt custom elements, handlers or active URLs.
  const allowed = new Set(('p div article section h1 h2 h3 h4 h5 h6 blockquote pre code em strong b i u ' +
    's sup sub br hr span ul ol li dl dt dd table caption thead tbody tfoot tr th td figure figcaption a img').split(' '));
  const cell = ['rowspan', 'colspan', 'scope'];
  const structure = {td:cell, th:cell, ol:['start', 'reversed', 'type'], li:['value']};
  function append(node, parent) {
    if (node.nodeType === Node.TEXT_NODE) { parent.append(node.data); return; }
    if (node.nodeType !== Node.ELEMENT_NODE || node.matches('script,style,iframe,object,svg,math,template')) return;
    const tag = node.localName;
    let target = parent;
    if (allowed.has(tag)) {
      target = document.createElement(tag);
      for (const name of structure[tag] || []) {
        if (node.hasAttribute(name)) target.setAttribute(name, node.getAttribute(name));
      }
      if (tag === 'a' || tag === 'img') {
        const attr = tag === 'a' ? 'href' : 'src';
        const url = webURL(node.getAttribute(attr));
        if (url) {
          // Setting src can start a request immediately. Never import a policy
          // that might disclose more than the document would on its own.
          if (node.referrerPolicy) target.referrerPolicy = 'no-referrer';
          if (tag === 'a' && node.matches('[rel~="noreferrer" i]')) target.rel = 'noreferrer';
          target.setAttribute(attr, url);
        }
        if (tag === 'img') target.alt = node.getAttribute('alt') || '';
      }
      parent.append(target);
    }
    for (const child of node.childNodes) append(child, target);
  }
  append(content, body);

  const x = scrollX, y = scrollY;
  const disabled = Array.from(document.styleSheets).filter(sheet => !sheet.disabled);
  const sheet = new CSSStyleSheet();
  sheet.replaceSync(`html{background:var(--paper);color:var(--ink);color-scheme:light dark}
    body{font:var(--size)/1.65 var(--face);max-width:38em;margin:0 auto;padding:calc(32px + var(--top)) calc(20px + var(--right)) 140px calc(20px + var(--left));
      overflow-wrap:anywhere;-webkit-text-size-adjust:100%}
    header{margin-bottom:2em}header small{font:600 .75em system-ui;letter-spacing:.09em}
    h1{font-size:1.85em;line-height:1.13;letter-spacing:-.025em;margin:.4em 0}
    header p{margin:0}header div{font:.8em/1.6 system-ui;opacity:.75}
    img,figure,table{max-width:100%;height:auto;margin-inline:0}
    a{color:inherit;text-underline-offset:.15em}pre,table{display:block;overflow:auto}`);
  const style = sheet.cssRules[0].style;
  function apply({paper='Canvas',ink='CanvasText',size=19,face='ui-serif,Georgia,serif',family,left=0,right=0,topInset=0} = {}) {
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
    if (body.contains(anchor)) scrollBy({top:anchor.getBoundingClientRect().top - top,behavior:'instant'});
  }
  apply(typeof appearance === 'undefined' ? undefined : appearance);
  globalThis.__xenonReader = {body:document.body, adopted:[...document.adoptedStyleSheets], disabled, x, y, apply, speech};
  disabled.forEach(sheet => sheet.disabled = true);
  document.adoptedStyleSheets = [sheet];
  document.body.replaceWith(body);
  scrollTo({top:0,left:0,behavior:'instant'});
  return true;
}
