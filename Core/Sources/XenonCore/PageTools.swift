import Foundation

/// Scripts Xenon runs in a page for its Reader, for translation and to turn a page dark. They are here, apart
/// from the tab that runs them, so that they can be run against a page in a test.
public enum PageTools {
    /// Installed in WebKit's isolated client world. Leave the library dormant until the page needs it.
    public static func darkPage(engine: String) -> String { #"""
    (apply => {
      const appearance = matchMedia('(prefers-color-scheme: dark)');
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
        if (scheme === 'normal') {
          scheme = document.querySelector('meta[name="color-scheme" i]')?.content ?? '';
        }
        const tokens = scheme.toLowerCase().split(/\s+/);
        return tokens.includes('dark') && (!tokens.includes('light') || appearance.matches);
      }

      // The choice belongs to the tab. Only the need to recolor belongs to this document.
      const refresh = () => {
        if (setDark.requested) apply(!authorDark());
      };
      const source = node => node?.matches?.('style:not(.darkreader), link[rel~="stylesheet" i], meta[name="color-scheme" i]');
      const changes = new MutationObserver(records => {
        if (records.some(({target, type, attributeName, addedNodes, removedNodes}) => {
          if (type === 'attributes' && target === document.documentElement)
            return !attributeName.startsWith('data-darkreader');
          if (type === 'characterData') return source(target.parentElement);
          if (source(target) || (target.localName === 'meta' && attributeName === 'name') ||
              (target.localName === 'link' && attributeName === 'rel')) return true;
          return [...addedNodes, ...removedNodes].some(source);
        })) refresh();
      });
      const watchScheme = () => document.dispatchEvent(new Event('__xenonWatchScheme'));
      function setDark(requested) {
        if (requested !== setDark.requested) {
          setDark.requested = requested;
          if (requested) {
            changes.observe(document.documentElement, {attributes: true});
            changes.observe(document, {subtree: true, childList: true, characterData: true,
              attributeFilter: ['name', 'content', 'href', 'rel', 'media', 'disabled']});
            appearance.addEventListener('change', refresh);
            document.addEventListener('__xenonSchemeChanged', refresh);
            // WebKit can start either world first. Ask now and again if the page starts later.
            document.addEventListener('__xenonSchemeReady', watchScheme, {once: true});
            watchScheme();
            document.addEventListener('load', loaded, true);
            document.addEventListener('DOMContentLoaded', refresh, {once: true});
          } else {
            changes.disconnect();
            appearance.removeEventListener('change', refresh);
            document.removeEventListener('__xenonSchemeChanged', refresh);
            document.removeEventListener('__xenonSchemeReady', watchScheme);
            document.dispatchEvent(new Event('__xenonUnwatchScheme'));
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
      return globalThis.__xenonSetDark = setDark;
    })(function transform(enabled) {
      if (!enabled) {
        transform.restoreStyles?.();
        if (globalThis.DarkReader?.isEnabled()) DarkReader.disable();
        return false;
      }
      if (!globalThis.DarkReader) {
        \#(engine)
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
    """# }

    public static func readerSource(in directory: URL) throws -> String {
        try ["Readability.js", "Readability-readerable.js"].map {
            try String(contentsOf: directory.appending(path: $0), encoding: .utf8)
        }.joined(separator: "\n")
    }

    /// The page and speech share one parse of a detached document. Keep the original body alive
    /// so hiding Reader also restores forms, listeners and scroll position.
    public static let reader = readerScript(speaking: false)
    public static let articleText = readerScript(speaking: true)

    private static func readerScript(speaking: Bool) -> String { #"""
    (() => {
      const speaking = \#(speaking);
      const shown = globalThis.__xenonReader;
      if (shown) {
        if (speaking) return shown.speech;
        if (typeof automatic !== 'undefined' && automatic) return true;
        document.body.replaceWith(shown.body);
        document.adoptedStyleSheets = shown.adopted;
        shown.disabled.forEach(sheet => sheet.disabled = false);
        globalThis.__xenonReader = null;
        scrollTo({left:shown.x,top:shown.y,behavior:'instant'});
        return false;
      }
      if (!document.body || typeof Readability !== 'function') return false;
      if (typeof automatic !== 'undefined' && automatic &&
          (location.href !== address || !isProbablyReaderable(document))) return false;

      function webURL(value) {
        if (value == null || !URL.canParse(value, document.baseURI)) return null;
        const url = new URL(value, document.baseURI);
        return /^https?:$/.test(url.protocol) ? url.href : null;
      }
      const copy = document.cloneNode(true);
      // Only the live page knows which srcset or picture source WebKit selected.
      // Pair images before pruning: Readability drops a picture's sourceless img.
      if (!speaking) {
        const originals = document.querySelectorAll('img');
        copy.querySelectorAll('img').forEach((image, index) => {
          if (!image.hasAttribute('srcset') && image.parentElement?.localName !== 'picture') return;
          const selected = webURL(originals[index].currentSrc || null);
          if (selected) image.setAttribute('src', selected);
        });
      }
      copy.querySelectorAll('button,nav,aside,form,.comments,#comments,.share-bar,.more,.byline time').forEach(node => node.remove());
      // Readability falls back to the document title for short headlines. On sites whose
      // title is only the masthead, give it the single article heading as the fallback.
      const headings = copy.querySelectorAll('h1');
      if (headings.length === 1 && copy.title.length < 15 && headings[0].textContent.trim()) {
        copy.title = headings[0].textContent.trim();
      }
      // Keep the DOM, not serialized HTML. Readability extracts content but does not sanitize it.
      const article = new Readability(copy, {serializer: node => node}).parse();
      if (!article || article.length < 80) return false;
      const {title, byline, siteName, publishedTime, content} = article;
      // Publishers may supply the same author as metadata and as a leading paragraph.
      const lead = content.querySelector('p');
      if (byline && lead?.textContent.trim() === byline) lead.remove();
      // A detached copy has no layout for innerText to follow. Mark block and line edges in a second copy,
      // after folding the source's own wrapping, so words split by inline tags stay whole.
      const spoken = content.cloneNode(true);
      const texts = document.createTreeWalker(spoken, NodeFilter.SHOW_TEXT);
      while (texts.nextNode()) {
        const node = texts.currentNode;
        if (!node.parentElement.closest('pre')) node.data = node.data.replace(/[ \t\r\n\f]+/g, ' ');
      }
      spoken.querySelectorAll('address,article,aside,blockquote,br,caption,dd,details,div,dl,dt,figcaption,figure,' +
        'footer,h1,h2,h3,h4,h5,h6,header,hr,li,main,ol,p,pre,section,summary,table,td,th,tr,ul').forEach(node => {
        node.before('\n');
        node.after('\n');
      });
      const text = spoken.textContent.replace(/\s*\n\s*/g, '\n').trim();
      const speech = [title, byline, text].filter(Boolean).join('\n');
      if (speaking) return speech;

      const body = document.createElement('body');
      const header = document.createElement('header');
      body.append(header);
      function line(tag, text) {
        if (!text) return;
        const node = document.createElement(tag);
        node.textContent = text;
        header.append(node);
      }
      line('small', siteName || location.hostname);
      line('h1', title);
      line('p', byline);
      const date = new Date(publishedTime);
      const minutes = Math.max(1, Math.ceil(text.split(/\s+/).length / 220));
      line('div', [publishedTime && !isNaN(date) && date.toLocaleDateString(undefined,
        {year:'numeric',month:'long',day:'numeric'}), minutes + ' min read'].filter(Boolean).join(' · '));

      // Construct only passive HTML. Never adopt custom elements, handlers or active URLs.
      const allowed = new Set(('p div article section h1 h2 h3 h4 h5 h6 blockquote pre code em strong b i u ' +
        's sup sub br hr span ul ol li dl dt dd table caption thead tbody tfoot tr th td figure figcaption a img').split(' '));
      const cell = ['rowspan', 'colspan', 'scope'];
      const structure = {td:cell, th:cell, ol:['start', 'reversed', 'type'], li:['value']};
      function append(node, parent) {
        if (node.nodeType === Node.TEXT_NODE) { parent.append(node.data); return; }
        if (node.nodeType !== Node.ELEMENT_NODE || node.matches('script,style,iframe,object,svg,math,template')) return;
        const tag = node.localName;
        let target = parent;
        if (allowed.has(tag)) {
          target = document.createElement(tag);
          for (const name of structure[tag] || []) {
            if (node.hasAttribute(name)) target.setAttribute(name, node.getAttribute(name));
          }
          if (tag === 'a' || tag === 'img') {
            const attr = tag === 'a' ? 'href' : 'src';
            const url = webURL(node.getAttribute(attr));
            if (url) {
              // Setting src can start a request immediately. Never import a policy
              // that might disclose more than the document would on its own.
              if (node.referrerPolicy) target.referrerPolicy = 'no-referrer';
              if (tag === 'a' && node.matches('[rel~="noreferrer" i]')) target.rel = 'noreferrer';
              target.setAttribute(attr, url);
            }
            if (tag === 'img') target.alt = node.getAttribute('alt') || '';
          }
          parent.append(target);
        }
        for (const child of node.childNodes) append(child, target);
      }
      append(content, body);

      const x = scrollX, y = scrollY;
      const disabled = Array.from(document.styleSheets).filter(sheet => !sheet.disabled);
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(`html{background:var(--paper);color:var(--ink);color-scheme:light dark}
        body{font:var(--size)/1.65 var(--face);max-width:38em;margin:0 auto;padding:calc(32px + var(--top)) calc(20px + var(--right)) 140px calc(20px + var(--left));
          overflow-wrap:anywhere;-webkit-text-size-adjust:100%}
        header{margin-bottom:2em}header small{font:600 .75em system-ui;letter-spacing:.09em}
        h1{font-size:1.85em;line-height:1.13;letter-spacing:-.025em;margin:.4em 0}
        header p{margin:0}header div{font:.8em/1.6 system-ui;opacity:.75}
        img,figure,table{max-width:100%;height:auto;margin-inline:0}
        a{color:inherit;text-underline-offset:.15em}pre,table{display:block;overflow:auto}`);
      const style = sheet.cssRules[0].style;
      function apply({paper='Canvas',ink='CanvasText',size=19,face='ui-serif,Georgia,serif',family,left=0,right=0,topInset=0} = {}) {
        const anchor = scrollY > 0 ? document.elementFromPoint(innerWidth / 2, innerHeight / 3) : null;
        const top = anchor?.getBoundingClientRect().top;
        style.setProperty('--left', left + 'px');
        style.setProperty('--right', right + 'px');
        style.setProperty('--top', topInset + 'px');
        style.setProperty('--paper', paper);
        style.setProperty('--ink', ink);
        style.setProperty('--size', size + 'px');
        // A device family is one literal name, even when it contains commas or quotes.
        style.setProperty('--face', family ? `"${CSS.escape(family)}", ${face}` : face);
        if (body.contains(anchor)) scrollBy({top:anchor.getBoundingClientRect().top - top,behavior:'instant'});
      }
      apply(typeof appearance === 'undefined' ? undefined : appearance);
      globalThis.__xenonReader = {body:document.body, adopted:[...document.adoptedStyleSheets], disabled, x, y, apply, speech};
      disabled.forEach(sheet => sheet.disabled = true);
      document.adoptedStyleSheets = [sheet];
      document.body.replaceWith(body);
      scrollTo({top:0,left:0,behavior:'instant'});
      return true;
    })()
    """# }

    /// Answers the page's next texts to translate, each as a number to hand its translation back under and the
    /// text. It starts with the page as it is and goes on to whatever the page adds; none left answers empty.
    public static let textsToTranslate = #"""
    (globalThis.__xenonTranslation ??= (() => {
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
    """#

    /// Puts translations in the page. `answers` is the numbers `textsToTranslate` gave, each with its translation.
    /// Answers how many it applied: none when the page replaced every text in the meantime.
    public static let putTranslations = "globalThis.__xenonTranslation?.put(answers) ?? 0"

    /// Puts the page's own text back and stops looking for more to translate.
    public static let endTranslation = "globalThis.__xenonTranslation?.stop()"

    /// The page's own scrollers around a field, nearest first. A fixed box moves with no scroller outside it.
    private static let scrollers = #"""
    const scrollers = field => {
      const found = [];
      for (let node = field; node && getComputedStyle(node).position !== 'fixed';) {
        node = node.assignedSlot ?? node.parentElement ?? node.getRootNode().host;
        if (node && node !== document.scrollingElement && getComputedStyle(node).overflowY !== 'visible') found.push(node);
      }
      return found;
    };
    // One laid out from its end counts back from zero.
    const backwards = node => node.scrollTop < 0 || getComputedStyle(node).flexDirection === 'column-reverse';
    // The scroller that can bring a field up, given room at its end.
    const roomy = field => scrollers(field).find(node => /auto|scroll/.test(getComputedStyle(node).overflowY) && !backwards(node));
    """#

    /// Moves the page's scrollers over a third of a second. `aim` calls `move` with each scroller and how far it still
    /// has to go, and is asked again each frame, as the page can lay itself out again on the way.
    ///
    /// A smooth scroll of WebKit's stops short on screen when the page changes under it, and the page is not told. Two
    /// at once would undo each other, so the latest takes over. A page can run its own scroll to the field at the same
    /// time, and may stop short. It writes before the observer answers, so what it wrote is put back before the frame
    /// is drawn, and until it has stopped writing. A touch ends the glide. Answers how it ended.
    private static let glide = #"""
    // Answers once a frame, before it is drawn, with what every scroller around the node leaves of it.
    const drawn = node => new Promise(done => new IntersectionObserver(([entry], watch) => {
      watch.disconnect();
      done(entry);
    }).observe(node));
    const glide = async (field, wanted, aim) => {
      const mine = globalThis.__xenonGlide = {field}, placed = new Map(), begun = performance.now();
      const drop = () => { mine.touched = true; };
      addEventListener('touchstart', drop, {capture: true, once: true, passive: true});
      let spent = matchMedia('(prefers-reduced-motion: reduce)').matches ? 350 : 0, last = begun;
      // `left` is how much of the way is still to go.
      for (let left = 1, calm = 0; calm < 4 && !mine.touched && globalThis.__xenonGlide === mine && wanted()
           && (left > 0 || performance.now() - begun < 1500);) {
        const now = performance.now();
        // The page's own layout can hold a frame up. The glide waits for it rather than skip ahead, for a second, and
        // then takes the rest in one step.
        spent += now - begun > 1000 ? 350 : Math.min(34, now - last);
        last = now;
        const rest = Math.max(0, 1 - spent / 350) ** 3;
        let moved = false;
        for (const [node, top] of placed) {
          if (Math.abs(node.scrollTop - top) <= 1) continue;
          node.scrollTo({top, behavior: 'instant'});
          moved = true;
        }
        aim((node, way) => {
          node.scrollBy({top: left > 0 ? way * (1 - rest / left) : way, behavior: 'instant'});
          placed.set(node, node.scrollTop);
        });
        left = rest;
        calm = rest > 0 || moved ? 0 : calm + 1;
        await drawn(field);
      }
      removeEventListener('touchstart', drop, {capture: true});
      if (globalThis.__xenonGlide !== mine) return 'replaced';
      globalThis.__xenonGlide = null;
      return mine.touched ? 'touched' : 'done';
    };
    """#

    /// Tells the app, as a field takes focus, whether its page asks to shrink for the keyboard and scrolls only inside.
    /// WebKit shrinks such a page at once, which cuts the field off before the keyboard is there, and centres the page
    /// anew. It is kept at its full height instead, and `revealField` makes the room. The field can keep the page's focus
    /// while the keyboard is away, so this stands until a field elsewhere takes it.
    public static let reportField = #"""
    addEventListener('focusin', event => {
      \#(scrollers)
      const root = document.scrollingElement, shell = globalThis.__xenonShell;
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
    });
    """#

    /// Reveals the field being typed in once the keyboard is up, if the page left it out of sight. With `rising`
    /// the keyboard is on its way to leave `visible` of a page that `reportField` keeps at its full height, and the
    /// field is brought up with it.
    ///
    /// WebKit reveals a field against the page as it was when the keyboard began to rise. A page that shrinks for
    /// the keyboard after that clips the field out of its own scroller. A page that measures the keyboard while
    /// WebKit holds it scrolled past its end finds none, and is told to measure again. A field in sight stays where
    /// it is, and one inside a frame is left to WebKit.
    public static let revealField = #"""
    \#(scrollers)
    \#(glide)
    const focused = () => {
      let field = document.activeElement;
      while (field?.shadowRoot?.activeElement) field = field.shadowRoot.activeElement;
      return field;
    };
    const field = focused(), shell = globalThis.__xenonShell;
    // As much room as the keyboard covers of the scroller.
    const fit = () => {
      const covered = shell.room.parentNode.getBoundingClientRect().bottom - shell.visible;
      shell.room.style.cssText = `flex:none;height:${Math.max(0, covered)}px`;
    };
    if (!field || field === document.body || field.localName === 'iframe') return;
    if (rising) {
      const node = shell && roomy(field);
      if (!node) return;
      shell.visible = visible;
      shell.room ??= document.createElement('div');
      if (shell.room.parentNode !== node) node.append(shell.room);
      fit();
      // The one on its way takes aim at the new edge.
      if (shell.rising === field) return;
      shell.rising = field;
    }
    const view = () => shell?.room ? {offsetTop: 0, height: shell.visible} : visualViewport;
    // WebKit is still scrolling as the keyboard arrives, and a page can lay itself out again some time later.
    const settled = async () => {
      for (let last, tries = 0; tries < 8; tries++) {
        const now = [visualViewport.height, visualViewport.offsetTop, field.getBoundingClientRect().top].join();
        if (now === last) return;
        last = now;
        await new Promise(done => setTimeout(done, 150));
      }
    };
    // The observer knows what every scroller around the field clips, and not what the keyboard covers.
    // Of an editor taller than a line or two, a part in sight is enough. A field kept off to the side is one the
    // page never shows.
    const hidden = async () => {
      const {boundingClientRect: box, intersectionRect: seen} = await drawn(field), {offsetTop: top, height} = view();
      return box.right > 0 && box.left < innerWidth &&
        Math.min(seen.bottom, top + height) - Math.max(seen.top, top) < Math.min(box.height, 60) - 1;
    };
    // The document's own scroll is WebKit's, and moving it would cut the page's measure of the keyboard short again.
    const reveal = () => glide(field, () => focused() === field, move => {
      if (shell?.room?.isConnected) fit();
      // The nearest scroller with room centres the field. `ahead` is what it still brings, and one around it moves
      // only for a field that would even then be out of sight.
      const box = field.getBoundingClientRect(), half = box.height / 2, {offsetTop, height} = view();
      let ahead = 0, centred = false;
      for (const node of scrollers(field)) {
        const frame = node.getBoundingClientRect(), end = Math.max(0, node.scrollHeight - node.clientHeight);
        const top = Math.max(frame.top, offsetTop), bottom = Math.min(frame.bottom, offsetTop + height);
        const middle = box.top + half - ahead;
        const aim = centred ? Math.max(top + half, Math.min(bottom - half, middle)) : (top + bottom) / 2;
        centred ||= end > 0;
        // A scroller that is itself out of sight holds the field at its near edge until the one around it moves.
        const place = Math.max(frame.top + half, Math.min(frame.bottom - half, aim));
        const [low, high] = backwards(node) ? [-end, 0] : [0, end];
        const way = Math.max(low, Math.min(high, node.scrollTop + middle - place)) - node.scrollTop;
        ahead += way;
        move(node, way);
      }
    });
    if (rising) {
      if (await hidden()) await reveal();
      if (shell.rising === field) shell.rising = null;
      return;
    }
    // The page can measure before WebKit is done, and lay itself out again after the field is revealed.
    // A touch meanwhile leaves the page to its reader.
    let touched = false;
    addEventListener('touchstart', () => { touched = true; }, {capture: true, once: true, passive: true});
    for (let tries = 0; tries < 5; tries++) {
      await settled();
      if (touched || focused() !== field || !await hidden()) return;
      visualViewport.dispatchEvent(new Event('resize'));
      if (await hidden() && await reveal() !== 'done') return;
    }
    """#

    /// Brings a page that `revealField` made room in back down as the keyboard leaves, and takes the room away. The page
    /// stays as far down as it reaches without it.
    public static let lowerField = #"""
    \#(glide)
    const shell = globalThis.__xenonShell, room = shell?.room, node = room?.parentNode;
    if (!node) return;
    shell.rising = null;
    if (await glide(room, () => room.parentNode === node, move => {
      const end = Math.max(0, node.scrollHeight - node.clientHeight - room.offsetHeight);
      move(node, Math.min(0, end - node.scrollTop));
    }) === 'replaced') return;
    room.remove();
    shell.room = null;
    """#
}
