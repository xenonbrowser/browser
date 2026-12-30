import Testing
import WebKit
@testable import XenonCore

/// The page tools are scripts, so they are run in a page.
@MainActor @Suite("Page tools")
struct PageToolsTests {
    private final class Loading: NSObject, WKNavigationDelegate {
        var finished: CheckedContinuation<Void, Never>?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finished?.resume()
            finished = nil
        }
    }

    private func page(_ html: String) async -> WKWebView {
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let loading = Loading()
        view.navigationDelegate = loading
        await withCheckedContinuation {
            loading.finished = $0
            view.loadHTMLString(html, baseURL: nil)
        }
        return view
    }

    @discardableResult
    private func run(_ script: String, in view: WKWebView, with arguments: [String: Any] = [:]) async throws -> Any? {
        try await view.callAsyncJavaScript("return " + script, arguments: arguments, contentWorld: .defaultClient)
    }

    private func reader(in source: WKWebView, appearance: [String: String] = [:]) async throws -> WKWebView {
        let article = try #require(try await run(PageTools.reader, in: source) as? [String: String])
        let html = try #require(article["html"])
        let view = await page(html)
        try await run(PageTools.readerAppearance, in: view, with: ["appearance": appearance])
        return view
    }

    @Test func theReaderShowsAnArticleSplitAcrossBlocksWithItsHeadlineAndWithoutWhatHangsAroundIt() async throws {
        let prose = "A sentence of the story, long enough to count, with a comma or two, and a little more after. "
        let view = await page("""
        <meta property="og:site_name" content="The Review">
        <meta property="article:published_time" content="2024-02-12T12:00:00Z">
        <title>The Site</title><header><h1>The headline</h1>
        <div class="byline"><time>Today</time><button>Save</button><span class="byline-name">A. Writer</span></div>
        </header>
        <nav><a href="/">Home</a> <a href="/news">News</a></nav>
        <main><div><p>First part. \(prose)</p><div class="share-bar"><a href="/x">Share this story</a></div>
        <p>\(prose)</p></div>
        <div><p>Second part. \(prose)</p><p>\(prose)</p>
        <ul class="more"><li><a href="/a">Another story to read</a></li><li><a href="/b">One more story</a></li></ul>
        </div></main>
        <aside><a href="/latest">Latest news</a></aside>
        <div class="comments"><p>First comment</p></div>
        """)
        try await installReader(in: view)
        let speech = try #require(try await run(PageTools.articleText, in: view) as? String)
        #expect(speech.contains("First part.") && speech.contains("Second part."))
        #expect(try await run("document.querySelector('nav') !== null", in: view) as? Bool == true)
        let rendered = try await reader(in: view)
        let shown = try #require(try await run("document.body.innerText", in: rendered) as? String)
        for kept in ["The headline", "A. Writer", "First part.", "Second part."] { #expect(shown.contains(kept)) }
        for detail in ["The Review", "2024", "1 min read"] { #expect(shown.contains(detail)) }
        for gone in ["Share this story", "Another story to read", "Home", "Save", "Latest news", "First comment"] {
            #expect(!shown.contains(gone))
            #expect(!speech.contains(gone))
        }
    }

    @Test func listeningReadsTextDirectlyInsideAnArticleFragment() async throws {
        let view = await page("""
        <template>Follow   the path across the bridge and up the hill until you reach the gate at the top.</template>
        """)
        // Supply the extracted fragment at the Readability boundary, before Reader folds whitespace.
        try await run("""
        void (globalThis.Readability = class {
          parse() {
            const content = document.querySelector('template').content;
            return {content, length: content.textContent.length};
          }
        })
        """, in: view)
        let speech = try await run(PageTools.articleText, in: view) as? String
        #expect(speech == "Follow the path across the bridge and up the hill until you reach the gate at the top.")
    }

    @Test func listeningKeepsBlocksAndLinesApartAndSplitWordsWhole() async throws {
        let view = await page("""
        <title>Crossing the pass</title><article><h1>Crossing the pass</h1>\
        <p>The route turns towards the river, then climbs
        past the village to the foot of the moun<b>tain</b>.</p><p>Rest at the hut.<button>Save</button></p>\
        <h2>What to pack</h2><ul><li>Rope</li><li>Lamp</li></ul>\
        <p>Hut Road<br>North Gate</p><pre>Dawn: leave
        Noon: rest</pre><table><tr><td>Climb</td><td>Five miles</td></tr></table></article>
        """)
        try await installReader(in: view)
        let expected = """
        Crossing the pass
        The route turns towards the river, then climbs past the village to the foot of the mountain.
        Rest at the hut.
        What to pack
        Rope
        Lamp
        Hut Road
        North Gate
        Dawn: leave
        Noon: rest
        Climb
        Five miles
        """
        #expect(try await run(PageTools.articleText, in: view) as? String == expected)
        let article = try #require(try await run(PageTools.reader, in: view) as? [String: String])
        #expect(article["speech"] == expected)
    }

    @Test func readerTreatsAnInstalledFamilyAsOneNameAndRestoresThePreset() async throws {
        let source = await page("""
        <article><h1>Crossing the pass</h1>
        <p>The route turns towards the river, then climbs past the village to the foot of the mountain.</p></article>
        """)
        try await installReader(in: source)
        let appearance = ["family": "Ink, Paper"]
        let view = try await reader(in: source, appearance: appearance)
        let face = "getComputedStyle(document.body).fontFamily"
        let installed = try #require(try await run(face, in: view) as? String)
        #expect(installed.hasPrefix(#""Ink, Paper", ui-serif"#))
        try await run(PageTools.readerAppearance, in: view, with: ["appearance": ["face": "ui-monospace, monospace"]])
        #expect(try await run(face, in: view) as? String == "ui-monospace, monospace")
    }

    @Test func readerPreservesNumberingAndMergedCells() async throws {
        let source = await page("""
        <article><h1>Crossing the pass</h1>
        <p>The route turns towards the river, then climbs past the village to the foot of the mountain.</p>
        <ol start="4"><li>Cross the river.</li><li value="8">Turn at the gate.</li></ol>
        <table><caption>Route lengths</caption>
        <tr><th rowspan="2">North</th><th colspan="2">Distance</th></tr>
        <tr><td>Five miles</td><td>Eight kilometers</td></tr></table></article>
        """)
        try await installReader(in: source)
        let view = try await reader(in: source)
        let structure = """
        [document.querySelector('ol').start, document.querySelector('li:last-child').value,
         document.querySelector('th').rowSpan, document.querySelector('th:last-child').colSpan]
        """
        #expect(try await run(structure, in: view) as? [Int] == [4, 8, 2, 2])
    }

    @Test func readerKeepsResponsiveImagesPassiveAndLeavesTheArticleIntact() async throws {
        let source = await page("""
        <meta http-equiv="Content-Security-Policy" content="img-src 'none'">
        <base href="https://example.test/trail/">
        <article><h1>Crossing the pass</h1>
        <p>The route turns towards the river, then climbs past the village to the foot of the mountain.</p>
        <img loading="lazy" srcset="river.jpg 640w" alt="River" onload="void 0">
        <picture><source media="not all" srcset="winter.jpg">
          <source srcset="/pass.jpg 1x"><img alt="Pass" referrerpolicy="no-referrer" onerror="void 0"></picture>
        <img srcset="data:image/png,invalid 1x" src="village.jpg" alt="Village">
        <a href="map" rel="external noreferrer"><img src="bridge.jpg" alt="Bridge"></a>
        <img srcset="file:///private.png 1x" alt="Blocked">
        </article>
        """)
        try await installReader(in: source)
        let original = try #require(try await run("document.body.innerHTML", in: source) as? String)
        let view = try await reader(in: source)
        let images = try await run("[...document.images].map(img => [img.alt, img.src])", in: view) as? [[String]]
        #expect(images == [
            ["River", "https://example.test/trail/river.jpg"], ["Pass", "https://example.test/pass.jpg"],
            ["Village", "https://example.test/trail/village.jpg"], ["Bridge", "https://example.test/trail/bridge.jpg"],
            ["Blocked", ""]
        ])
        #expect(try await run("document.images[1].referrerPolicy", in: view) as? String == "no-referrer")
        let active = "!!document.body.querySelector('picture, source, [srcset], [onload], [onerror]')"
        #expect(try await run(active, in: view) as? Bool == false)
        #expect(try await run("document.body.innerHTML", in: source) as? String == original)
    }

    private func installReader(in view: WKWebView) async throws {
        let source = try PageTools.readerSource(in: resources(for: "@mozilla/readability"))
        _ = try await view.evaluateJavaScript(source, contentWorld: .defaultClient)
    }

    private func resources(for package: String) throws -> URL {
        #if SWIFT_PACKAGE
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return root.appending(path: "node_modules/\(package)")
        #else
        return try #require(Bundle.main.resourceURL)
        #endif
    }

    private func enableDarkPage(in view: WKWebView) async throws {
        let file = try resources(for: "darkreader").appending(path: "darkreader.js")
        let engine = try String(contentsOf: file, encoding: .utf8)
        // Dark Reader themes a page's own styles only while it is visible, as a tab on screen is.
        // This view has no window, so tell the script's isolated world that it is shown.
        try await run("void Object.defineProperty(document, 'hidden', {get: () => false})", in: view)
        #expect(try await run(PageTools.darkPage(engine: engine) + "(true)", in: view) as? Bool == true)
    }

    @Test(arguments: [
        ("<style>:root{color-scheme:dark}</style>", true),
        ("<meta name='color-scheme' content='dark'>", true),
        ("<style>:root{color-scheme:light}</style><meta name='color-scheme' content='dark'>", false),
        ("<meta name='color-scheme' content='light'>", false),
    ])
    func aPageIsDarkByItsComputedSchemeOrElseItsMetaTag(_ head: String, _ dark: Bool) async throws {
        let view = await page("<!doctype html>\(head)<p>Text</p>")
        // The engine loads only for a page that has to be recoloured.
        try await run("void " + PageTools.darkPage(engine: "") + "(false)", in: view)
        #expect(try await run("__xenonSetDark.authorDark()", in: view) as? Bool == dark)
    }

    @Test func recolouringAPageDoesNotMakeItDarkOnItsOwn() async throws {
        let view = await page("<!doctype html><style>body{background:white}</style><p>Text</p>")
        try await enableDarkPage(in: view)
        #expect(try await run("getComputedStyle(document.documentElement).colorScheme", in: view) as? String == "dark")
        #expect(try await run("__xenonSetDark.authorDark()", in: view) as? Bool == false)
    }

    /// Each check restyles the whole page, so a site that adds hundreds of stylesheets must not get one for each.
    @Test(.timeLimit(.minutes(1))) func aPageThatKeepsAddingStylesIsCheckedOnceAFrameAndRestsAfterACostlyCheck() async throws {
        let view = await page("<!doctype html><p>Text</p>")
        let engine = """
        let on = true;
        globalThis.DarkReader = {isEnabled: () => on, enable() { on = true; }, disable() { on = false; }, setFetchMethod() {}};
        """
        try await run("void " + PageTools.darkPage(engine: engine) + "(true)", in: view)
        let checks = try await view.callAsyncJavaScript("""
        // Hold the frames and the clock. A check takes 20 ms.
        let count = 0, clock = 1000, frames = [];
        const computed = getComputedStyle;
        window.getComputedStyle = node => { count++; clock += 20; return computed(node); };
        window.requestAnimationFrame = callback => frames.push(callback);
        performance.now = () => clock;
        const draw = () => { frames.splice(0).forEach(callback => callback(clock)); return count; };
        const add = async css => {
          const style = document.createElement('style');
          style.textContent = css;
          await new Promise(loaded => { style.onload = loaded; document.head.append(style); });
        };
        for (let i = 0; i < 30; i++) await add(`.part${i} { color: red }`);
        const burst = [count, draw()];
        await add(':root { color-scheme: dark }');
        const resting = draw();
        clock += 1000;
        return [...burst, resting, draw(), Number(DarkReader.isEnabled())];
        """, contentWorld: .defaultClient)
        #expect(checks as? [Int] == [0, 1, 1, 2, 0], "The last style, added during the rest, still counts")
    }

    @Test func aDarkPageKeepsPicturesAndThePagesOwnFilters() async throws {
        let red = "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='90' height='60'%3E"
            + "%3Crect width='90' height='60' fill='red'/%3E%3C/svg%3E"
        let view = await page("""
        <style>body{background:white} #plain{filter:grayscale(1)}</style>
        <img id="plain" src="\(red)"><picture><img src="\(red)"></picture>
        """)
        try await enableDarkPage(in: view)
        try await run("document.body.appendChild(document.querySelector('picture img').cloneNode()).decode()", in: view)
        let filters = """
        [document.documentElement, document.body, ...document.images].map(e => getComputedStyle(e).filter)
        """
        #expect(try await run(filters, in: view) as? [String] == ["none", "none", "grayscale(1)", "none", "none"])
        #expect(try await run("getComputedStyle(document.body).backgroundColor", in: view) as? String == "rgb(24, 26, 27)")
    }

    @Test func darkPagesKeepGoldTextClippedAndDarkenShoppingControls() async throws {
        let view = await page("""
        <style>
          html, body, button { color:#222; background:linear-gradient(white,#f2f2f2) no-repeat padding-box }
          section { background:#012 }
          h2 { color:transparent; background:linear-gradient(#fffff4,#fdf195 59%,#d6bd5b) no-repeat padding-box;
               -webkit-background-clip:text; -webkit-text-fill-color:transparent }
          span { color:white; -webkit-text-fill-color:white }
          aside { background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg'/%3E") }
        </style>
        <section><h2>Gifts <span>made easy</span></h2></section><button>Relevancy</button><aside></aside>
        """)
        let paint = """
        ['h2', 'aside', 'button', 'body'].map(tag => getComputedStyle(document.querySelector(tag)).backgroundImage)
        """
        let original = try #require(try await run(paint, in: view) as? [String])
        try await enableDarkPage(in: view)
        let themed = try #require(try await run(paint, in: view) as? [String])
        #expect(try await run("getComputedStyle(document.querySelector('h2')).backgroundClip", in: view) as? String == "text")
        #expect(themed.prefix(2) == original.prefix(2), "Keep the gold lettering and the product photo")
        let contrast = """
        ['button', 'body'].every(tag => {
          const style = getComputedStyle(document.querySelector(tag));
          const stops = [...style.backgroundImage.matchAll(/rgb[(]([0-9]+),/g)];
          return stops.length === 2 && stops.every(stop => Number(stop[1]) < 100)
            && Number(style.color.match(/[0-9]+/)[0]) > 180;
        })
        """
        #expect(try await run(contrast, in: view) as? Bool == true, "Light text needs dark control and grid gradients")
        try await run("__xenonSetDark(false)", in: view)
        #expect(try await run(paint, in: view) as? [String] == original)
    }

    /// A dark page of components that adopt one shared stylesheet one after another, as they load.
    private func darkComponentsSharingAStylesheet() async throws -> WKWebView {
        let view = await page(String(repeating: "<div><template shadowrootmode='open'><p>Part</p></template></div>", count: 6))
        try await enableDarkPage(in: view)
        _ = try await view.callAsyncJavaScript("""
        globalThis.shared = new CSSStyleSheet();
        shared.replaceSync('p { color: black; background-color: white }');
        for (const host of document.querySelectorAll('div')) {
          host.shadowRoot.adoptedStyleSheets = [shared];
          await new Promise(next => setTimeout(next));
        }
        """, contentWorld: .page)
        return view
    }

    private let componentBackgrounds = """
    return [...new Set([...document.querySelectorAll('div')]
      .map(host => getComputedStyle(host.shadowRoot.querySelector('p')).backgroundColor))]
    """

    @Test(.timeLimit(.minutes(1))) func componentsThatShareAStylesheetShareItsDarkCopy() async throws {
        let view = try await darkComponentsSharingAStylesheet()
        #expect(try await view.callAsyncJavaScript(componentBackgrounds, contentWorld: .page) as? [String] == ["rgb(24, 26, 27)"])
        let copies = """
        return new Set([...document.querySelectorAll('div')]
          .flatMap(host => [...host.shadowRoot.adoptedStyleSheets]).filter(sheet => sheet !== shared)).size
        """
        #expect(try await view.callAsyncJavaScript(copies, contentWorld: .page) as? Int == 1,
                "A copy for each component costs a page with a thousand of them gigabytes")
    }

    @Test(.timeLimit(.minutes(1))) func aChangeToASharedStylesheetReachesEveryDarkComponent() async throws {
        let view = try await darkComponentsSharingAStylesheet()
        // The rule count stays the same, so only the change itself says the dark copy is out of date.
        _ = try await view.callAsyncJavaScript("""
        shared.cssRules[0].style.setProperty('background-color', 'rgb(0, 0, 90)');
        await new Promise(next => setTimeout(next));
        """, contentWorld: .page)
        #expect(try await view.callAsyncJavaScript(componentBackgrounds, contentWorld: .page) as? [String] == ["rgb(0, 0, 72)"])
    }

    @Test(.timeLimit(.minutes(1))) func aFieldInAScrollerBelowTheFoldOfAnotherIsRevealed() async throws {
        let view = await page("""
        <style>body{margin:0;overflow:hidden} div{overflow-y:auto} p{height:900px;margin:0} input{display:block}</style>
        <div id="outer" style="height:100vh"><p></p>
        <div id="inner" style="height:300px"><p></p><input><p></p></div><p></p></div>
        """)
        try await run("document.querySelector('input').focus({preventScroll: true})", in: view)
        _ = try await view.callAsyncJavaScript(PageTools.revealField, arguments: ["rising": false], contentWorld: .defaultClient)
        let shown = """
        (() => {
          const box = document.querySelector('input').getBoundingClientRect(), frame = inner.getBoundingClientRect();
          return box.top >= Math.max(frame.top, 0) && box.bottom <= Math.min(frame.bottom, innerHeight);
        })()
        """
        #expect(try await run(shown, in: view) as? Bool == true)
    }

    @Test(.timeLimit(.minutes(1))) func aFieldItsOwnScrollerCanRevealMovesNothingAroundIt() async throws {
        let view = await page("""
        <style>body{margin:0;overflow:hidden} div{overflow-y:auto} p{height:900px;margin:0} input{display:block}</style>
        <div id="outer" style="height:100vh"><div id="inner" style="height:300px;margin-top:250px"><p></p><input><p></p></div><p></p></div>
        """)
        try await run("void outer.addEventListener('scroll', () => outer.title = 'moved')", in: view)
        try await run("document.querySelector('input').focus({preventScroll: true})", in: view)
        _ = try await view.callAsyncJavaScript(PageTools.revealField, arguments: ["rising": false], contentWorld: .defaultClient)
        #expect(try await run("[inner.scrollTop > 0, outer.title]", in: view) as? [AnyHashable] == [true, ""])
    }

    private final class FocusReports: NSObject, WKScriptMessageHandler {
        var inside: [Bool] = []

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            inside.append(message.body as? Bool ?? false)
        }
    }

    @Test func fieldFocusBeforeTheScrollingElementExistsLeavesTheViewportAlone() async throws {
        let view = await page("<meta name=viewport content='interactive-widget=resizes-content'><input>")
        let reports = FocusReports()
        view.configuration.userContentController.add(reports, contentWorld: .defaultClient, name: "xenonField")
        try await run(PageTools.reportField, in: view)
        let result = try await view.callAsyncJavaScript("""
            Object.defineProperty(document, 'scrollingElement', {value: null});
            const errors = [];
            addEventListener('error', event => errors.push(event.message));
            document.querySelector('input').dispatchEvent(new FocusEvent('focusin', {bubbles: true}));
            return [document.querySelector('meta').content, ...errors];
            """, contentWorld: .defaultClient)
        #expect(result as? [String] == ["interactive-widget=resizes-content"])
        #expect(reports.inside.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aPageThatShrinksForTheKeyboardIsKeptWholeAndGivenItsOwnSayBack() async throws {
        let view = await page("""
        <!doctype html><meta name="viewport" content="width=device-width,interactive-widget=resizes-content">
        <style>html,body{margin:0;height:100%;overflow:hidden}#shell{height:100%;overflow-y:auto} input{display:block;height:40px;margin:0;border:0;padding:0}</style>
        <div id="shell"><div style="height:500px"></div><input></div>
        """)
        let reports = FocusReports()
        view.configuration.userContentController.add(reports, contentWorld: .defaultClient, name: "xenonField")
        try await run(PageTools.reportField, in: view)
        try await run("document.querySelector('input').focus({preventScroll: true})", in: view)
        #expect(reports.inside == [true])
        let state = "[document.querySelector('meta').content.split('=').pop(), shell.childElementCount, Math.round(document.querySelector('input').getBoundingClientRect().top)]"
        #expect(try await run(state, in: view) as? [AnyHashable] == ["resizes-visual", 2, 500])
        _ = try await view.callAsyncJavaScript(PageTools.revealField, arguments: ["rising": true, "visible": 300], contentWorld: .defaultClient)
        #expect(try await run(state, in: view) as? [AnyHashable] == ["resizes-visual", 3, 260])
        _ = try await view.callAsyncJavaScript(PageTools.lowerField, contentWorld: .defaultClient)
        #expect(try await run(state, in: view) as? [AnyHashable] == ["resizes-visual", 2, 500])
        try await run("(shell.insertAdjacentHTML('afterend', '<input id=other style=position:fixed>'), other.focus({preventScroll: true}))", in: view)
        #expect(reports.inside == [true, false])
        #expect(try await run("document.querySelector('meta').content.split('=').pop()", in: view) as? String == "resizes-content")
    }

    @Test(.timeLimit(.minutes(1))) func aPageThatDrawsFewFramesStillBringsItsFieldAllTheWayUp() async throws {
        let view = await page("""
        <!doctype html><style>html,body{margin:0;height:100%;overflow:hidden}#shell{height:100%;overflow-y:auto} input{display:block;height:40px;margin:0;border:0;padding:0}</style>
        <div id="shell"><div style="height:500px"></div><input></div>
        """)
        try await run("document.querySelector('input').focus({preventScroll: true})", in: view)
        // Half a second passes each time the glide looks at its clock.
        let slow = "let time = 0; performance.now = () => time += 500; globalThis.__xenonShell = {};"
        _ = try await view.callAsyncJavaScript(slow + PageTools.revealField, arguments: ["rising": true, "visible": 300], contentWorld: .defaultClient)
        #expect(try await run("Math.round(document.querySelector('input').getBoundingClientRect().top)", in: view) as? Int == 260)
    }

    /// Raises the field for the keyboard on a page that takes 120 ms to draw a frame, and scrolls its field to 380
    /// by itself for `frames` of them. The reader touches the page at frame `touch`. Answers how far the field was
    /// drawn below its highest place, where it was drawn last and the frame at which the glide ended.
    private func raiseFieldOnASlowPage(scrollingFor frames: Int, touchedAt touch: Int = 0) async throws -> [Int] {
        let view = await page("""
        <!doctype html><style>html,body{margin:0;height:100%;overflow:hidden}#shell{height:100%;overflow-y:auto} input{display:block;height:40px;margin:0;border:0;padding:0}</style>
        <div id="shell"><div style="height:500px"></div><input></div>
        """)
        try await run("document.querySelector('input').focus({preventScroll: true})", in: view)
        // A web view that is off screen draws no frames of its own, so the test draws them: the page writes its
        // scroll, the observer answers, and the frame is on screen when the next one starts.
        let result = try await view.callAsyncJavaScript("""
            const field = document.querySelector('input'), shell = document.getElementById('shell');
            let frame = 0, high = Infinity, fell = 0, top;
            const draw = () => {
              top = field.getBoundingClientRect().top;
              high = Math.min(high, top);
              fell = Math.max(fell, top - high);
              if (++frame <= frames) shell.scrollTop = 120 * Math.min(1, frame / 18);
              if (frame === touch) dispatchEvent(new Event('touchstart'));
            };
            performance.now = () => frame * 120;
            globalThis.IntersectionObserver = class {
              constructor(answer) { this.answer = answer; }
              observe(node) {
                draw();
                const box = node.getBoundingClientRect();
                queueMicrotask(() => this.answer([{boundingClientRect: box, intersectionRect: box}], this));
              }
              disconnect() {}
            };
            globalThis.__xenonShell = {};
            await (async () => { \(PageTools.revealField) })();
            const ended = frame;
            do draw(); while (frame < Math.min(frames, ended + 40));
            draw();
            return [fell, top, ended].map(Math.round);
            """, arguments: ["rising": true, "visible": 300, "frames": frames, "touch": touch], contentWorld: .defaultClient)
        return try #require(result as? [Int])
    }

    @Test(.timeLimit(.minutes(1))) func aSlowPagesOwnScrollNeverDropsTheRaisedField() async throws {
        let raised = try await raiseFieldOnASlowPage(scrollingFor: 36)
        #expect(raised[0] == 0)
        #expect(raised[1] == 260)
    }

    /// The page has its field back after 90 frames, or as soon as it is touched.
    @Test(.timeLimit(.minutes(1)), arguments: [(touch: 0, end: 100), (touch: 20, end: 30)])
    func aPageThatNeverStopsScrollingIsLeftAlone(touch: Int, end: Int) async throws {
        let raised = try await raiseFieldOnASlowPage(scrollingFor: 1000, touchedAt: touch)
        #expect(raised[1] == 380)
        #expect(raised[2] < end)
    }

    @Test func translationCoversAllOfAPageAndWhatItAddsUntilItEnds() async throws {
        let view = await page("<p>first</p>" + String(repeating: "<p>middle</p>", count: 1600) + "<p>last</p>")
        // Stands in for the translator: the text in capitals.
        func translate() async throws {
            while let texts = try await run(PageTools.textsToTranslate, in: view) as? [[String]], !texts.isEmpty {
                let applied = try await run(PageTools.putTranslations, in: view,
                                            with: ["answers": texts.map { [$0[0], $0[1].uppercased()] }])
                #expect(applied as? Int == texts.count)
            }
        }
        let paragraph = { (which: String) in "document.querySelector('p:\(which)').textContent" }
        // A batch never answered, as when translation is cut short, is handed out again.
        let unanswered = try await run(PageTools.textsToTranslate, in: view) as? [[String]]
        #expect(try await run(PageTools.textsToTranslate, in: view) as? [[String]] == unanswered)
        try await translate()
        #expect(try await run(paragraph("first-child"), in: view) as? String == "FIRST")
        #expect(try await run(paragraph("last-child"), in: view) as? String == "LAST")

        // Replacing one paragraph must not revisit the other 1,601.
        try await run("""
        (() => {
          globalThis.visits = 0;
          for (const name of ['createTreeWalker', 'createNodeIterator']) {
            const create = document[name].bind(document);
            document[name] = (root, ...args) => {
              if (root === document.body) visits++;
              return create(root, ...args);
            };
          }
          const contains = document.body.contains.bind(document.body);
          document.body.contains = node => { visits++; return contains(node); };
          document.body.lastElementChild.outerHTML = '<p>added</p>';
        })()
        """, in: view)
        try await translate()
        #expect(try await run(paragraph("last-child"), in: view) as? String == "ADDED")

        #expect(try await run("visits", in: view) as? Int == 0)

        // While translation is paused, a live page can add text inside a panel and then remove the panel.
        // Resuming must not visit the queued descendants of discarded panels.
        _ = try await view.callAsyncJavaScript("""
            const panel = document.body.appendChild(document.createElement('section'));
            const child = panel.appendChild(document.createElement('p'));
            child.textContent = 'temporary';
            await Promise.resolve();
            panel.remove();
            await Promise.resolve();
            globalThis.detachedReads = 0;
            Object.defineProperty(child, 'isConnected', { get() { detachedReads++; return false; } });
            """, contentWorld: .defaultClient)
        try await translate()
        #expect(try await run("detachedReads", in: view) as? Int == 0)
        let edit = "document.querySelector('p:first-child').firstChild.nodeValue"
        try await run(edit + " = 'second'", in: view)
        let delayed = try await run(PageTools.textsToTranslate, in: view) as? [[String]] ?? []
        #expect(delayed.map { $0[1] } == ["second"])
        try await run(edit + " = 'latest'", in: view)
        // The page replaced the only text in the batch, so nothing counts as translated yet.
        let applied = try await run(PageTools.putTranslations, in: view, with: ["answers": delayed.map { [$0[0], "SECOND"] }])
        #expect(applied as? Int == 0)
        #expect(try await run(edit, in: view) as? String == "latest")
        try await translate()
        #expect(try await run(edit, in: view) as? String == "LATEST")
        try await run("document.querySelector('p:last-child').firstChild.nodeValue = 'page edit'", in: view)
        try await run(PageTools.endTranslation, in: view)
        #expect(try await run(paragraph("first-child"), in: view) as? String == "latest")
        #expect(try await run(paragraph("last-child"), in: view) as? String == "page edit")
    }
}
