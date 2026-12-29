byHost => {
  'use strict';
  if (window === window.top || document.contentType !== 'text/html') return;

  // A parent cannot inspect a cross-origin panel. Only the child can match its DOM
  // and ask WebKit to deliver the full engine to that particular frame.
  const ancestors = location.ancestorOrigins;
  const origin = ancestors?.length ? ancestors.item(ancestors.length - 1) : location.origin;
  const host = origin === 'null' ? location.host : new URL(origin).host;
  // A forgiving selector list keeps one unsupported selector from disabling every provider.
  const panels = ':is(' + Object.keys(byHost).filter(site => host.includes(site)).map(site => byHost[site]).join(',') + ')';
  const request = () => {
    window.xenonConsentRequested = true;
    window.webkit.messageHandlers.xenonCookieAnswer.postMessage('frame');
  };
  // These rules use generic selectors and need more than a class name.
  const matches = node => {
    if (node.matches('.notice-title, #manageSettings')) {
      return document.querySelector('.notice-title') && document.getElementById('manageSettings');
    }
    if (node.matches('div#layers span')) return /did someone say .*cookies/i.test(node.textContent);
    return true;
  };
  const containsPanel = root => [...root.querySelectorAll(panels)].some(matches);
  const titleMatches = () => /TrustArc Preference Manager|Manage your cookie preferences/i.test(document.title);
  if (titleMatches() || containsPanel(document)) return request();

  // Some frames start empty. Check only inserted subtrees, never poll or restart the scan window.
  const addedPanel = node => node.nodeType === Node.ELEMENT_NODE &&
    (node.matches(panels) && matches(node) || containsPanel(node));
  const observer = new MutationObserver(records => {
    if (!titleMatches() && !records.some(record => [...record.addedNodes].some(addedPanel))) return;
    observer.disconnect();
    clearTimeout(stop);
    request();
  });
  observer.observe(document, {childList: true, subtree: true});
  const stop = setTimeout(() => observer.disconnect(), 5000);
}
