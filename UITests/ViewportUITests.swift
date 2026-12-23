import XCTest

final class ViewportUITests: BrowserUITests {
    func testLowWebFieldBottomHidden() throws {
        try checkLowField(hidden: true)
    }

    func testLowWebFieldBottomShown() throws {
        try checkLowField(hidden: false)
    }

    private func checkLowField(hidden: Bool) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Requires the docked iPhone keyboard")
        XCUIDevice.shared.orientation = .portrait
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
            page.swipeUp()
            XCTAssertTrue(app.buttons["Show toolbars"].appears())
            XCTAssertTrue(tabs.disappears())
        }
        field.waitForRest()
        let before = field.frame
        XCTAssertTrue(field.isHittable)
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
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
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.lifetime = .keepAlways
        add(image)
        let recall = app.buttons["Show toolbars"].firstMatch
        XCTAssertTrue(recall.appears(), "The address and toolbar must tuck away from a web form")
        XCTAssertFalse(recall.frame.intersects(field.frame), "The edge tab covers the field")
        if hidden { app.typeText("\n") } else { recall.tap() }
        waitForKeyboardDismissal(resting: field)
        XCTAssertTrue(tabs.appears(), "Keyboard dismissal must bring back the auto-hidden toolbar")
        XCTAssertTrue(recall.disappears())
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
        XCUIDevice.shared.orientation = .portrait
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
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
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

    func testAddressFloatsOverTheFullPageAndZoomKeepsItsHeight() throws {
        let page = try openReadingFixture()
        let address = app.textFields.firstMatch
        // The page starts below the status band and runs to the window's far edge, behind the address. Only
        // its own fixed bars stop short of the address.
        XCTAssertEqual(page.frame.minY, windowFrame.minY, accuracy: 1)
        XCTAssertEqual(page.frame.height, windowFrame.height, accuracy: 1)
        XCTAssertEqual(page.frame.maxY, windowFrame.maxY, accuracy: 1)
        XCTAssertTrue(page.frame.contains(CGPoint(x: address.frame.midX, y: address.frame.midY)))
        openPageMenu()
        app.buttons["Page Zoom"].tap()
        app.buttons["125%"].tap()
        assertVHMatchesWindow(in: page, zoom: 125)
    }

    func testSiteZoomFitsAtTheLargestTextSize() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.pill.buttons": "tabs,newPrivateTab,siteSettings",
                   "-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryAccessibilityXXXL"])
        _ = try openReadingFixture()
        app.buttons["Website Settings"].firstMatch.tap()
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Page Zoom'")).firstMatch
        revealSettingsControl(picker)
        picker.waitForRest()
        let minus = app.buttons["Decrease page zoom"]
        let plus = app.buttons["Increase page zoom"]
        for button in [minus, picker, plus] {
            XCTAssertGreaterThanOrEqual(button.frame.minX, windowFrame.minX, button.label)
            XCTAssertLessThanOrEqual(button.frame.maxX, windowFrame.maxX, button.label)
        }
        minus.tap()
        XCTAssertTrue(app.staticTexts["85%"].appears())
        plus.tap()
        XCTAssertTrue(app.staticTexts["100%"].appears())
    }

    func testZoomPickerReflectsTheSitesZoom() throws {
        // Each launch starts with no site settings, so the test ends with the page menu open instead of walking
        // back to reset the site (XEN-336). The toolbar opens the private tab and Website Settings in one tap each, where
        // the page menu took three apiece (XEN-400).
        configure(["-xenon.pill.buttons": "tabs,newPrivateTab,siteSettings"])
        let page = try openReadingFixture()
        app.buttons["Website Settings"].firstMatch.tap()
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Page Zoom'")).firstMatch
        picker.tap()
        app.buttons["125%"].tap()
        // Default names the zoom every site gets, even while this site uses its own.
        picker.tap()
        XCTAssertTrue(app.buttons["Default (100%)"].appears())
        app.buttons["125%"].tap()
        let increase = app.buttons["Increase page zoom"]
        XCTAssertTrue(increase.appears())
        increase.tap()
        app.buttons["Close"].firstMatch.tap()
        assertVHMatchesWindow(in: page, zoom: 130)
        openPageMenu()
        app.buttons["Page Zoom"].tap()
        XCTAssertTrue(app.buttons["130%"].isSelected, "The menu must mark the 130% active on the page")
    }

    func testToolbarZoomStaysOpenOverThePageAndSavesForTheSite() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": "",
                   "-xenon.pill.buttons": "tabs,newPrivateTab,siteSettings,pageZoom"])
        let page = try openReadingFixture()
        app.buttons["Page Zoom"].firstMatch.tap()
        let plus = app.buttons["Increase page zoom"]
        XCTAssertTrue(plus.appears(), "The toolbar's Page Zoom should open over the page")
        plus.waitForRest()
        plus.tap()
        plus.tap()
        // The page answers behind the open popover.
        assertVHMatchesWindow(in: page, zoom: 125)
        XCTAssertTrue(plus.isHittable, "Repeated steps must keep the popover open")
        app.buttons["Page Zoom"].firstMatch.tap()
        XCTAssertTrue(plus.disappears(), "Tapping the button again should close the popover")
        app.buttons["Website Settings"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Website Settings"].appears())
        XCTAssertTrue(app.staticTexts["125%"].appears(), "Website Settings must show the zoom chosen over the page")
    }

    func testConnectionZoomReplacesTheTabsOwnZoom() throws {
        configure(["-xenon.pill.buttons": "tabs,newPrivateTab"])
        let page = try openReadingFixture()
        openPageMenu()
        chooseMenuItem("Page Zoom", "75%")
        assertVHMatchesWindow(in: page, zoom: 75)
        app.buttons["Connection is not secure"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Connection"].appears())
        chooseMenuItem("Page Zoom")
        let plus = app.buttons["Increase page zoom"]
        XCTAssertTrue(plus.appears(), "Connection should hand over to the zoom above the page")
        XCTAssertFalse(app.navigationBars.firstMatch.exists, "No sheet may stand over the page")
        plus.waitForRest()
        plus.tap()
        assertVHMatchesWindow(in: page, zoom: 115)
    }

    func testAPageWithNoBarOfItsOwnKeepsItsPlaceWhenTheToolbarsTuck() throws {
        // Even with Move Buttons Clear of Camera on, a page with no pinned bar of its own fills the
        // window and keeps its frame and `100vh` unchanged when the toolbars tuck.
        configure(["-xenon.toolbars.clearCamera.open": "YES"])
        let page = try openReadingFixture()
        XCTAssertEqual(page.frame.minY, windowFrame.minY, accuracy: 1)
        XCTAssertEqual(page.frame.height, windowFrame.height, accuracy: 1)
        assertVHMatchesWindow(in: page, zoom: 100)
        page.swipeUp()
        XCTAssertTrue(app.buttons["Show toolbars"].appears())
        XCTAssertEqual(page.frame.minY, windowFrame.minY, accuracy: 1)
        XCTAssertEqual(page.frame.height, windowFrame.height, accuracy: 1)
        assertVHMatchesWindow(in: page, zoom: 100)
    }

    @MainActor func testSwitchingAppsKeepsTheTopOfThePageBelowTheStatusBar() throws {
        XCUIDevice.shared.orientation = .portrait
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
        let page = try openReadingFixture(path: "safe-area")
        let article = page.staticTexts["Long article"]
        let scroll = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Scroll position '")).firstMatch
        // Remove the actual scroll distance from the on-screen movement, including any deceleration.
        let scale = windowScale
        func articleTop() throws -> CGFloat {
            let offset = try XCTUnwrap(Double(scroll.label.dropFirst("Scroll position ".count)))
            return article.frame.minY / scale + offset
        }
        // At the very top JS reports zero even while the native scroll view is inset.
        XCTAssertTrue(page.staticTexts["Scroll position \(Self.fixtureScroll)"].appears())
        let shown = try articleTop()
        let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        let end = start.withOffset(CGVector(dx: 0, dy: -120))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.buttons["Show toolbars"].appears())
        let tucked = try articleTop()
        end.press(forDuration: 0.05, thenDragTo: start, withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertTrue(app.buttons["Tabs"].firstMatch.appears())
        let returned = try articleTop()
        XCTAssertEqual(tucked, shown, accuracy: 2)
        XCTAssertEqual(returned, tucked, accuracy: 2)
    }

    func testScrollingDownTucksTheToolbarsAndScrollingUpReturnsThem() throws {
        // Unfolded defaults Move Buttons Clear of Camera off; enable it to exercise the sliding top band.
        configure(["-xenon.toolbars.clearCamera.open": "YES"])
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
        page.swipeUp()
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
        let handle = app.descendants(matching: .any)["Move buttons"].firstMatch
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

    func testTappingTheButtonPillsHandleHidesTheToolbars() throws {
        _ = try openReadingFixture()
        let handle = app.descendants(matching: .any)["Move buttons"].firstMatch
        XCTAssertTrue(handle.appears())
        handle.tap()
        XCTAssertTrue(app.buttons["Show toolbars"].appears())
        XCTAssertFalse(app.buttons["Tabs"].firstMatch.isHittable)
    }

    func testControlsMoveAsideFromEdgeTargetsAndReturnToTheirPlace() throws {
        configure(["-xenon.toolbars.smartButtons": "YES", "-xenon.pill.bottom": "NO"])
        let url = try readingFixture()
        openPrivateTab()
        openAddress(url.absoluteString + "edges")
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["Nothing tapped"].appears())
        let putBack = app.buttons["Put Back"]
        let controls = [app.textFields.firstMatch, app.buttons["Tabs"].firstMatch, app.buttons["Share"].firstMatch,
                        app.buttons["Back"].firstMatch, app.otherElements["Move buttons"].firstMatch, putBack]
        // Read where the controls stand once per arrangement, not once per target: each read of a control queries the
        // app's tree, about 50 reads and 4 s of a hosted run (XEN-336).
        func controlFrames() -> [CGRect] { controls.compactMap { $0.exists ? $0.frame : nil } }
        let targets = Self.edges.map { page.buttons[$0] }
        let home = controlFrames()
        XCTAssertTrue(targets.contains { target in home.contains { $0.intersects(target.frame) } },
                      "The fixture must start with a target under the controls")
        let pill = app.buttons["Tabs"].firstMatch
        let tabs = pill.frame, address = app.textFields.firstMatch.frame
        openPageMenu()
        chooseMenuItem("Move Aside")
        // The page does not scroll, and every target takes a tap once the controls stand aside.
        XCTAssertTrue(settles { !pill.frame.matches(tabs) }, "The buttons stayed at \(tabs)")
        // The controls share one spring: read them once they hold still between two looks a quarter second apart. The
        // first look only records them, because settles looks again at once.
        var last: [CGRect]?
        XCTAssertTrue(settles {
            let now = controlFrames()
            defer { last = now }
            return now == last
        }, "The controls kept moving aside")
        let aside = last ?? []
        let moved = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        moved.name = "Controls moved aside"
        moved.lifetime = .keepAlways
        add(moved)
        for (name, target) in zip(Self.edges, targets) {
            XCTAssertFalse(aside.contains { $0.intersects(target.frame) }, "\(name) stays under the controls moved aside")
            target.tap()
            XCTAssertTrue(page.staticTexts["Tapped " + name].appears())
        }
        XCTAssertTrue(putBack.appears())
        putBack.tap()
        XCTAssertTrue(putBack.disappears())
        XCTAssertTrue(settles { pill.frame.matches(tabs) }, "The buttons go back to the place they had")
        let field = app.textFields.firstMatch.frame
        XCTAssertTrue(field.matches(address), "The address came back at \(field), not \(address)")
    }
}
