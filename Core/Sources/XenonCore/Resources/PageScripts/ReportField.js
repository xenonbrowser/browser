({roomy}) => addEventListener('focusin', event => {
  const root = document.scrollingElement, shell = globalThis.__xenonShell;
  if (!root) return;
  const meta = shell?.meta ?? document.querySelector('meta[name="viewport" i][content*="resizes-content"]');
  const inside = !!meta && root.scrollHeight <= root.clientHeight
    && !!roomy(event.composedPath()[0]);
  if (inside && !shell) {
    meta.content = meta.content.replace('resizes-content', 'resizes-visual');
    globalThis.__xenonShell = {meta, content: meta.content};
    // WebKit takes note with the next frame that draws anything, and a field can take focus without.
    const mark = document.createElement('div');
    mark.style.cssText = 'position:fixed;width:1px;height:1px;opacity:0;pointer-events:none;will-change:transform';
    document.documentElement.append(mark);
    setTimeout(() => mark.remove(), 100);
  } else if (!inside && shell && !shell.room) {
    // The page has its own say again, unless it has changed its mind.
    if (meta.content === shell.content) meta.content = meta.content.replace('resizes-visual', 'resizes-content');
    globalThis.__xenonShell = null;
  }
  webkit.messageHandlers.xenonField.postMessage(inside);
})
