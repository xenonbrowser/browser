import XCTest

final class TabOverviewUITests: BrowserUITests {
    // Most checks here start from a new tab. The toolbar's New Private Tab and New Tab open one in a tap, where the
    // page menu and its submenu cost 5 to 8 s of a hosted iPad's 30 s budget (XEN-335).
    nonisolated override func setUpWithError() throws {
        try super.setUpWithError()
        nonisolated(unsafe) let test = self
        MainActor.assumeIsolated {
            test.configure(["-xenon.pill.buttons": "backForward,handle,share,tabs,newTab,newPrivateTab"])
        }
    }

    func testSwipingAcrossTheAddressFieldSelectsThePreviousTab() throws {
        let article = try openReadingFixture().staticTexts["Long article"]
        openPrivateTab()
        XCTAssertTrue(app.staticTexts["Private Browsing"].appears())
        // A new tab starts with its address being typed; the swipe belongs to the address at rest.
        endAddressEditing()
        app.textFields.firstMatch.swipeRight()
        XCTAssertTrue(article.appears())
    }

    func testTabOverviewSelectsAndClosesAPrivateTab() throws {
        let page = try openReadingFixture()
        let pageWidth = page.frame.width
        let tabs = app.buttons["Tabs"].firstMatch
        tabs.tap()
        let overview = app.scrollViews["browser.previewGrid"]
        XCTAssertTrue(overview.appears())
        XCTAssertGreaterThanOrEqual(overview.frame.width, pageWidth - 2)
        XCTAssertFalse(app.buttons["Close tab overview"].exists, "The card itself opens the tab")
        let privateTab = app.buttons["Private tab, Reading fixture"].firstMatch
        XCTAssertTrue(privateTab.images["browser.pagePreview"].appears())
        privateTab.tap()
        XCTAssertTrue(overview.disappears())
        XCTAssertTrue(page.staticTexts["Long article"].exists)
        tabs.tap()
        app.buttons["Close private tab, Reading fixture"].firstMatch.tap()
        XCTAssertTrue(privateTab.disappears())
        XCTAssertTrue(app.buttons["New private tab"].exists)
    }

