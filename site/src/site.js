// Small self-hosted site interactions and Easter eggs for xenonbrowser.com.
(() => {
  const reducedMotion = matchMedia("(prefers-reduced-motion: reduce)");

  // A shared FAQ URL should open the answer even when the visitor starts on another page.
  const faq = document.querySelector(".faq");
  if (faq) {
    const topics = faq.querySelector(".topics");
    // The stylesheet's container query decides the layout: the topics stay beside the answers only when there is room.
    let compact;
    const fitTopics = () => {
      const was = compact;
      compact = getComputedStyle(topics.parentElement).position !== "sticky";
      if (compact !== was) topics.open = !compact;
    };
    fitTopics();
    new ResizeObserver(fitTopics).observe(faq);
    topics.addEventListener("click", (event) => {
      if (compact && event.target.closest("a")) topics.open = false;
    });

    const revealAnswer = () => {
      const answer = document.getElementById(location.hash.slice(1));
      if (answer instanceof HTMLDetailsElement && faq.contains(answer)) {
        answer.open = true;
        answer.scrollIntoView();
      }
    };
    // A reload can restore an old scroll offset after previously open answers have closed.
    window.addEventListener("pageshow", (event) => {
      if (!event.persisted && location.hash) requestAnimationFrame(revealAnswer);
    });
    window.addEventListener("hashchange", revealAnswer);
    faq.addEventListener("toggle", ({ target }) => {
      if (!(target instanceof HTMLDetailsElement) || !target.id) return;
      if (target.open) history.replaceState(null, "", "#" + target.id);
      else if (location.hash === "#" + target.id) history.replaceState(null, "", location.pathname + location.search);
    }, true);
  }

  const query = new URLSearchParams(location.search).get("q")?.trim() || "";
  const tools = document.querySelector(".cl-tools");
  if (tools && "showPopover" in HTMLElement.prototype) {
    const input = tools.querySelector("input");
    const clear = tools.querySelector(".cl-query");
    const channel = tools.querySelector("select");
    const reset = tools.querySelector(".cl-channel");
    const selected = new URLSearchParams(location.search).get("channel");
    channel.value = [...channel.options].some(option => option.value === selected) ? selected : tools.dataset.default;
    const total = tools.querySelector(".cl-total");
    const entries = [...document.querySelectorAll(".cl-entry")].map(link => ({
      link,
      text: link.textContent.toLowerCase(),
      notes: link.dataset.notes.split("\n"),
      highlight: link.querySelector(".cl-highlight"),
      original: [...link.querySelector(".cl-highlight").childNodes],
    }));
    function filterReleases() {
      const value = input.value.trim();
      const match = value.toLowerCase();
      const url = new URL(location.href);
      if (channel.value === tools.dataset.default) url.searchParams.delete("channel");
      else url.searchParams.set("channel", channel.value);
      if (value) url.searchParams.set("q", value);
      else url.searchParams.delete("q");
      history.replaceState(null, "", url);
      let count = 0;
      for (const entry of entries) {
        const note = match && entry.notes.find(line => line.toLowerCase().includes(match));
        const included = channel.value === "all" || entry.link.dataset.channels.split(" ").includes(channel.value);
        entry.link.hidden = !included || (!note && !entry.text.includes(match));
        if (entry.link.hidden) continue;
        count++;
        entry.highlight.replaceChildren(...(note ? [note] : entry.original));
        const target = new URL(entry.link.href);
        target.search = url.search;
        entry.link.href = target.href;
      }
      total.textContent = count ? count + (count === 1 ? " release" : " releases") : "No matching releases";
      reset.hidden = channel.value === "all";
      reset.querySelector("span").textContent = channel.selectedOptions[0].text;
      clear.hidden = !value;
      clear.querySelector("span").textContent = value;
    }
    tools.hidden = false;
    channel.addEventListener("change", filterReleases);
    reset.addEventListener("click", () => {
      channel.value = "all";
      filterReleases();
      tools.querySelector("[popovertarget]").focus();
    });
    input.value = query;
    filterReleases();
    input.addEventListener("input", filterReleases);
    input.addEventListener("keydown", event => {
      if (event.key === "Enter" && !event.isComposing) {
        event.preventDefault();
        input.closest("[popover]").hidePopover();
      }
    });
    clear.addEventListener("click", () => {
      input.value = "";
      filterReleases();
      tools.querySelector("[popovertarget]").focus();
    });
  }

  const release = document.querySelector(".cl-single");
  if (release && location.search) {
    for (const link of document.querySelectorAll(".cl-back, .cl-pager-link")) link.search = location.search;
  }
  if (release && query) {
    for (const item of release.querySelectorAll(".cl-list li")) {
      if (item.textContent.toLowerCase().includes(query.toLowerCase())) {
        item.classList.add("cl-match");
      }
    }
    if (!location.hash) release.querySelector(".cl-match")?.scrollIntoView({ block: "center" });
  }

  const errorPath = document.querySelector("[data-error-path]");
  if (errorPath) {
    const path = location.pathname;
    if (path && path !== "/" && path !== "/404" && path !== "/404.html") {
      const code = document.createElement("code");
      code.className = "error-path";
      code.textContent = path.length > 120 ? `${path.slice(0, 119)}…` : path;
      errorPath.replaceChildren(code);
    }
  }
  document.querySelectorAll("[data-reload]").forEach((button) => {
    button.addEventListener("click", () => location.reload());
  });

  const repository = document.documentElement.dataset.repository;
  // #6: Styled Element 54 periodic table badge in DevTools console.
  if (typeof console !== "undefined" && console.log) {
    console.log(
      `%c 54   131.293 \n%c     Xe      \n%c Xenon · Noble Gas %c\n\nNative WebKit browser for iPhone, iPad, and Duo.\nSource: https://github.com/${repository}\nTip: tap the glowing X at the bottom of the page.`,
      "background:#0f1d52;color:#99d4ff;font:600 11px/1.6 ui-monospace,monospace;padding:6px 10px 0;border-top:1px solid #6cb8ff;border-left:1px solid #6cb8ff;border-right:1px solid #6cb8ff;border-radius:8px 8px 0 0;",
      "background:#0f1d52;color:#ffffff;font:700 22px/1.35 system-ui,-apple-system,sans-serif;padding:2px 10px;border-left:1px solid #6cb8ff;border-right:1px solid #6cb8ff;",
      "background:#0f1d52;color:#b8d4ff;font:500 10px/1.6 ui-monospace,monospace;padding:0 10px 6px;border-bottom:1px solid #6cb8ff;border-left:1px solid #6cb8ff;border-right:1px solid #6cb8ff;border-radius:0 0 8px 8px;",
      "color:inherit;font:400 12px/1.6 system-ui,-apple-system,sans-serif;"
    );
  }

  // #4: Ion-thruster warp burst when clicking the header Xenon brand on the home page.
  const brand = document.querySelector("header .brand");
  const field = document.querySelector(".field");
  if (brand && field && document.querySelector(".warp-field")) {
    let warpTimer = 0;
    brand.addEventListener("click", (e) => {
      const atHome = location.pathname === "/" || location.pathname === "/index.html";
      if (!atHome) return;
      e.preventDefault();
      if (window.scrollY > 24) window.scrollTo({ top: 0, behavior: reducedMotion.matches ? "auto" : "smooth" });
      field.classList.remove("is-warping");
      void field.offsetWidth;
      field.classList.add("is-warping");
      clearTimeout(warpTimer);
      warpTimer = window.setTimeout(() => field.classList.remove("is-warping"), 2200);
    });
  }

  // A demo's still picture holds its place until its clip plays. The clip for the current theme loads only near the
  // screen, and only while motion is allowed.
  const demos = document.querySelectorAll(".video-demo");
  if (demos.length) {
    const near = new Set();
    const wrongTheme = new Set();
    const update = (demo) => {
      const video = demo.querySelector("video");
      if (reducedMotion.matches) demo.classList.remove("is-playing");
      if (!near.has(demo) || reducedMotion.matches) return video.pause();
      // load() picks the source again, and fetches it whatever preload says.
      if (wrongTheme.delete(demo)) video.load();
      // Low Power Mode refuses to play, which leaves the still picture.
      video.play().catch(() => {});
    };
    const observer = new IntersectionObserver((entries) => entries.forEach(({ target, isIntersecting }) => {
      if (isIntersecting) near.add(target);
      else near.delete(target);
      update(target);
    }), { rootMargin: "200px 0px" });
    demos.forEach((demo) => {
      demo.querySelector("video").addEventListener("playing", () => demo.classList.add("is-playing"));
      observer.observe(demo);
    });
    reducedMotion.addEventListener("change", () => demos.forEach(update));
    matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => demos.forEach((demo) => {
      demo.classList.remove("is-playing");
      wrongTheme.add(demo);
      update(demo);
    }));
  }

  // Interactive app-link prompt.
  const promptCard = document.querySelector(".link-prompt");
  if (promptCard) {
    const replies = {
      once: "Just this once. Next time, Xenon will still ask.",
      always: "Change this anytime in Settings → Open Links in Apps.",
      never: "Links to youtube.com will stay in Xenon.",
      close: "Prompt dismissed. You stayed on the page.",
    };
    const replyEl = promptCard.querySelector(".lp-reply-text");
    const resetBtn = promptCard.querySelector(".lp-reset");
    promptCard.querySelectorAll("[data-lp-action]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const action = btn.dataset.lpAction;
        if (replyEl && replies[action]) replyEl.textContent = replies[action];
        promptCard.classList.add("is-answered");
        promptCard.dataset.lpState = action;
        if (resetBtn) resetBtn.focus({ preventScroll: true });
      });
    });
    if (resetBtn) {
      resetBtn.addEventListener("click", () => {
        promptCard.classList.remove("is-answered");
        delete promptCard.dataset.lpState;
      });
    }
  }

  // #2: Tappable Kagi !bang pill cycling real bangs.
  const kagiPill = document.querySelector(".kagi-pill");
  if (kagiPill) {
    const bangEl = kagiPill.querySelector(".kagi-bang");
    const queryEl = kagiPill.querySelector(".kagi-query");
    const chipEl = document.querySelector(".kagi-chip");
    const bangs = [
      { bang: "!k", query: "summarize page", chip: "Translate with Kagi" },
      { bang: "!w", query: "xenon", chip: "Wikipedia" },
      { bang: "!maps", query: "callanish stones", chip: "Apple Maps" },
      { bang: "!gh", query: repository, chip: "GitHub" },
      { bang: "!bangs", query: "custom shortcuts", chip: "Local !bangs" },
    ];
    let idx = 0;
    let popTimer = 0;
    kagiPill.addEventListener("click", () => {
      idx = (idx + 1) % bangs.length;
      const item = bangs[idx];
      if (bangEl) bangEl.textContent = item.bang;
      if (queryEl) queryEl.textContent = item.query;
      if (chipEl) chipEl.textContent = item.chip;
      kagiPill.classList.remove("is-pop");
      void kagiPill.offsetWidth;
      kagiPill.classList.add("is-pop");
      clearTimeout(popTimer);
      popTimer = window.setTimeout(() => kagiPill.classList.remove("is-pop"), 320);
    });
  }

  // #5: Full-page xenon-blue plasma glow when reaching Fact 10.
  const xe10 = document.getElementById("xe-10");
  if (xe10) {
    let plasmaTimer = 0;
    xe10.addEventListener("change", () => {
      if (!xe10.checked) return;
      document.body.classList.remove("xe-plasma");
      void document.body.offsetWidth;
      document.body.classList.add("xe-plasma");
      clearTimeout(plasmaTimer);
      plasmaTimer = window.setTimeout(() => document.body.classList.remove("xe-plasma"), 2600);
    });
  }

  // Instant cookie-banner zapper on double-click / double-tap of "Native blocking, per-site control".
  const zapperTrigger = document.querySelector("[data-zapper-trigger]");
  if (zapperTrigger) {
    let activeToast = null;
    let lastTap = 0;
    function runZapper() {
      if (window.getSelection) window.getSelection().removeAllRanges();
      if (activeToast) activeToast.remove();
      const el = document.createElement("div");
      el.className = "cookie-zapper";
      el.setAttribute("role", "status");
      el.setAttribute("aria-live", "polite");
      el.innerHTML =
        '<div class="cz-laser" aria-hidden="true"></div>' +
        '<div class="cz-banner">' +
          '<p class="cz-title">Accept all 427 ad partners?</p>' +
          '<p class="cz-sub">We and our 427 partners would love to follow you across the web.</p>' +
          '<div class="cz-btns">' +
            '<button type="button" class="cz-btn cz-primary">Accept All</button>' +
            '<button type="button" class="cz-btn">Manage 427</button>' +
          '</div>' +
        '</div>' +
        '<div class="cz-done">' +
          '<svg viewBox="0 0 24 24" width="18" height="18" aria-hidden="true"><path fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" d="M12 3 5 6v6c0 4.6 3 8.1 7 9.5 4-1.4 7-4.9 7-9.5V6l-7-3Zm-2.5 9.2 1.8 1.8 3.6-3.8"/></svg>' +
          '<span>Blocked. 0 trackers, 0 cookie banners.</span>' +
        '</div>';
      document.body.appendChild(el);
      activeToast = el;

      let zapped = false;
      function zapNow() {
        if (zapped) return;
        zapped = true;
        el.classList.add("is-zapping");
        window.setTimeout(() => el.classList.add("is-done"), 260);
        window.setTimeout(() => el.classList.add("is-leaving"), 2400);
        window.setTimeout(() => {
          el.remove();
          if (activeToast === el) activeToast = null;
        }, 2750);
      }
      el.querySelectorAll(".cz-btn").forEach((b) => b.addEventListener("click", zapNow));
      window.setTimeout(zapNow, 680);
    }
    zapperTrigger.addEventListener("click", () => {
      const now = Date.now();
      if (now - lastTap < 420) {
        lastTap = 0;
        runZapper();
      } else {
        lastTap = now;
      }
    });
  }
})();
