import XCTest

final class AddressUITests: BrowserUITests {
    func testReturnOpensTheAddressEditedOnAWrappedLine() throws {
        let page = try readingFixture()
        launchOntoRestoredPage(page.appendingPathComponent("primary"), title: "Primary fixture")
        XCTAssertTrue(app.webViews.staticTexts["Primary page"].appears())
        let url = page.appendingPathComponent(String(repeating: "chapter/", count: 22) + "end")
        let address = app.textFields["Address"].firstMatch
        address.waitForRest()
        let singleLine = address.frame.height
        address.tap()
        waitForAddressKeyboard()
        address.typeText(url.absoluteString)
        waitForAddress(address, toEqual: url.absoluteString)
        address.waitForRest()
        attachScreenshot(named: "Long address while editing")
        XCTAssertGreaterThan(address.frame.height, singleLine, "The address must grow to show wrapped text")

        address.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.38)).tap()
        address.typeText("z")
        guard settles({ (address.value as? String)?.contains("z") == true }) else {
            return XCTFail("The address did not show the inserted character")
        }
        let edited = try XCTUnwrap(address.value as? String)
        let insertion = try XCTUnwrap(edited.firstIndex(of: "z"))
        XCTAssertTrue(edited[..<insertion].contains("chapter"))
        XCTAssertTrue(edited[insertion...].contains("chapter"))
        XCTAssertEqual(edited.replacingOccurrences(of: "z", with: ""), url.absoluteString)
        let route = try XCTUnwrap(URL(string: edited)).path
        XCTAssertTrue(app.buttons.matching(identifier: "OpenAddress.ready").firstMatch.appears())
        awaitFixtureResponse(for: route, submitsAddress: true) { address.typeText("\n") }
        XCTAssertTrue(app.webViews.staticTexts["Long article"].appears())
        waitForKeyboardDismissal(resting: address)
        XCTAssertEqual(address.frame.height, singleLine, accuracy: 1)
    }

    /// Launches onto a page with a link the fixture drops, and follows it.
    private func followBrokenLink() throws {
        let local = try LocalPageFixture(timeout: uiTimeout) { path in
            guard path == "/" else { return nil }
            return ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width"><title>Linking page</title>
                <a href="/broken" style="display:block;padding:160px 40px;font-size:24px">Broken link</a>
                """.utf8))
        }
        origin = local
        launchOntoRestoredPage(try local.url(), title: "Linking page")
        let link = app.webViews.links["Broken link"]
        XCTAssertTrue(link.appears())
        awaitFixtureResponse(for: "/broken", commits: false) { link.tap() }
        XCTAssertTrue(app.staticTexts["PageErrorTitle"].appears())
    }

    private func swipeHistory(back: Bool) {
        let window = app.windows.firstMatch
        let direction: CGFloat = back ? 1 : -1
        let edge = window.coordinate(withNormalizedOffset: CGVector(dx: back ? 0 : 1, dy: 0.4))
            .withOffset(CGVector(dx: direction, dy: 0))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: direction * window.frame.width * 0.6, dy: 0)))
    }

    func testSwipingBackFromAFailedLinkShowsThePageAgain() throws {
        try followBrokenLink()
        swipeHistory(back: true)
        XCTAssertTrue(app.staticTexts["PageErrorTitle"].disappears(), "The swipe must leave the error")
        XCTAssertTrue(app.webViews.links["Broken link"].appears())
    }

    /// Seed a real history entry without a link that can open WebKit's preview menu on a delayed tap.
    private func openReaderHistory() throws {
        let site = try LocalPageFixture(timeout: uiTimeout) { path in
            guard path == "/" || path == "/next" else { return nil }
            let title = path == "/" ? "First chapter" : "Second chapter"
            return ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width"><title>\(title)</title>
                <h1 style="margin-top:120px">\(title)</h1>
                <button style="padding:20px;user-select:none" onclick="location.assign('/next')">Next chapter</button>
                \(LocalPageFixture.readerArticle)
                """.utf8))
        }
        origin = site
        configure(["-xenon.pill.buttons": "tabs,handle,share", "-xenon.pill.bottom": "NO"])
        launchOntoRestoredPage(try site.url(), title: "First chapter")
        let next = app.webViews.buttons["Next chapter"]
        XCTAssertTrue(next.appears())
        next.waitForRest()
        awaitFixtureResponse(for: "/next") { next.tap() }
    }

    func testReaderSwipesUseTheTabsBackAndForwardHistory() throws {
        try openReaderHistory()
        for back in [true, false] {
            openPageMenu()
            chooseMenuItem("Show Reader")
            let appearance = app.buttons["Reader Appearance"].firstMatch
            XCTAssertTrue(appearance.appears())
            appearance.waitForRest()
            swipeHistory(back: back)
            let destination = back ? "First chapter" : "Second chapter"
            guard app.webViews.staticTexts[destination].appears() else {
                return XCTFail("Reader swipe did not reach \(destination)")
            }
            guard appearance.disappears() else { return XCTFail("Reader stayed open after navigating") }
        }
    }

    func testKeyboardCanLeaveALockedPrivateTab() throws {
        configure(["-xenon.private.lock": "YES", "-xenon.pill.buttons": "tabs,handle,newPrivateTab"])
        _ = try openReadingFixture()
        awaitKeyboardCommands()
        XCUIApplication(bundleIdentifier: "com.apple.Preferences").activate()
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: uiTimeout) || app.state == .runningBackgroundSuspended)
        app.activate()
        let lock = app.staticTexts["Private Browsing Is Locked"].firstMatch
        XCTAssertTrue(lock.appears())
        lock.waitForRest()
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(lock.disappears(), "Close Tab must work after the page menu leaves the screen")
        XCTAssertTrue(app.buttons["New Private Tab"].firstMatch.appears())
    }

    func testKeyboardCommandsNavigateThePageWithoutInterruptingTyping() throws {
        let url = try readingFixture(title: "Keyboard article")
        launchOntoRestoredPage(url, title: "Keyboard article")
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["Long article"].appears())
        // The first key, sent before the on-screen keyboard types, also attaches the hardware keyboard. SpringBoard
        // claims none of Command-L, [, ] or R, so they reach Xenon before it registers its commands (see
        // `awaitKeyboardCommands`).
        app.typeKey("l", modifierFlags: .command)
        openAddress(url.absoluteString + "saved")
        let saved = page.staticTexts["Saved destination"]
        XCTAssertTrue(saved.appears())
        // Back and Forward.
        app.typeKey("[", modifierFlags: .command)
        XCTAssertTrue(saved.disappears())
        app.typeKey("]", modifierFlags: .command)
        XCTAssertTrue(saved.appears())
        // Reload asks the page again.
        awaitFixtureResponse(for: "/saved") { app.typeKey("r", modifierFlags: .command) }
        // Find on Page opens the page's find bar.
        app.typeKey("f", modifierFlags: .command)
        XCTAssertTrue(app.searchFields.firstMatch.appears())
        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        // Command-L puts the address in front, and letters typed there stay letters.
        let address = app.textFields.firstMatch
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(settles { address.value(forKey: "hasKeyboardFocus") as? Bool == true })
        app.typeText("frt")
        XCTAssertTrue(settles { (address.value as? String)?.hasSuffix("frt") == true })
        // Suggestions hide the page from the accessibility tree until editing ends.
        endAddressEditing()
        XCTAssertTrue(saved.appears(), "Typing in the address leaves the page where it is")
    }

    /// Xenon's controls are not focused on the restored page, so the tab shortcuts must not depend on them having focus.
    func testKeyboardCommandsSwitchCloseAndReopenTabsWhileThePageHasFocus() throws {
        // Both tabs are restored at launch. Making the second through the page menu and the address cost 13 s of a
        // hosted iPad's 30 s budget (XEN-404). Reopen Closed Tab below still loads a new page.
        let url = try readingFixture(title: "Keyboard article")
        launchOntoRestoredPage(url.appendingPathComponent("saved"), title: "Keyboard article", afterBlankTab: true)
        let saved = app.webViews.firstMatch.staticTexts["Saved destination"]
        XCTAssertTrue(saved.appears())
        awaitKeyboardCommands()
        // Next and Previous Tab go round the group; Reopen Closed Tab brings back the one just closed.
        let tabs = app.buttons["Tabs"].firstMatch
        let count = try XCTUnwrap(tabs.value as? String)
        XCTAssertGreaterThan(Int(count) ?? 0, 1)
        app.typeKey("]", modifierFlags: [.command, .shift])
        XCTAssertTrue(saved.disappears())
        app.typeKey("[", modifierFlags: [.command, .shift])
        XCTAssertTrue(saved.appears())
        openPageMenu()
        chooseMenuItem("Tab Actions", "Close Tab")
        XCTAssertTrue(saved.disappears())
        awaitFixtureResponse(for: "/saved", createsPage: true) { app.typeKey("t", modifierFlags: [.command, .shift]) }
        XCTAssertTrue(saved.appears())
        XCTAssertEqual(tabs.value as? String, count)
    }
}
