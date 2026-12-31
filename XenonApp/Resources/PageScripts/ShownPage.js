async () => {
  // WebKit draws no frames for a page before it is on screen.
  await new Promise(requestAnimationFrame);
  // Browsers print a document once it has loaded, and one that never finishes prints what it has. A window that has
  // asked to close loads nothing more, and one that its writer left open is still loading.
  if (document.readyState === 'interactive' && !closed) await new Promise(resolve => {
    addEventListener('load', resolve, {once: true});
    setTimeout(resolve, 10000);
  });
}
