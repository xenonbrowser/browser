async () => {
  // Browsers print a document once it has loaded. One that never finishes prints what it has.
  if (document.readyState !== 'complete') await new Promise(resolve => {
    addEventListener('load', resolve, {once: true});
    setTimeout(resolve, 10000);
  });
  dispatchEvent(new Event('beforeprint'));
  // A frame shows only the first page of a PDF, as a picture.
  if (document.contentType === 'application/pdf') {
    const file = await (await fetch(location.href)).blob();
    const pdf = await new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(reader.result.split(',')[1]);
      reader.onerror = reject;
      reader.readAsDataURL(file);
    });
    dispatchEvent(new Event('afterprint'));
    return {pdf};
  }
  const root = document.documentElement;
  const copy = root.cloneNode(true);
  const twins = copy.querySelectorAll('*');
  const answers = new Map();
  const loaded = performance.getEntriesByType('resource').map(({name}) => name);
  const picture = (twin, source, width, height) => {
    const canvas = Object.assign(document.createElement('canvas'), {width, height});
    try {
      canvas.getContext('2d').drawImage(source, 0, 0);
      const image = document.createElement('img');
      for (const {name, value} of twin.attributes) image.setAttribute(name, value);
      image.src = canvas.toDataURL();
      twin.replaceWith(image);
    } catch { /* Another site's picture stays unreadable, or the canvas is empty. */ }
  };
  // Markup leaves out what scripts and people changed since: drawings, answers and added style rules.
  root.querySelectorAll('*').forEach((node, index) => {
    const twin = twins[index];
    if (node instanceof HTMLCanvasElement) picture(twin, node, node.width, node.height);
    else if (node instanceof HTMLImageElement) {
      twin.removeAttribute('loading');
      if (node.complete ? node.naturalWidth > 0 : node.loading !== 'lazy') loaded.push(node.currentSrc || node.src);
      if (node.src.startsWith('blob:')) picture(twin, node, node.naturalWidth, node.naturalHeight);
    } else if (node instanceof HTMLInputElement) {
      // Style rules can read markup, and send what they find with a picture's address. Answers stay out of it.
      if (node.type !== 'file' && node.type !== 'password') answers.set(twin, node.value);
      twin.toggleAttribute('checked', node.checked);
    } else if (node instanceof HTMLOptionElement) twin.toggleAttribute('selected', node.selected);
    else if (node instanceof HTMLTextAreaElement) twin.textContent = node.value;
    else if (node instanceof HTMLStyleElement) {
      if (node.sheet) twin.textContent = rules(node.sheet);
      else twin.remove(); // The site's own policy refused it.
    }
  });
  function rules(sheet) {
    return [...sheet.cssRules].filter(rule => !(rule instanceof CSSImportRule) || rule.styleSheet).map(rule => rule.cssText).join('\n');
  }
  copy.querySelectorAll('script, noscript').forEach(node => node.remove());
  const head = copy.querySelector('head') ?? copy.insertBefore(document.createElement('head'), copy.firstChild);
  head.querySelectorAll('base').forEach(node => node.remove());
  head.prepend(Object.assign(document.createElement('base'), {href: document.baseURI}));
  for (const sheet of document.adoptedStyleSheets) {
    head.append(Object.assign(document.createElement('style'), {textContent: rules(sheet)}));
  }
  // The copy arrives without the policy the site sent with the frame, so from other sites it loads only what the frame did.
  const sources = [...new Set(loaded)].filter(address => /^https?:/.test(address)).map(address => {
    const url = new URL(address);
    return url.origin + url.pathname.replace(/[;,]/g, encodeURIComponent);
  });
  head.prepend(Object.assign(document.createElement('meta'), {
    httpEquiv: 'Content-Security-Policy',
    content: `default-src 'unsafe-inline' data: ${origin} ${sources.join(' ')}; script-src 'none'; frame-src 'none'; object-src 'none'`
  }));
  dispatchEvent(new Event('afterprint'));
  return {
    answers: [...copy.querySelectorAll('input')].map(input => answers.get(input) ?? null),
    html: (document.compatMode === 'CSS1Compat' ? '<!doctype html>' : '') + copy.outerHTML
  };
}
