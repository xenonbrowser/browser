import XCTest

final class ViewportUITests: BrowserUITests {
    func testDuoPageResizesOnceOnHalfTurn() throws {
        try checkResize("Half turn", landscape: true) { _, _ in
            try requireDuoCover(orientation: .landscapeRight)
        }
    }

    func testDuoPageResizesOnceOnAddressKeyboard() throws {
        try checkResize("Address keyboard", shortens: true) { _, address in
            XCTAssertTrue(address.isHittable)
            address.tap()
            waitForAddressKeyboard()
            app.keyboards.firstMatch.waitForRest()
        }
    }

    func testDuoPageResizesOnceOnUnfold() throws {
        try checkResize("Unfold") { page, address in
            try setDuoPosture(.open)
            address.waitForFrame { $0.midY < self.windowFrame.midY }
            page.waitForFrame { $0.width > 700 }
        }
    }

    func testDuoPageResizesOnceOnSplitView() throws {
        try checkResize("Split View", open: true) { page, _ in
            openPageMenu()
            chooseMenuItem("Tab Actions", "Open Split View")
            page.waitForFrame { $0.width <= self.windowFrame.width / 2 + 1 }
        }
    }

    private func checkResize(_ name: String, landscape: Bool = false, open: Bool = false, shortens: Bool = false,
                             action: (XCUIElement, XCUIElement) throws -> Void) throws {
        try XCTSkipUnless(simulatorHinge() != nil, "Requires the Duo displays")
        if !landscape { orientation = .portrait }
        if open { fold(to: .pi) }
        configure(["-xenon.address.folded": "Bottom", "-xenon.address.open": "Top",
                   "-xenon.address.startPage": "NO", "-xenon.pill.bottom": "NO",
                   "-xenon.toolbars.clearCamera": "YES", "-xenon.toolbars.clearCamera.open": "YES"])
        let html = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <body style="margin:0;height:3000px;background:#bde;font:17px system-ui">
        <main style="padding:600px 20px">Reading here</main>
        <span id="counts" style="position:fixed;top:100px;left:20px"></span>
        <script>
        let events = 0, sizes = 0, previous;
        function report() {
          const current = [visualViewport.width, visualViewport.height].join('x');
          if (previous && current !== previous) sizes++;
          previous = current;
          document.querySelector('#counts').textContent =
            ['Resizes', events, sizes, Math.round(visualViewport.height)].join(' ');
        }
        addEventListener('resize', () => { events++; report() });
        visualViewport.addEventListener('resize', report);
        onload = () => requestAnimationFrame(() => { scrollTo(0, 400); report() });
        </script>
        """
        let server = try LocalPageFixture(timeout: uiTimeout) { _ in ("text/html", Data(html.utf8)) }
        origin = server
        launchOntoRestoredPage(try server.url(), title: "Viewport")
        if open {
            app.windows.firstMatch.waitForFrame { $0.width > $0.height && $0.height > 600 }
        } else {
            try requireDuoCover(orientation: landscape ? .landscapeLeft : .portrait)
        }
        let page = app.webViews.firstMatch
        let line = page.staticTexts["Reading here"]
        let counter = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Resizes '")).firstMatch
        let address = app.textFields["Address"].firstMatch
        XCTAssertTrue(counter.appears() && address.appears())
        line.waitForFrame { (100...350).contains($0.minY) }
        func counts() throws -> [Int] {
            let values = counter.label.split(separator: " ").dropFirst().compactMap { Int($0) }
            XCTAssertEqual(values.count, 3)
            return values
        }
        address.waitForRest()
        line.waitForRest()
        let before = try counts()
        let y = line.frame.minY
        let width = page.frame.width
        try action(page, address)
        address.waitForRest()
        line.waitForRest()
        if shortens {
            // The limit below also accepts a page that never heard of the keyboard.
            XCTAssertTrue(try settles { try counts()[2] < before[2] },
                          "\(name) left the visible page \(before[2]) points tall: \(counter.label)")
        }
        let changes = zip(try counts(), before).prefix(2).map(-)
        attachScreenshot(named: name)
        XCTAssertEqual(line.frame.minY, y, accuracy: 2, name)
        XCTAssertTrue(changes.allSatisfy { (0...1).contains($0) },
                      "\(name) window resizes and visual viewport changes: \(changes)")
        if abs(page.frame.width - width) > 1 { XCTAssertEqual(changes, [1, 1], name) }
    }

    func testFixedBarsFollowTheCameraWhenTurningTheDuoCover() throws {
        // Exercise a cover launch after another display owned the original session, even on a fresh simulator.
        configure(["-xenon.profilePreferences": #"{ original = { "browser.originalScene.v1" = "previous-display"; }; }"#])
        configure(["-xenon.address.folded": "Bottom", "-xenon.address.open": "Bottom",
                   "-xenon.toolbars.clearCamera": "YES", "-xenon.toolbars.clearCamera.open": "YES",
                   "-xenon.pill.bottom": "NO"])
        let page = try launchOntoReadingFixture(path: "tabbar")
        let address = app.textFields["Address"].firstMatch
        let header = page.buttons["Menu"]
        let footer = page.buttons["Deals"]
        XCTAssertTrue(header.appears() && footer.appears() && address.appears())
        for direction in [UIDeviceOrientation.landscapeLeft, .landscapeRight, .landscapeLeft] {
            try requireDuoCover(orientation: direction)
            let window = windowFrame
            let top = window.minY + (direction == .landscapeLeft ? 82 : 0)
            let clear = settles {
                abs(header.frame.minY - top) <= 1 && footer.frame.maxY <= address.frame.minY
                    && abs(page.frame.width - window.width) <= 1
            }
            attachScreenshot(named: "Cover \(direction.rawValue)")
            XCTAssertTrue(clear, "Expected top \(top), header \(header.frame), footer \(footer.frame), address \(address.frame), page \(page.frame)")
        }
    }

    func testLowWebFieldBottomHidden() throws {
        try checkLowField(hidden: true)
    }

    func testLowWebFieldBottomShown() throws {
        try checkLowField(hidden: false)
    }

    private func checkLowField(hidden: Bool) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Requires the docked iPhone keyboard")
        orientation = .portrait
        configure(["-xenon.address.folded": "Bottom", "-xenon.address.open": "Bottom",
                   "-xenon.pill.buttons": "backForward,handle,share,tabs", "-xenon.pill.overflow": "reload",
                   "-xenon.pill.onRight": "YES", "-xenon.pill.bottom": "NO", "-xenon.pill.fraction": "1"])
        // A real swipe on the taller page tucks the controls at the scroll limit. On a short
        // cover display leave room to tap the field above the address before the keyboard rises.
        let top = hidden ? "120vh" : "min(75vh, calc(100vh - 200px))"
        let html = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <body style="margin:0;height:\(hidden ? 145 : 100)vh">
        <form onsubmit="document.activeElement.blur();return false">
        <input aria-label="Email" autocapitalize="none" style="position:absolute;left:20%;width:60%;height:44px;font-size:18px;top:\(top)">
        </form><p style="position:fixed;top:20vh" id="size"></p>
        <script>function measure(){document.querySelector('#size').textContent='Height '+Math.round(visualViewport.height)}
        visualViewport.addEventListener('resize',measure); measure()</script>
        """
        let server = try LocalPageFixture(timeout: uiTimeout) { _ in ("text/html", Data(html.utf8)) }
        origin = server
        launchOntoRestoredPage(try server.url(), title: "Sign in")
        let page = app.webViews.firstMatch
        let field = page.textFields["Email"]
        XCTAssertTrue(field.appears())
        let tabs = app.buttons["Tabs"].firstMatch
        XCTAssertTrue(tabs.appears())
        let height = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Height '")).firstMatch
        let viewport = height.label
        if hidden {
            page.swipeUp(onceDrawn: height)
            XCTAssertTrue(app.buttons["Show toolbars"].appears())
            XCTAssertTrue(tabs.disappears())
        }
        field.waitForRest()
        let before = field.frame
        XCTAssertTrue(field.isHittable)
        field.tapInPage()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.appears())
        XCTAssertTrue(keyboard.keys.firstMatch.appears())
        keyboard.waitForRest()
        let edge = keyboard.frame.minY
        XCTAssertGreaterThan(before.minY, edge)
        field.waitForRest()
        let clear = settles { field.frame.maxY <= edge && field.isHittable }
        XCTAssertTrue(clear, "Field \(field.frame) behind keyboard at \(edge)")
        app.typeText("test")
        XCTAssertTrue(settles { field.value as? String == "test" }, "Typed test, the field holds \(field.value ?? "nothing")")
        XCTAssertLessThanOrEqual(field.frame.maxY, keyboard.frame.minY)
        XCTAssertTrue(field.isHittable)
        attachScreenshot()
        let recall = app.buttons["Show toolbars"].firstMatch
        XCTAssertTrue(recall.appears(), "The address and toolbar must tuck away from a web form")
        XCTAssertFalse(recall.frame.intersects(field.frame), "The edge tab covers the field")
        skipAnimationWait()
        if hidden { app.typeText("\n") } else { recall.tap() }
        waitForKeyboardDismissal(resting: field)
        XCTAssertTrue(tabs.appears(), "Keyboard dismissal must bring back the auto-hidden toolbar")
        XCTAssertTrue(recall.disappears())
        tabs.waitForRest()
        let more = app.buttons["More Toolbar Buttons"].firstMatch
        XCTAssertTrue(more.appears() && more.isHittable, "Restoring the toolbar must restore saved More actions")
        XCTAssertTrue(app.buttons["Share"].firstMatch.isHittable)
        XCTAssertTrue(settles { height.label == viewport }, "Viewport stayed at \(height.label), expected \(viewport)")
    }

    /// The page asks WebKit to shrink it above the keyboard, which would clip the field out of its inner scroller. As the
    /// keyboard rises it runs a scroll of its own to the field, which stops halfway.
    func testFieldInAScrollerThatShrinksForTheKeyboard() throws {
        try checkShellField(viewport: ",interactive-widget=resizes-content", script: """
            const field = document.querySelector('input'), view = visualViewport, tall = innerHeight;
            const fault = text => lead.textContent ||= 'Fault: ' + text;
            let high = 0;
            addEventListener('scroll', () => fault('the page slid away'));
            addEventListener('resize', () => fault(`the page was cut from ${tall} to ${innerHeight}`));
            view.addEventListener('resize', () => {
              if (view.height >= tall || high) return;
              const from = shell.scrollTop, way = (shell.scrollHeight - shell.clientHeight - from) / 2;
              let frame = 0;
              high = field.getBoundingClientRect().top;
              const step = () => {
                // The keyboard has left, and the field with it.
                if (view.height >= tall) return;
                const top = field.getBoundingClientRect().top;
                if (top > high + 4) fault(`the field fell back from ${high} to ${top}`);
                high = Math.min(high, top);
                if (++frame < 36) shell.scrollTop = from + way * Math.min(1, frame / 18);
                if (frame < 90) requestAnimationFrame(step);
              };
              requestAnimationFrame(step);
            });
            """)
        // Older WebKit does not shrink the page. It slides it up to the field, as it does an ordinary one.
        guard #available(iOS 27.3, *) else { return }
        let fault = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Fault'")).firstMatch
        XCTAssertFalse(fault.exists, fault.exists ? fault.label : "")
    }

    /// The page keeps its document at the top and makes room for the keyboard by its own measure of the viewport.
    func testFieldInAScrollerThatMeasuresTheKeyboard() throws {
        try checkShellField(viewport: "", script: """
            const fit = () => {
              document.documentElement.scrollTop = 0;
              const keyboard = innerHeight - visualViewport.height;
              room.style.height = (keyboard > 10 ? keyboard : 0) + 'px';
            };
            visualViewport.addEventListener('resize', fit);
            visualViewport.addEventListener('scroll', fit);
            addEventListener('scroll', () => setTimeout(() => scrollTo(0, 0)));
            """)
    }

    /// A page whose document never scrolls, with a field at the end of the scroller inside it.
    private func checkShellField(viewport: String, script: String) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Requires the docked iPhone keyboard")
        orientation = .portrait
        configure(["-xenon.address.folded": "Bottom", "-xenon.address.open": "Bottom"])
        let html = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1\(viewport)">
        <style>html,body{margin:0;height:100%;overflow:hidden}#shell{height:100%;overflow-y:auto}
        input{display:block;width:60%;height:44px;margin:0 20%;font-size:18px}</style>
        <div id="shell"><div id="lead"></div><input aria-label="Email" autocapitalize="none"><div id="room"></div></div>
        <script>lead.style.height = innerHeight - 160 + 'px';
        \(script)</script>
        """
        let server = try LocalPageFixture(timeout: uiTimeout) { _ in ("text/html", Data(html.utf8)) }
        origin = server
        launchOntoRestoredPage(try server.url(), title: "Sign in")
        let field = app.webViews.firstMatch.textFields["Email"]
        XCTAssertTrue(field.appears())
        field.waitForRest()
        let before = field.frame
        field.tapInPage()
        XCTAssertTrue(app.keyboards.firstMatch.appears())
        // The bar over the keys belongs to the keyboard too, and XCTest leaves it out of the keyboard's frame.
        let done = app.toolbars.buttons["Done"].firstMatch
        XCTAssertTrue(done.appears())
        done.waitForRest()
        let edge = done.frame.minY
        XCTAssertGreaterThan(before.maxY, edge, "The keyboard never reached the field")
        let clear = settles { field.frame.maxY <= edge && field.frame.minY >= 0 }
        XCTAssertTrue(clear, "Field \(field.frame) behind keyboard at \(edge) before any typing")
        app.typeText("test")
        XCTAssertTrue(settles { field.value as? String == "test" }, "Typed test, the field holds \(field.value ?? "nothing")")
        XCTAssertLessThanOrEqual(field.frame.maxY, edge)
        app.buttons["Show toolbars"].firstMatch.tap()
        waitForKeyboardDismissal(resting: field)
        XCTAssertTrue(settles { field.frame.matches(before) }, "Field came back to \(field.frame), not \(before)")
    }

    @MainActor func testSwitchingAppsKeepsTheTopOfThePageBelowTheStatusBar() throws {
        orientation = .portrait
        let page = try launchOntoReadingFixture()
        let article = page.staticTexts["Long article"]
        let pageFrame = page.frame
        let top = article.frame.minY
        // The Duo can keep a window visible over Home. Switch to another app and
        // confirm that this scene really left the foreground before returning.
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: uiTimeout) || app.state == .runningBackgroundSuspended)
        app.activate()
        // Accessibility exposes the article during the app switcher's scale transition.
        page.waitForFrame { $0 == pageFrame }
        XCTAssertTrue(article.appears())
        XCTAssertEqual(article.frame.minY, top, accuracy: 1, "App switching must preserve the page's top inset")
    }

    func testSafeAreaPaddingDoesNotMoveTheArticleWhenToolbarsHideAndReturn() throws {
        configure(["-xenon.pill.buttons": Self.standardButtons])
        let page = try openReadingFixture(path: "safe-area")
        let article = page.staticTexts["Long article"]
        let scroll = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Scroll position '")).firstMatch
        // Remove the actual scroll distance from the on-screen movement, including any deceleration.
        let scale = windowScale
        func articleTop() throws -> CGFloat {
            let offset = try XCTUnwrap(Double(scroll.label.dropFirst("Scroll position ".count)))
            return article.frame.minY / scale + offset
        }
        // The page coasts on after a drag, and a busy page process reports the article or its label late, or both from
        // before the drag. Returns the last place read at rest once the page has left `position`, so an article that
        // did move fails with where it stopped.
        func restingTop(near expected: CGFloat, leaving position: String) throws -> CGFloat {
            var top = CGFloat.nan, previous = CGRect.null
            _ = try settles {
                let frame = article.frame
                defer { previous = frame }
                guard frame == previous, scroll.label != position else { return false }
                top = try articleTop()
                return abs(top - expected) <= 2
            }
            return top
        }
        // At the very top JS reports zero even while the native scroll view is inset.
        XCTAssertTrue(page.staticTexts["Scroll position \(Self.fixtureScroll)"].appears())
        let shown = try articleTop()
        let resting = scroll.label
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        let end = start.withOffset(CGVector(dx: 0, dy: -120))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.buttons["Show toolbars"].appears())
        let tucked = try restingTop(near: shown, leaving: resting)
        let scrolled = scroll.label
        end.press(forDuration: 0.05, thenDragTo: start, withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.buttons["Tabs"].firstMatch.appears())
        let returned = try restingTop(near: tucked, leaving: scrolled)
        XCTAssertEqual(tucked, shown, accuracy: 2, "\(resting) to \(scrolled)")
        XCTAssertEqual(returned, tucked, accuracy: 2, "\(scrolled) to \(scroll.label)")
    }

    func testScrollingDownTucksTheToolbarsAndScrollingUpReturnsThem() throws {
        // Unfolded defaults Move Buttons Clear of Camera off; enable it to exercise the sliding top band.
        configure(["-xenon.toolbars.clearCamera.open": "YES", "-xenon.pill.buttons": Self.standardButtons])
        let page = try openReadingFixture(path: "pinned")
        let tabs = app.buttons["Tabs"].firstMatch
        // WebKit can keep the web view full-height while moving its fixed
        // header below the status area. Measure the site bar itself.
        let header = page.staticTexts["Site bar"]
        let tabBar = page.buttons["Deals"]
        XCTAssertTrue(header.appears())
        let band = header.frame.minY
        XCTAssertGreaterThan(band, windowFrame.minY)
        if #available(iOS 26, *) {
            // 100vh stays at the window height. The visible viewport runs from the site's bar, below the band,
            // to its tab bar, above whatever the toolbars take of the bottom edge.
            assertVHMatchesWindow(in: page, zoom: 100)
            let screen = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Screen '")).firstMatch
            let scale = windowScale
            let height = app.frame.height
            let spansTheBars = settles {
                let covered = Int((height - (tabBar.frame.maxY - header.frame.minY) / scale).rounded())
                return screen.exists && screen.label == "Screen \(covered) at 100%"
            }
            XCTAssertTrue(spansTheBars,
                          "\(screen.label) between a site bar at \(header.frame) and a tab bar at \(tabBar.frame)")
        } else {
            XCTAssertTrue(page.staticTexts["Screen 0 at 100%"].appears())
        }
        page.swipeUp(onceDrawn: header)
        XCTAssertTrue(app.buttons["Show toolbars"].appears())
        XCTAssertTrue(tabs.disappears())
        XCTAssertFalse(app.textFields.firstMatch.exists)
        // The tucked page's layout viewport is the window's height, from its site bar at 0 to its tab bar's foot.
        XCTAssertTrue(page.staticTexts["Screen 0 at 100%"].appears())
        // After some scrolls WebKit reports the page's accessibility frames scaled by 1.001 about the document's
        // origin while it draws the page unscaled. Take that scale from the tab bar's fixed height and remove it at
        // each bar's place in the document, which the page reports, to compare where WebKit draws them.
        let scroll = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Scroll position '")).firstMatch
        let barHeight = CGFloat(Self.fixtureBarHeight)
        let barTop = app.frame.height - barHeight
        func drawnTop(of element: XCUIElement, at top: CGFloat) -> CGFloat? {
            guard element.exists, tabBar.exists, let offset = Double(scroll.label.dropFirst("Scroll position ".count))
            else { return nil }
            let scale = windowScale
            let excess = tabBar.frame.height / (barHeight * scale) - 1
            return element.frame.minY - scale * excess * (top + CGFloat(offset))
        }
        let window = windowFrame
        let settled = settles {
            guard let headerTop = drawnTop(of: header, at: 0), let tabBarTop = drawnTop(of: tabBar, at: barTop) else {
                return false
            }
            return abs(headerTop - window.minY) < 1 && abs(tabBarTop + barHeight * windowScale - window.maxY) < 1
        }
        XCTAssertTrue(settled,
                      "Header \(header.frame), bottom bar \(tabBar.frame), \(scroll.label), page \(page.frame), window \(window)")
        page.swipeDown()
        XCTAssertTrue(tabs.appears())
        XCTAssertTrue(app.textFields.firstMatch.isHittable)
        XCTAssertTrue(settles { abs(header.frame.minY - band) < 1 }, "The site bar came back at \(header.frame)")
    }

    func testDraggingTheButtonPillMovesItToTheOtherEdge() {
        let handle = app.descendants(matching: .any)["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears())
        // The pill keeps its place between launches, so the test moves it from whichever edge it is on.
        let startedOnRight = handle.frame.midX > app.frame.midX
        let target = app.coordinate(withNormalizedOffset: CGVector(dx: startedOnRight ? 0.1 : 0.9, dy: 0.5))
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.1, thenDragTo: target)
        XCTAssertTrue(settles { handle.exists && (handle.frame.midX > self.app.frame.midX) != startedOnRight },
                      "The pill stayed on its edge")
        // The handle crosses with the finger, and the pill then slides to its place on that edge. Until it rests
        // there the Tabs button is not hittable, which failed each attempt on hosted iPads.
        let tabs = app.buttons["Tabs"].firstMatch
        XCTAssertTrue(settles { tabs.isHittable }, "Tabs never came to rest on the other edge")
    }
}
