import XCTest

final class AddressUITests: BrowserUITests {
    func testPageRedirectPreservesTheAddressEditAndSelectedCompletion() throws {
        let redirect = DispatchSemaphore(value: 0)
        let local = try LocalPageFixture(timeout: uiTimeout) { path in
            switch path {
            case "/":
                let html = """
                <p>First page</p><script>
                const released = async () => await (await fetch('/go')).text() === 'released';
                onload = async () => { while (!await released()); location.replace('/next'); };
                </script>
                """
                return ("text/html", Data(html.utf8))
            case "/go":
                // Editing takes a loaded host most of 15 s. Hold each request briefly and let the page ask again, so no
                // hold outlasts its ceiling and a test that stops early leaves the fixture's queue free.
                return ("text/plain", Data((redirect.wait(timeout: .now() + 1) == .success ? "released" : "held").utf8))
            case "/next": return ("text/html", Data("<p>Next page</p><script>fetch('/shown')</script>".utf8))
            case "/shown": return ("text/plain", Data())
            default: return nil
            }
        }
        origin = local
        launchOntoRestoredPage(try local.url(), title: "First page")
        XCTAssertTrue(app.webViews.staticTexts["First page"].appears())
        let address = app.textFields["Address"].firstMatch
        address.waitForRest()
        address.tap()
        waitForAddressKeyboard()
        address.typeText("wikip")
        waitForAddress(address, toEqual: "wikipedia.org")

        // Suggestions hide the page from the accessibility tree, so the new page reports its own commit.
        awaitFixtureResponse(for: "/shown", commits: false) { redirect.signal() }
        attachScreenshot(named: "Address after the page redirects")
        XCTAssertEqual(address.value as? String, "wikipedia.org")
        XCTAssertTrue(app.keyboards.firstMatch.isHittable)
        address.typeText("x")
        waitForAddress(address, toEqual: "wikipx")
        endAddressEditing()
        XCTAssertTrue(app.webViews.staticTexts["Next page"].appears())
        waitForAddress(address, toEqual: "127.0.0.1")
    }

    func testSuggestionsTakeTheCoveredPagesPlaceForVoiceOver() throws {
        let article = try launchOntoReadingFixture().staticTexts["Long article"]
        let address = app.textFields["Address"].firstMatch
        address.waitForRest()
        address.tap()
        waitForAddressKeyboard()
        address.typeText("article")
        XCTAssertTrue(app.buttons["article, Search"].appears(), "The suggestions did not cover the page")
        XCTAssertTrue(article.disappears(), "VoiceOver can still reach the page under the suggestions")
        endAddressEditing()
        XCTAssertTrue(article.appears(), "The page did not come back once editing ended")
    }

    func testSuggestionsLeaveTheOtherSplitPageReadable() throws {
        // Tiles show the companion's card, which Stack keeps behind the selected one.
        configure(["-xenon.tabs.layout": "Tiles"])
        let url = try readingFixture()
        seedLibrary("-browser.session.v1", Data("""
            [{"title":"Companion","url":"\(url.absoluteString)companion"},
             {"title":"Primary fixture","url":"\(url.absoluteString)primary","selected":true}]
            """.utf8))
        awaitFixtureResponse(for: "/primary", relaunches: true) { _ = app }
        app.buttons["Tabs"].firstMatch.tap()
        app.buttons["Companion"].firstMatch.press(forDuration: 1)
        awaitFixtureResponse(for: "/companion", createsPage: true) { app.buttons["Open in Split View"].tap() }
        let covered = app.webViews.staticTexts["Primary page"], other = app.webViews.staticTexts["Long article"]
        XCTAssertTrue(covered.appears())
        XCTAssertTrue(other.appears())
        let address = app.textFields.matching(identifier: "Address").firstMatch
        address.waitForRest()
        address.tap()
        waitForAddressKeyboard()
        address.typeText("article")
        XCTAssertTrue(covered.disappears(), "VoiceOver can still reach the page under the suggestions")
        XCTAssertTrue(other.exists, "The other pane's page must stay readable")
    }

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

