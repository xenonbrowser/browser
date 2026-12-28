() => (globalThis.__xenonTranslation ??= (() => {
  const nodes = new Map(), pending = new Map();
  globalThis.__xenonTextCount ??= 0;
  const roots = new Set(document.body ? [document.body] : []);
  let walker, notification;
  function forget(node) {
    pending.delete(nodes.get(node)?.id);
    nodes.delete(node);
  }
  function enqueue(root) {
    if (root.nodeType !== Node.ELEMENT_NODE && root.nodeType !== Node.TEXT_NODE) return;
    if (!root.isConnected || (root !== document.body && !root.parentElement?.closest('body'))) return;
    roots.add(root);
    // Coalesce bursts without starving a page that is constantly changing.
    notification ??= setTimeout(() => {
      // Leave the notification outstanding until take(), including while the tab is hidden.
      globalThis.webkit?.messageHandlers?.xenonTranslation?.postMessage(null);
    }, 100);
  }
  const watch = new MutationObserver(records => {
    for (const change of records) {
      if (change.type === 'characterData') {
        const node = change.target, state = nodes.get(node);
        if (node.nodeValue === (state?.applied ?? state?.source)) continue;
        forget(node);
        enqueue(node);
      } else {
        for (const root of change.removedNodes) {
          if (root.isConnected) continue;
          if (walker && !walker.root.isConnected) walker = null;
          // An added element can still be queued when an ancestor disappears between batches.
          const removed = document.createNodeIterator(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
          for (let node; (node = removed.nextNode());) {
            roots.delete(node);
            if (node.nodeType === Node.TEXT_NODE) forget(node);
          }
        }
        for (const root of change.addedNodes) enqueue(root);
      }
    }
  });
  watch.observe(document, { childList: true, characterData: true, subtree: true });
  return {
    take(limit) {
      clearTimeout(notification);
      notification = null;
      const texts = [];
      for (const [id, node] of pending) {
        const state = nodes.get(node);
        if (!node.isConnected || node.nodeValue !== state.source) forget(node);
        else texts.push([id, state.source]);
      }
      while (texts.length < limit) {
        // NodeIterator includes a bare text root and survives removal of its current node.
        if (!walker || !walker.root.isConnected) {
          const root = roots.values().next().value;
          if (!root) break;
          roots.delete(root);
          if (!root.isConnected) continue;
          walker = document.createNodeIterator(root, NodeFilter.SHOW_TEXT);
        }
        const node = walker.nextNode(), parent = node?.parentElement;
        if (!node) { walker = null; continue; }
        if (nodes.has(node) || !parent || node.nodeValue.trim().length < 2) continue;
        if (/^(SCRIPT|STYLE|NOSCRIPT|CODE|PRE|TEXTAREA)$/.test(parent.tagName)) continue;
        const id = String(globalThis.__xenonTextCount++);
        nodes.set(node, { id, source: node.nodeValue });
        pending.set(id, node);
        texts.push([id, node.nodeValue]);
      }
      return texts;
    },
    put(answers) {
      let applied = 0;
      for (const [id, text] of answers) {
        const node = pending.get(id);
        if (!node) continue;
        const state = nodes.get(node);
        if (!node.isConnected || node.nodeValue !== state.source) {
          forget(node);
          continue;
        }
        pending.delete(id);
        state.applied = state.source.match(/^\s*/)[0] + text + state.source.match(/\s*$/)[0];
        node.nodeValue = state.applied;
        applied++;
      }
      return applied;
    },
    stop() {
      clearTimeout(notification);
      watch.disconnect();
      for (const [node, state] of nodes) {
        if (node.isConnected && node.nodeValue === state.applied) node.nodeValue = state.source;
      }
      globalThis.__xenonTranslation = null;
    }
  };
})()).take(200)
