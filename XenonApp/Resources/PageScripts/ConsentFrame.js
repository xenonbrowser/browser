() => {
  'use strict';
  if (window === window.top || document.contentType !== 'text/html') return;

  // A parent cannot inspect a cross-origin panel. Match the bundled frame rules here,
  // where WebKit can also identify the exact child that should receive the engine.
  const panels = [
    '#onetrust-banner-sdk', '#onetrust-consent-sdk', '#cookie-consent-wrapper', '.js-consent-banner',
    '.qc-cmp-ui-container', '.qc-cmp2-container', '[data-tracking-opt-in-overlay]',
    'html.w-mod-js .privacy-container', '.message-container .message.type-modal', '.message-container .message-button',
    '.footer .evidon-footer-image', '.frame-content .cmp__dialog', "script[src='cmpui.js']", '.notice-title', '#manageSettings'
  ].join(',');
  const request = () => {
    window.xenonConsentRequested = true;
    window.webkit.messageHandlers.xenonCookieAnswer.postMessage('frame');
  };
  const matches = node => {
    if (node.matches('.notice-title, #manageSettings')) {
      return document.querySelector('.notice-title') && document.getElementById('manageSettings');
    }
    return true;
  };
  const containsPanel = root => [...root.querySelectorAll(panels)].some(matches);
  const trustArc = () => document.title.includes('TrustArc Preference Manager');
  if (trustArc() || containsPanel(document)) return request();

  // Some frames start empty. Check only inserted subtrees, never poll or restart the scan window.
  const observer = new MutationObserver(records => {
    const addedPanel = node => node.nodeType === Node.ELEMENT_NODE &&
      (node.matches(panels) && matches(node) || containsPanel(node));
    if (!trustArc() && !records.some(record => [...record.addedNodes].some(addedPanel))) return;
    observer.disconnect();
    clearTimeout(stop);
    request();
  });
  observer.observe(document, {childList: true, subtree: true});
  const stop = setTimeout(() => observer.disconnect(), 5000);
}