    /// Opens a page whose two pop-ups Xenon blocks, and waits for the notice that counts them.
    private func openPageWithBlockedPopUps() throws -> LocalPageFixture {
        let local = try LocalPageFixture(timeout: uiTimeout) { path in
            let html = switch path {
            case "/": """
                <!doctype html><meta name="viewport" content="width=device-width">
                <title>Orders</title><main style="padding:120px 24px;height:400vh">Orders</main>
                <script>window.open('/invoice'); window.open('/receipt')</script>
                """
            case "/invoice": "<p>Selected invoice</p>"
            default: "<p>Order receipt</p>"
            }
            return ("text/html", Data(html.utf8))
        }
        origin = local
        // A loaded Mac can take longer to look for the notice than the five seconds it stays.
        configure(["-xenon.website.popUpBanners.seconds": "-1"])
        openPrivateTab()
        openAddress(try local.url().absoluteString)
        XCTAssertTrue(app.staticTexts["2 pop-ups blocked"].appears(), "The notice did not count both blocked windows")
        return local
    }

    func testALeavingPopUpNoticeLeavesTheLockItsTaps() throws {
        _ = try openPageWithBlockedPopUps()
        // The dismissed notice slides over the lock for a third of a second and must not take a tap there (XEN-339).
        // Aim first: finding the lock after the dismissal gives the notice longer to leave. Only a fast Mac taps in time.
        let lock = app.buttons["Connection is not secure"].firstMatch
        lock.waitForRest()
        let aim = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: lock.frame.midX, dy: lock.frame.midY))
        app.buttons["Dismiss pop-up"].firstMatch.tap()
        aim.tap()
        XCTAssertTrue(app.navigationBars["Connection"].appears(), "The leaving notice took the tap on the lock")
    }

    func testBlockedPopUpsShareOneNoticeAndRemainInConnectionAfterDismissal() throws {
        let local = try openPageWithBlockedPopUps()
        let dismiss = app.buttons.matching(identifier: "Dismiss pop-up")
        XCTAssertEqual(dismiss.count, 1)
        dismiss.firstMatch.tap()
        XCTAssertTrue(dismiss.firstMatch.disappears())
        let connection = app.buttons["Connection is not secure"].firstMatch
        connection.waitForRest()
        connection.tap()
        XCTAssertTrue(app.navigationBars["Connection"].appears())
        let blocked = app.buttons["Blocked Pop-ups"].firstMatch
        XCTAssertTrue(blocked.appears())
        XCTAssertEqual(blocked.value as? String, "2")
        blocked.tap()
        XCTAssertTrue(app.navigationBars["Blocked Pop-ups"].appears(), "The list needs its own page inside Connection")
        let invoice = app.buttons.matching(NSPredicate(format: "label CONTAINS '/invoice'")).firstMatch
        XCTAssertTrue(invoice.appears())
        attachScreenshot(named: "Blocked pop-ups in Connection")
        XCTAssertEqual(local.count("/invoice"), 0)
        awaitFixtureResponse(for: "/invoice", createsPage: true) { invoice.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Selected invoice"].appears())
        XCTAssertEqual(local.count("/receipt"), 0)
    }

    func testTypingReplacesOnlyTheCompletedAddressSuffix() {
        openPrivateTab()
        let address = app.textFields.firstMatch
        address.typeText("wikip")
        waitForAddress(address, toEqual: "wikipedia.org")
        XCTAssertEqual(address.label, "Address, Private Browsing")
        address.typeText("x")
        waitForAddress(address, toEqual: "wikipx")
    }

    func testFillingInASearchContinuesTypingAtItsEnd() throws {
        // Upright, the keyboard leaves the suggestions in sight on iPhone too.
        XCUIDevice.shared.orientation = .portrait
        let short = "tanabata 🎋 七夕", completed = "wikip 七夕"
        let long = short + " wishes" + String(repeating: " paper lanterns", count: 6)
        seedLibrary("-browser.searches.v1", try JSONEncoder().encode([short, long, completed]))
        openTab(named: "New Tab")
        let address = app.textFields.firstMatch
        func fill(_ query: String, thenType more: String) {
            let arrow = app.buttons["Fill in " + query].firstMatch
            XCTAssertTrue(arrow.appears())
            arrow.waitForRest()
            arrow.tap()
            waitForAddress(address, toEqual: query)
            address.typeText(more)
            waitForAddress(address, toEqual: query + more)
        }

        // The cursor is before what was typed.
        address.typeText("tanabata")
        waitForAddress(address, toEqual: "tanabata")
        address.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5)).withOffset(CGVector(dx: 4, dy: 0)).tap()
        fill(short, thenType: " w")
        // A second search in a row, which wraps.
        fill(long, thenType: "x")
        attachScreenshot(named: "Typing after a filled search that wraps")
        // A completed ending is selected, and the search is shorter than the address.
        app.buttons["Clear address"].firstMatch.tap()
        address.typeText("wikip")
        waitForAddress(address, toEqual: "wikipedia.org")
        fill(completed, thenType: "x")
    }

    func testLockAndPageMenuOpenTheConnectionPanelForAnInsecurePage() throws {
        _ = try openReadingFixture()
        let status = "Connection is not secure"
        app.buttons[status].tap()
        let panel = app.navigationBars["Connection"]
        XCTAssertTrue(panel.appears())
        XCTAssertTrue(app.staticTexts[status].exists)
        XCTAssertFalse(app.staticTexts["Certificate"].exists, "A page without TLS has no certificate to show")
        XCTAssertTrue(app.staticTexts["Cookies and site data"].exists)
        chooseMenuItem("Website Settings")
        XCTAssertTrue(app.navigationBars["Website Settings"].appears())
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Website Settings"].disappears())

        openPageMenu()
        chooseMenuItem("More Page Tools", status)
        XCTAssertTrue(panel.appears())
    }

    func testAddressSuggestionIdentifiesAndSwitchesToTheOpenSite() throws {
        _ = try openReadingFixture()
        openPrivateTab()
        app.textFields.firstMatch.typeText("reading")
        let match = app.buttons.matching(NSPredicate(
            format: "label CONTAINS 'Reading fixture' AND label CONTAINS 'Switch to Tab'"
        )).firstMatch
        XCTAssertTrue(match.appears())
        XCTAssertTrue(match.label.contains("127.0.0.1"), "A tab suggestion must identify its site alongside the title")
        match.tap()
        XCTAssertTrue(app.webViews.staticTexts["Long article"].appears())
    }

    func testPrivateAddressSuggestionsOmitRegularVisits() throws {
        let title = "Regular suggestion fixture"
        // A regular tab's visit, as History keeps it. Opening the page first cost 20 s on hosted iPads (XEN-333).
        seedLibrary("-browser.history.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"\(title)","url":"http://127.0.0.1:8080/","lastVisitedAt":720014400,"visitCount":1}]
        """.utf8))
        openTab(named: "New Tab")
        app.textFields.firstMatch.typeText(title)
        let visit = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS %@",
                                                     title, "127.0.0.1")).firstMatch
        XCTAssertTrue(visit.appears(), "The regular visit is offered in a regular tab")

        endAddressEditing()
        openPrivateTab()
        app.textFields.firstMatch.typeText(title)
        XCTAssertTrue(app.buttons[title + ", Search"].appears())
        XCTAssertFalse(visit.exists, "The regular visit must never be offered in a private tab")
    }

    /// The share sheet draws its rows in another process, so wait only for the container the app presents.
    /// `testAFailedPageSharesTheDestinationItCouldNotOpen` owns the address the sheet receives.
    func testSharePresentsTheShareSheetOnAFailedPage() throws {
        _ = try openFailedPage()
        let share = app.buttons["Share"].firstMatch
        // The toolbar slides back once the address is submitted.
        XCTAssertTrue(share.appears(), "A failed page keeps the toolbar's Share button")
        share.waitForRest()
        XCTAssertTrue(share.isEnabled, "A failed page still has a shareable URL")
        share.tap()
        XCTAssertTrue(app.otherElements["ShareSheet.RemoteContainerView"].firstMatch.appears(),
                      "Share must present the share sheet")
    }

    private func openFailedPage() throws -> URL {
        let url = try readingFixture().appendingPathComponent("unreachable")
        openPrivateTab()
        openAddress(url.absoluteString, commits: false)
        XCTAssertTrue(app.staticTexts["PageErrorTitle"].appears())

        return url
    }

    @MainActor func testErrorMessageStaysClearOfTheSideToolbar() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.pill.buttons": "backForward,share,handle,tabs,search,darkPage",
                   "-xenon.pill.onRight": "YES", "-xenon.pill.bottom": "NO", "-xenon.pill.fraction": "1",
                   "-xenon.address.folded": "Bottom", "-xenon.address.open": "Bottom",
                   "-xenon.defaultBrowser.offerDone": "YES",
                   "-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryAccessibilityXXXL"])
        // Exercise wrapping with large text and a connection closed by the local fixture.
        _ = try openFailedPage()
        let reason = app.staticTexts["No internet connection"]
        XCTAssertTrue(reason.appears())
        let rail = app.buttons["Share"].firstMatch
        XCTAssertLessThan(reason.frame.maxX, rail.frame.minX, "The error reason must clear the floating toolbar")
        app.buttons["PageErrorDetailsToggle"].tap()
        let detail = app.staticTexts["NSURLErrorNetworkConnectionLost"]
        XCTAssertTrue(detail.appears())
        XCTAssertLessThan(detail.frame.maxX, rail.frame.minX)
    }

    func testEditingAFailedDestinationKeepsTheAttemptedAddress() throws {
        let url = try openFailedPage()
        let detailsToggle = app.buttons["PageErrorDetailsToggle"]
        XCTAssertTrue(detailsToggle.exists)
        detailsToggle.tap()
        XCTAssertTrue(app.staticTexts[url.host ?? "127.0.0.1"].appears())
        let copyDetails = app.buttons["PageErrorCopyDetails"]
        XCTAssertTrue(copyDetails.appears())
        copyDetails.tap()
        XCTAssertTrue(app.buttons["Copied"].appears())

        let stage = app.buttons["PageErrorStage"]
        if stage.exists {
            stage.tap()
            XCTAssertTrue(app.staticTexts["IonDriftScore"].appears())
        }

        let edit = app.buttons["Edit Address"]
        XCTAssertTrue(edit.exists, "A failed navigation offers to edit its address")
        edit.tap()
        XCTAssertTrue(app.keyboards.firstMatch.appears())
        XCTAssertEqual(app.textFields.firstMatch.value as? String, url.absoluteString)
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

    func testSwipingBackFromAFailedLinkShowsThePageAgain() throws {
        try followBrokenLink()
        let edge = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: 1, dy: 0))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: app.windows.firstMatch.frame.width * 0.6, dy: 0)))
        XCTAssertTrue(app.staticTexts["PageErrorTitle"].disappears(), "The swipe must leave the error")
        XCTAssertTrue(app.webViews.links["Broken link"].appears())
    }

    func testAPageCutShortStaysAndOffersToLoadTheRest() throws {
        let body = (1...400).map { "<p>Line \($0)</p>" }.joined()
        let local = try LocalPageFixture(timeout: uiTimeout, truncateFirst: "/") { _ in
            ("text/html", Data("<!doctype html><meta name='viewport' content='width=device-width'><title>Long</title>\(body)".utf8))
        }
        origin = local
        launchOntoRestoredPage(try local.url(), title: "Long")
        let notice = app.staticTexts["This page didn’t finish loading."]
        XCTAssertTrue(notice.appears())
        XCTAssertTrue(app.webViews.staticTexts["Line 1"].exists, "The part that arrived stays")
        XCTAssertFalse(app.staticTexts["PageErrorTitle"].exists)
        let reload = app.buttons.matching(identifier: "Reload")
        awaitFixtureResponse(for: "/") { reload.element(boundBy: reload.count - 1).tap() }
        XCTAssertTrue(notice.disappears())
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
