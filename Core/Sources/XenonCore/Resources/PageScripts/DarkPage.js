(loadEngine, channel, isDark) => (transform => {
  const appearance = matchMedia('(prefers-color-scheme: dark)');
  // WebKit paints the initial about:blank canvas white when its scheme
  // differs from the dark iframe. Match just that empty document. Navigation
  // replaces it, and the incoming document makes its own theme decision.
  const tinted = new WeakSet();
  function matchBlankFrame(frame, dark) {
    const doc = frame.contentDocument;
    if (doc?.URL !== 'about:blank' || !doc.documentElement) return;
    const root = doc.documentElement;
    if (!dark) {
      if (tinted.delete(root) && root.style.colorScheme === 'dark') root.style.removeProperty('color-scheme');
    } else if (/^https?:/.test(frame.src) && !frame.hasAttribute('srcdoc') &&
               !doc.body?.hasChildNodes() && !root.style.colorScheme) {
      root.style.colorScheme = 'dark';
      tinted.add(root);
    }
  }
  function apply(enabled) {
    const wasDark = !!globalThis.DarkReader?.isEnabled();
    const dark = transform(enabled);
    if (dark !== wasDark && window.length) {
      for (const frame of document.getElementsByTagName('iframe')) matchBlankFrame(frame, dark);
    }
    return dark;
  }
  function authorDark() {
    // Ask WebKit for the cascaded root value, including cross-origin styles. Dark Reader
    // forces dark !important and rewrites site rules. Exclude its sheets for this synchronous
    // read only. CSSOM disabled doesn't mutate the DOM or yield a frame to the renderer.
    const injected = [];
    let scheme;
    try {
      if (globalThis.DarkReader?.isEnabled()) {
        for (const sheet of document.styleSheets) {
          if (!sheet.disabled && sheet.ownerNode?.classList.contains('darkreader')) {
            injected.push(sheet);
            sheet.disabled = true;
          }
        }
      }
      scheme = getComputedStyle(document.documentElement).colorScheme;
    } finally {
      for (const sheet of injected) sheet.disabled = false;
    }
    const dark = isDark(scheme);
    // Share this read with the main-frame controls. Reading again after applying
    // the theme would see Dark Reader's own forced colour scheme.
    globalThis.__xenonReportScheme?.(dark);
    return dark;
  }

  // The choice belongs to the tab. Only the need to recolor belongs to this document.
  // Each check restyles the whole page, which can take 100 ms or more, and a large site adds hundreds of
  // stylesheets as it loads. Every reason to check shares one check before the next paint.
  // ponytail: resting for four times what a check took leaves the page most of its time. Under constant
  // changes a site's own theme switch waits that long.
  let frame = null, rested = 0;
  const check = () => {
    cancelAnimationFrame(frame);
    frame = null;
    const start = performance.now();
    apply(!authorDark());
    const end = performance.now();
    rested = end + 4 * (end - start);
  };
  const refresh = () => {
    frame ??= requestAnimationFrame(function wait() {
      if (performance.now() < rested) frame = requestAnimationFrame(wait);
      else check();
    });
  };
  const source = node => node?.matches?.('style:not(.darkreader), link[rel~="stylesheet" i], meta[name="color-scheme" i]');
  const changes = new MutationObserver(records => {
    if (window.length && globalThis.DarkReader?.isEnabled()) {
      for (const {target, attributeName, addedNodes} of records) {
        if (attributeName === 'src' && target.localName === 'iframe') matchBlankFrame(target, true);
        for (const node of addedNodes) {
          if (node.localName === 'iframe') matchBlankFrame(node, true);
          else if (node.firstElementChild) {
            for (const frame of node.getElementsByTagName('iframe')) matchBlankFrame(frame, true);
          }
        }
      }
    }
    if (records.some(({target, type, attributeName, addedNodes, removedNodes}) => {
      if (type === 'attributes' && target === document.documentElement)
        return !attributeName.startsWith('data-darkreader');
      if (type === 'characterData') return source(target.parentElement);
      if (source(target) || (target.localName === 'meta' && attributeName === 'name') ||
          (target.localName === 'link' && attributeName === 'rel')) return true;
      return [...addedNodes, ...removedNodes].some(source);
    })) refresh();
  });
  // The two worlds share a tab's setup channel. Only this document uses this signal.
  const changed = crypto.getRandomValues(new Uint32Array(4)).join('-');
  const watchScheme = () => document.dispatchEvent(new CustomEvent(channel, {detail: changed}));
  function setDark(requested) {
    if (requested !== setDark.requested) {
      setDark.requested = requested;
      if (requested) {
        changes.observe(document.documentElement, {attributes: true});
        changes.observe(document, {subtree: true, childList: true, characterData: true,
          attributeFilter: ['name', 'content', 'href', 'rel', 'media', 'disabled', 'src']});
        appearance.addEventListener('change', refresh);
        document.addEventListener(changed, refresh);
        // WebKit can start either world first. Ask now and again if the page starts later.
        document.addEventListener(channel + '-ready', watchScheme, {once: true});
        watchScheme();
        document.addEventListener('load', loaded, true);
        document.addEventListener('DOMContentLoaded', refresh, {once: true});
      } else {
        changes.disconnect();
        appearance.removeEventListener('change', refresh);
        document.removeEventListener(changed, refresh);
        document.removeEventListener(channel + '-ready', watchScheme);
        document.dispatchEvent(new CustomEvent(channel));
        if (frame !== null) cancelAnimationFrame(frame);
        frame = null;
        document.removeEventListener('load', loaded, true);
        document.removeEventListener('DOMContentLoaded', refresh);
      }
    }
    return apply(requested && !authorDark());
  }
  function loaded(event) {
    if (source(event.target)) refresh();
  }
  // Whether the page is dark on its own. Other scripts in this world ask here.
  setDark.authorDark = authorDark;
  // Runs a waiting check now, for a script about to say that the page is ready to show.
  setDark.settle = () => { if (frame !== null) check(); };
  return globalThis.__xenonSetDark = setDark;
})(function transform(enabled) {
  if (!enabled) {
    transform.restoreStyles?.();
    if (globalThis.DarkReader?.isEnabled()) DarkReader.disable();
    return false;
  }
  if (!globalThis.DarkReader) {
    loadEngine();
    DarkReader.setFetchMethod(async url => {
      const request = window === top ? url : {url, id: globalThis.__xenonDarkFrame};
      const css = await webkit.messageHandlers.darkPages.postMessage(request);
      return new Response(css, { headers: { 'Content-Type': 'text/css' } });
    });
  }
  if (!DarkReader.isEnabled()) {
    // WebKit exposes the box from a background shorthand separately from
    // -webkit-background-clip: text. Replaying just the box floods the whole
    // heading. Leave clipping and pictures to the site, but let Dark Reader
    // theme ordinary gradients, including those on buttons and page backgrounds.
    // This CSSOM adapter lives only in the isolated client world.
    const styles = CSSStyleDeclaration.prototype;
    const read = styles.getPropertyValue;
    function themeProperty(name) {
      const value = read.call(this, name);
      if (!value || !this.parentRule) return value;
      if (name === 'background-clip') return '';
      if (name === 'background-image' || name === 'list-style-image') {
        if (value.includes('url(') || this.webkitBackgroundClip === 'text' || this.backgroundClip === 'text') return '';
      }
      return value;
    }
    styles.getPropertyValue = themeProperty;
    transform.restoreStyles = () => {
      if (styles.getPropertyValue === themeProperty) styles.getPropertyValue = read;
      delete transform.restoreStyles;
    };
    try {
      // Not immediateModify: it reports the document as ready from the start, so Dark Reader drops its
      // dark fallback before the site's stylesheets are themed and the page flashes white while they load.
      DarkReader.enable();
    } catch (error) {
      transform.restoreStyles();
      throw error;
    }
  }
  return DarkReader.isEnabled();
})
