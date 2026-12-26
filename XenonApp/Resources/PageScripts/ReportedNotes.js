(expected, notes, focus, build) => {
  if (location.href !== expected || window !== top) return;
  const article = document.querySelector('article.cl-single');
  if (article?.dataset.installed !== build) return;
  const clear = () => article.querySelectorAll('.cl-reported').forEach(badge => badge.remove());
  clear();
  let target;
  for (const row of article.querySelectorAll('.cl-list > li[id]')) {
    if (!notes.includes(row.id)) continue;
    const badge = document.createElement('span');
    badge.className = 'cl-location cl-reported';
    badge.textContent = 'You reported this';
    row.prepend(badge);
    if (row.id === focus) target = row;
  }
  if (target) target.scrollIntoView({block: 'center', behavior: 'instant'});
  window.addEventListener('pagehide', clear, {once: true});
}
