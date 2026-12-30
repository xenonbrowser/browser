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
        awaitFixtureResponse(for: "/broken", commits: false) { link.tapInPage() }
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
        configure(["-xenon.pill.buttons": "tabs,handle,reader", "-xenon.pill.bottom": "NO"])
        launchOntoRestoredPage(try site.url(), title: "First chapter")
        let next = app.webViews.buttons["Next chapter"]
        XCTAssertTrue(next.appears())
        awaitFixtureResponse(for: "/next") { next.tapInPage() }
    }

    func testReaderSwipesUseTheTabsBackAndForwardHistory() throws {
        try openReaderHistory()
        for back in [true, false] {
            let appearance = openReader()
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
        let silent = try LocalPageFixture(silent: true) { _ in nil }
        let url = try readingFixture(title: "Keyboard article", pending: silent.url("/picture"))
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
        // Reload asks for the page again, even while its picture still loads, and Command-Period stops it. Forward
        // brought the page back from memory, no longer loading.
        let loading = app.descendants(matching: .any)["Loading page"].firstMatch
        for _ in 1...2 {
            awaitFixtureResponse(for: "/saved") { app.typeKey("r", modifierFlags: .command) }
            XCTAssertTrue(loading.appears())
        }
        app.typeKey(".", modifierFlags: .command)
        XCTAssertTrue(loading.disappears(), "Command-Period left the page loading")
        // Find on Page opens the page's find bar, and Done closes it.
        awaitKeyboardCommands()
        // Command-L puts the address in front, and letters typed there stay letters.
        let address = app.textFields.firstMatch
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(settles { address.value(forKey: "hasKeyboardFocus") as? Bool == true })
        app.typeText("frt")
        XCTAssertTrue(settles { (address.value as? String)?.hasSuffix("frt") == true })
        // Suggestions hide the page from the accessibility tree until editing ends.
        endAddressEditing()
        XCTAssertTrue(saved.appears(), "Typing in the address leaves the page where it is")
        withExtendedLifetime(silent) {}
    }

    /// Command-L attaches the hardware keyboard before an on-screen one can rise.
    private func typeAddress(_ text: String, overPageAt url: URL) {
        launchOntoRestoredPage(url, title: "Keyboard article")
        XCTAssertTrue(app.webViews.staticTexts["Long article"].appears())
        app.typeKey("l", modifierFlags: .command)
        XCTAssertTrue(settles { app.textFields.firstMatch.value(forKey: "hasKeyboardFocus") as? Bool == true })
        app.typeText(text)
    }

    func testArrowKeysAndReturnOpenASuggestion() throws {
        let url = try readingFixture(title: "Keyboard article")
        seedLibrary("-browser.bookmarks.v1", Data("""
            [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Chapter two","createdAt":720014400,
              "url":"\(url.appendingPathComponent("saved").absoluteString)"}]
            """.utf8))
        typeAddress("chapter two", overPageAt: url)
        let search = app.buttons["chapter two, Search"]
        let bookmark = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chapter two, 127.0.0.1'")).firstMatch
        XCTAssertTrue(bookmark.appears())
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(settles { search.isSelected }, "Down did not move to the first suggestion")
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(settles { bookmark.isSelected && !search.isSelected })
        app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertTrue(settles { search.isSelected && !bookmark.isSelected })
        app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertTrue(settles { bookmark.isSelected })
        attachScreenshot(named: "Suggestion chosen with the keyboard")
        awaitFixtureResponse(for: "/saved") { app.typeText("\n") }
        XCTAssertTrue(app.webViews.staticTexts["Saved destination"].appears())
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
        // Close Tab closes only this one. The system's own Command-W closes the window, with every tab in it.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(saved.disappears())
        XCTAssertTrue(tabs.exists, "Command-W must leave the window open")
        awaitFixtureResponse(for: "/saved", createsPage: true) { app.typeKey("t", modifierFlags: [.command, .shift]) }
        XCTAssertTrue(saved.appears())
        XCTAssertEqual(tabs.value as? String, count)
        // With every tab closed, one more Command-W still leaves the window open. A tap shows it: before one, XCTest
        // waits for the system to finish closing a window, and a key would launch Xenon again.
        for _ in 0..<(Int(count) ?? 0) { app.typeKey("w", modifierFlags: .command) }
        XCTAssertTrue(app.staticTexts["No Tabs"].appears())
        app.typeKey("w", modifierFlags: .command)
        app.buttons["New tab"].firstMatch.tap()
        XCTAssertTrue(app.textFields.firstMatch.appears(), "Command-W must leave an empty window open")
    }
}
