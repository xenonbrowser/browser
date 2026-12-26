() => new Promise(done => {
  const drawn = () => requestAnimationFrame(() => requestAnimationFrame(() => done(true)));
  document.readyState === "loading" ? addEventListener("DOMContentLoaded", drawn, { once: true }) : drawn();
})
