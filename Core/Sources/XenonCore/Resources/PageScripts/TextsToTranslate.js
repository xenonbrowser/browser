() => (globalThis.__xenonTranslation ??= (() => {
  const nodes = new Map(), pending = new Map();
  globalThis.__xenonTextCount ??= 0;
  let stale = true, walker = null;
  function forget(node) {
    pending.delete(nodes.get(node)?.id);
    nodes.delete(node);
    stale = true;
  }
  const watch = new MutationObserver(records => {
    if (records.some(change => change.removedNodes.length)) {
      walker = null;
      for (const node of nodes.keys()) if (!document.body?.contains(node)) forget(node);
    }
    for (const change of records) {
      if (change.type === 'characterData') {
        const node = change.target, state = nodes.get(node);
        if (node.nodeValue !== (state?.applied ?? state?.source)) forget(node);
      } else {
        stale = true;
      }
    }
  });
  watch.observe(document, { childList: true, characterData: true, subtree: true });
  return {
    take(limit) {
      const texts = [];
      for (const [id, node] of pending) {
        const state = nodes.get(node);
        if (!document.body?.contains(node) || node.nodeValue !== state.source) forget(node);
        else texts.push([id, state.source]);
      }
      if (!walker && stale && document.body) {
        stale = false;
        walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      }
      while (walker && texts.length < limit) {
        const node = walker.nextNode(), parent = node && node.parentElement;
        if (!node) { walker = null; break; }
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
        if (!document.body?.contains(node) || node.nodeValue !== state.source) {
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
      watch.disconnect();
      for (const [node, state] of nodes) {
        if (document.body?.contains(node) && node.nodeValue === state.applied) node.nodeValue = state.source;
      }
      globalThis.__xenonTranslation = null;
    }
  };
})()).take(200)