    func testSwipingTheTabOverviewMovesBetweenThePrivateAndTheRegularTabs() {
        app.buttons["Tabs"].firstMatch.tap()
        let regular = app.buttons["Start Page"].firstMatch
        XCTAssertTrue(regular.appears())
        // A drag across a card browses the stack. Drag the group page above its picker instead.
        let pager = app.scrollViews["browser.previewGrid"]
        let y = app.segmentedControls.firstMatch.frame.minY - pager.frame.minY - 12
        let left = pager.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0))
            .withOffset(CGVector(dx: 0, dy: y))
        let right = left.withOffset(CGVector(dx: pager.frame.width * 0.6, dy: 0))
        left.press(forDuration: 0.05, thenDragTo: right)
        // A page with no tabs says what it is for, and has no tab to go back to.
        let purpose = "Private tabs stay out of your history, and their cookies go when you close them."
        XCTAssertTrue(app.staticTexts[purpose].appears())
        XCTAssertTrue(app.buttons["New private tab"].exists)
        right.press(forDuration: 0.05, thenDragTo: left)
        XCTAssertTrue(app.buttons["New tab"].appears())
        XCTAssertTrue(regular.isHittable)
    }

    /// A private tab on its Start Page, for checks of the stack itself. Load a page only when a check reads it or
    /// must tell two cards apart: on hosted iPads its load was the stage that failed before any gesture ran.
    @MainActor
    private func openBlankPrivateTab() -> XCUIElement {
        openPrivateTab()
        endAddressEditing()
        return app.buttons["Private tab, Start Page"].firstMatch
    }

    @MainActor
    private func centerPrivateArticle() throws -> (start: XCUIElement, article: XCUIElement) {
        _ = try openReadingFixture()
        let start = openBlankPrivateTab()
        app.buttons["Tabs"].firstMatch.tap()
        let article = app.buttons["Private tab, Reading fixture"].firstMatch
        let center = windowFrame.midX
        start.waitForFrame { abs($0.midX - center) <= 2 }
        start.swipeRight()
        article.waitForFrame { abs($0.midX - center) <= 2 }
        return (start, article)
    }

    @MainActor
    func testStackBrowsesSidewaysAndClosesTheCenteredTabUpward() throws {
        let (start, article) = try centerPrivateArticle()
        article.swipeUp()
        XCTAssertTrue(article.disappears())
        XCTAssertTrue(start.isHittable)
        XCTAssertEqual(start.frame.midX, windowFrame.midX, accuracy: 2)
    }

    @MainActor
    private func pullPastFirstCard(_ card: XCUIElement) {
        let start = card.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        let end = card.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    @MainActor
    func testPullingPastTheFirstCardAsksBeforeClosingAndCanBeCancelled() {
        let card = openBlankPrivateTab()
        app.buttons["Tabs"].firstMatch.tap()
        XCTAssertTrue(card.appears())
        pullPastFirstCard(card)
        XCTAssertTrue(app.staticTexts["Close Private Tab?"].appears())
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(card.isHittable)
        XCTAssertEqual(card.frame.midX, windowFrame.midX, accuracy: 2)
    }

    @MainActor
    func testConfirmingAPullInPrivateClosesOnlyThePrivateStack() throws {
        let (start, article) = try centerPrivateArticle()
        let regular = app.segmentedControls.buttons.element(boundBy: 1)
        let before = regular.label
        pullPastFirstCard(article)
        let confirm = app.alerts.buttons["Close All 2 Private Tabs"]
        XCTAssertTrue(confirm.appears())
        confirm.tap()
        XCTAssertTrue(article.disappears())
        XCTAssertTrue(start.disappears())
        XCTAssertTrue(app.buttons["New private tab"].exists)
        XCTAssertEqual(regular.label, before)
    }

    @MainActor func testTabSearchKeepsAMatchReadableAndTappableAboveTheKeyboard() {
        XCUIDevice.shared.orientation = .portrait
        let match = openBlankPrivateTab()
        app.buttons["Tabs"].firstMatch.tap()
        chooseTabOption("Search Tabs")
        waitForAddressKeyboard()
        let field = app.textFields["Search tabs"].firstMatch
        field.typeText("start")
        XCTAssertTrue(match.appears())
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            waitForAddressKeyboard()
            XCTAssertGreaterThan(match.frame.width, field.frame.width / 2, "The match needs room for its title")
            XCTAssertLessThanOrEqual(match.frame.maxY, app.keyboards.firstMatch.frame.minY)
            XCTAssertTrue(match.isHittable)
        }
        match.tap()
        XCTAssertTrue(app.buttons["Tab options"].disappears())
    }

    @MainActor func testClearingATabSearchKeepsItOpen() {
        app.buttons["Tabs"].firstMatch.tap()
        chooseTabOption("Search Tabs")
        waitForAddressKeyboard()
        app.textFields["Search tabs"].firstMatch.typeText("nowhere")
        let match = app.buttons["Start Page"].firstMatch
        XCTAssertTrue(match.disappears())
        let clear = app.buttons["Clear search"]
        XCTAssertTrue(clear.appears())
        clear.tap()
        XCTAssertTrue(match.appears(), "Clearing the search must list every tab again")
        XCTAssertTrue(app.buttons["End tab search"].isHittable)
    }

    @MainActor func testTabActionsCanSelectAndCloseAStackCard() {
        let card = openBlankPrivateTab()
        app.buttons["Tabs"].firstMatch.tap()
        chooseTabOption("Tab Actions")
        chooseMenuItem("Select Tabs")
        XCTAssertTrue(card.appears())
        card.tap()
        let actions = app.buttons["Selected tab actions, 1 selected"]
        XCTAssertTrue(actions.appears())
        actions.tap()
        chooseMenuItem("Close 1 Tab")
        XCTAssertTrue(card.disappears())
        XCTAssertTrue(app.buttons["New private tab"].isHittable)
    }

    func testSwipingATileLeftClosesTheTab() {
        configure(["-xenon.tabs.layout": "Tiles"])
        let card = openBlankPrivateTab()
        app.buttons["Tabs"].firstMatch.tap()
        XCTAssertTrue(card.appears())
        card.swipeLeft()
        XCTAssertTrue(card.disappears())
        // The swipe took the card and did not turn the page: the private tabs are still up, now empty.
        XCTAssertTrue(app.buttons["New private tab"].exists)
    }

    /// Opens the overview on a page whose card shows its picture, and returns the resting frames of the card, that
    /// picture and the button that closes the card.
    private func cardFrames(titled title: String) throws -> (card: CGRect, picture: CGRect, close: CGRect) {
        launchOntoRestoredPage(try readingFixture(title: title), title: title)
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Long article"].appears())
        app.buttons["Tabs"].firstMatch.tap()
        let card = app.buttons[title].firstMatch
        let picture = card.images["browser.pagePreview"]
        XCTAssertTrue(picture.appears())
        let close = app.buttons["Close " + title].firstMatch
        close.waitForRest()
        attachScreenshot()
        return (card.frame, picture.frame, close.frame)
    }

    func testCloseStaysOffAWrappedStackTitleAtTheLargestTextSize() throws {
        configure(["-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryAccessibilityXXXL"])
        let frames = try cardFrames(titled: "A reading fixture whose title wraps onto another line")
        XCTAssertGreaterThanOrEqual(frames.close.minY, frames.picture.minY - 1, "Close covers the title above the page")
        XCTAssertGreaterThanOrEqual(frames.close.minX, frames.picture.minX - 1)
    }

    func testCloseStaysInsideItsTile() throws {
        configure(["-xenon.tabs.layout": "Tiles"])
        let frames = try cardFrames(titled: "Reading fixture")
        XCTAssertTrue(frames.card.insetBy(dx: -1, dy: -1).contains(frames.close),
                      "Close at \(frames.close) leaves its tile at \(frames.card)")
    }

    /// The Duo's status band is 82 points tall and holds one line of ordinary text.
    func testALargePageTitleStandsBelowTheClockOnTheDuoCover() throws {
        configure(["-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryAccessibilityXXXL"])
        try requireDuoCover()
        app.buttons["Tabs"].firstMatch.tap()
        let page = app.segmentedControls.buttons["Private"]
        XCTAssertTrue(page.appears())
        page.tap()
        let heading = app.staticTexts["Private"].firstMatch
        XCTAssertTrue(heading.appears())
        heading.waitForRest()
        attachScreenshot()
        XCTAssertGreaterThanOrEqual(heading.frame.minY, 82, "The title runs into the status band")
        // The picture over an empty page's words is 90 points tall, and VoiceOver skips it.
        let picture = app.staticTexts["Private Browsing"].frame.minY - 90
        XCTAssertGreaterThanOrEqual(picture, heading.frame.maxY, "The empty page covers the title")
        // A held drag moves the page with the finger. A loaded simulator can drop most of a quick swipe.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)),
                   withVelocity: .slow, thenHoldForDuration: 0.2)
        let purpose = app.staticTexts["Private tabs stay out of your history, and their cookies go when you close them."]
        XCTAssertTrue(settles { purpose.frame.maxY <= page.frame.minY },
                      "The controls at \(page.frame) cover the end of the explanation at \(purpose.frame)")
    }

    func testAnEmptyTabListSaysWhatPrivateTabsAreFor() {
        configure(["-xenon.tabs.opens": "Tab List"])
        app.buttons["Tabs"].firstMatch.tap()
        let side = app.buttons["Show private tabs"]
        XCTAssertTrue(side.appears())
        side.tap()
        let purpose = "Private tabs stay out of your history, and their cookies go when you close them."
        XCTAssertTrue(app.staticTexts[purpose].appears())
        attachScreenshot()
    }

    func testClosingTheLastTabInTheListOffersItBack() throws {
        configure(["-xenon.tabs.opens": "Tab List", "-xenon.notifications.undoClose.seconds": "3"])
        launchOntoRestoredPage(try readingFixture(title: "Closed article"), title: "Closed article")
        app.buttons["Tabs"].firstMatch.tap()
        let row = app.cells.buttons["Closed article"].firstMatch
        XCTAssertTrue(row.appears())
        row.waitForRest()
        row.swipeLeft()
        // A full swipe can already close a narrow row.
        let delete = app.buttons["Delete"].firstMatch
        if delete.exists { delete.tap() }
        XCTAssertTrue(row.disappears())
        let empty = app.staticTexts["No Tabs"].firstMatch
        XCTAssertTrue(settles { empty.exists && empty.isHittable }, "The emptied list is blank")
        // With no tab left the overview stands behind the list and offers the tab too. The list's button is in front.
        let reopen = app.buttons.matching(identifier: "Reopen last closed tab").element(boundBy: 1)
        XCTAssertTrue(settles { reopen.exists && reopen.isHittable }, "The list stopped offering the tab with its notice")
        attachScreenshot()
        reopen.tap()
        XCTAssertTrue(empty.disappears())
    }

    func testALongPressOnNewTabOffersToCloseThePagesTabs() {
        let card = openBlankPrivateTab()
        closeTabsFromShortcut(privateTab: true)
        XCTAssertTrue(card.disappears())
        XCTAssertTrue(app.buttons["New private tab"].isHittable)
    }

    func testClosingTheLastTabLeavesNoTabsUntilOneIsOpened() {
        openSettingsFromEmptyOverview()
        app.buttons["Done"].tap()
        let empty = app.staticTexts["No Tabs"]
        XCTAssertTrue(empty.appears())
        app.buttons["New tab"].firstMatch.tap()
        XCTAssertTrue(empty.disappears())
        XCTAssertTrue(app.textFields.firstMatch.appears())
    }

    @MainActor func testPageNoticesStayCenteredAboveTheAddressWithASideRail() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.onRight": "YES",
                   "-xenon.pill.buttons": "newTab,closeTab,handle,tabs,search,darkPage",
                   "-xenon.pill.fraction": "1", "-xenon.defaultBrowser.offerDone": "YES",
                   "-xenon.address.folded": "Bottom", "-xenon.address.open": "Bottom"])
        app.buttons["New Tab"].firstMatch.tap()
        waitForAddressKeyboard()
        endAddressEditing()
        app.buttons["Close Tab"].firstMatch.tap()
        // Undo Close exposes the full shared notification pill as a single accessible button.
        let notice = app.buttons["Undo close tab"]
        let center = windowFrame.midX
        notice.waitForFrame { abs($0.midX - center) <= 1 }
        let frame = notice.frame
        XCTAssertEqual(frame.midX, windowFrame.midX, accuracy: 1, "The rail must not shift a notice that fits")
        XCTAssertLessThan(frame.maxX, app.buttons["Dark Page"].firstMatch.frame.minX)
        XCTAssertLessThan(frame.maxY, app.textFields.firstMatch.frame.minY)
    }

    func testUndoReopensTheClosedPageAlongsideItsNeighbor() throws {
        let url = try readingFixture(title: "Closed article")
        // The toolbar's New Tab keeps the privacy of the launch's regular Start Page, like the menu's.
        let newTab = app.buttons["New Tab"].firstMatch
        XCTAssertTrue(newTab.appears())
        newTab.tap()
        waitForAddressKeyboard()
        openAddress(url.absoluteString)
        let article = app.webViews.firstMatch.staticTexts["Long article"]
        XCTAssertTrue(article.appears())
        let tabs = app.buttons["Tabs"].firstMatch
        let count = try XCTUnwrap(tabs.value as? String)
        tabs.tap()
        app.buttons["Close Closed article"].firstMatch.tap()
        let undo = app.buttons["Undo close tab"].firstMatch
        XCTAssertTrue(undo.appears())
        awaitFixtureResponse(for: "/", createsPage: true) { undo.tap() }
        XCTAssertTrue(article.appears())
        XCTAssertEqual(tabs.value as? String, count)
    }

    func testUndoCloseStaysUsableBesideAnUnexpectedCloseNotice() throws {
        configure(["-xenon.feedback.activeSession": UUID().uuidString, "-xenon.pill.bottom": "NO",
                   "-xenon.pill.buttons": "closeTab,handle,tabs", "-xenon.notifications.undoClose.seconds": "-1"])
        launchOntoRestoredPage(try readingFixture(), title: "Closed article", afterBlankTab: true)
        let article = app.webViews.firstMatch.staticTexts["Long article"]
        XCTAssertTrue(article.appears(), "The restored article did not draw")
        let report = app.buttons["Send Report"]
        XCTAssertTrue(report.appears(), "The interrupted session did not offer a report")
        let close = app.buttons["Close Tab"].firstMatch
        close.waitForRest()
        close.tap()
        let undo = app.buttons["Undo close tab"]
        XCTAssertTrue(undo.appears(), "The report offer hid Undo Close")
        XCTAssertTrue(report.exists, "Closing a tab consumed the report offer")
        undo.waitForRest()
        awaitFixtureResponse(for: "/", createsPage: true) { undo.tap() }
        XCTAssertTrue(article.appears(), "Undo did not restore the closed article")
        XCTAssertTrue(undo.disappears(), "Undo Close stayed after restoring the tab")
        let dismiss = app.buttons["Dismiss crash report"]
        dismiss.waitForRest()
        dismiss.tap()
        XCTAssertTrue(report.disappears(), "The report offer could not be dismissed")
        XCTAssertFalse(app.navigationBars["Send Feedback"].exists, "Undo or Dismiss opened the report")
    }
}
