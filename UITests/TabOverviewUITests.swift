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

    private func openSplitPages() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.tabs.opens": "Tab Overview"])
        let url = try readingFixture()
        seedLibrary("-browser.session.v1", Data("""
            [{"title":"Reading fixture","url":"\(url.absoluteString)companion"},
             {"title":"Primary fixture","url":"\(url.absoluteString)primary","selected":true}]
            """.utf8))
        awaitFixtureResponse(for: "/primary", relaunches: true) { _ = app }
        XCTAssertTrue(app.webViews.staticTexts["Primary page"].appears())
        openPageMenu()
        awaitFixtureResponse(for: "/companion", createsPage: true) {
            chooseMenuItem("Tab Actions", "Open Split View")
        }
        assertSplitPagesReadable()
    }

    private func assertSplitPagesReadable(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.webViews.staticTexts["Primary page"].appears(), file: file, line: line)
        XCTAssertTrue(app.webViews.staticTexts["Long article"].appears(), file: file, line: line)
        XCTAssertTrue(app.webViews.textFields.firstMatch.appears(), file: file, line: line)
    }

    private func assertSplitPagesHidden(file: StaticString = #filePath, line: UInt = #line) {
        // WebKit can leave an empty container in the tree. Check the documents' text and editable content.
        XCTAssertTrue(app.webViews.staticTexts.firstMatch.disappears(), "VoiceOver can still read page text",
                      file: file, line: line)
        XCTAssertFalse(app.webViews.textFields.firstMatch.exists, "VoiceOver can still edit the page",
                       file: file, line: line)
    }

    func testTabOverviewHidesBothSplitPagesFromVoiceOver() throws {
        try openSplitPages()
        let tabs = app.buttons["Tabs"].firstMatch
        tabs.waitForRest()
        tabs.tap()
        let card = app.buttons["Primary fixture"].firstMatch
        XCTAssertTrue(card.appears())
        card.waitForRest()
        attachScreenshot(named: "Tabs over Split View")
        assertSplitPagesHidden()
        card.tap()
        XCTAssertTrue(card.disappears())
        assertSplitPagesReadable()
    }

    func testToolbarEditorHidesBothSplitPagesFromVoiceOver() throws {
        try openSplitPages()
        let items = app.descendants(matching: .any)
        let handle = items["Toolbar handle"].firstMatch
        handle.waitForRest()
        handle.press(forDuration: toolbarHold)
        let grip = items["toolbar.slot.handle"].firstMatch
        XCTAssertTrue(grip.appears())
        grip.waitForRest()
        attachScreenshot(named: "Toolbar editor over Split View")
        assertSplitPagesHidden()
        grip.tap()
        XCTAssertTrue(grip.disappears())
        assertSplitPagesReadable()
    }

    func testBookKeepsTheStackAndTabControlsOnTheChosenSide() throws {
        configure(["-xenon.pill.onRight": "YES", "-xenon.pill.bottom": "NO"])
        try setDuoPosture(.book)
        let tabs = app.buttons["Tabs"].firstMatch
        XCTAssertTrue(tabs.appears())
        tabs.waitForRest()
        tabs.tap()
        let card = app.buttons["Start Page"].firstMatch
        XCTAssertTrue(card.appears())
        card.waitForRest()
        attachScreenshot(named: "Book stack")
        let fold = windowFrame.midX
        XCTAssertGreaterThan(card.frame.minX, fold)
        XCTAssertGreaterThan(app.buttons["Tab options"].frame.minX, fold)
        XCTAssertGreaterThan(app.segmentedControls.firstMatch.frame.minX, fold)
    }

    func testSwipingAcrossTheAddressFieldSelectsThePreviousTab() throws {
        let article = try openReadingFixture().staticTexts["Long article"]
        openPrivateTab()
        XCTAssertTrue(app.staticTexts["Private Browsing"].appears())
        // A new tab starts with its address being typed; the swipe belongs to the address at rest.
        let address = app.textFields.firstMatch
        endAddressEditing(resting: address)
        address.dragPageRight()
        XCTAssertTrue(article.appears())
    }

    func testSwipingTheTabOverviewMovesBetweenThePrivateAndTheRegularTabs() {
        app.buttons["Tabs"].firstMatch.tap()
        let regular = app.buttons["Start Page"].firstMatch
        XCTAssertTrue(regular.appears())
        // A drag across a card browses the stack. Drag the group page above its picker instead.
        let pager = app.scrollViews["browser.previewGrid"]
        let picker = app.segmentedControls.firstMatch
        pager.dragPageRight(above: picker)
        // A page with no tabs says what it is for, and has no tab to go back to.
        let purpose = "Private tabs stay out of your history, and their cookies go when you close them."
        XCTAssertTrue(app.staticTexts[purpose].appears())
        XCTAssertTrue(app.buttons["New private tab"].exists)
        pager.dragPageLeft(above: picker)
        XCTAssertTrue(app.buttons["New tab"].appears())
        XCTAssertTrue(regular.isHittable)
    }

    /// A private tab on its Start Page, for checks of the stack itself. Load a page only when a check reads it: on
    /// hosted iPads its load was the stage that failed before any gesture ran.
    /// Tabs is at rest on return: tapped while the toolbar slid back, the tap once landed on the button above it.
    @MainActor
    private func openBlankPrivateTab() -> XCUIElement {
        openPrivateTab()
        endAddressEditing(resting: app.buttons["Tabs"].firstMatch)
        return app.buttons["Private tab, Start Page"].firstMatch
    }

    /// Two blank private tabs, the older one centered. The stack opens on the tab in use, whose card is the selected
    /// one, so the two tell apart without a page. Opening a page took up to a third of a hosted iPad's 30 s budget.
    @MainActor
    private func centerOlderPrivateTab() -> (older: XCUIElement, current: XCUIElement) {
        _ = openBlankPrivateTab()
        _ = openBlankPrivateTab()
        app.buttons["Tabs"].firstMatch.tap()
        func card(inUse: Bool) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label == 'Private tab, Start Page' AND isSelected == %@",
                                             NSNumber(value: inUse)))
                .firstMatch
        }
        let (older, current) = (card(inUse: false), card(inUse: true))
        let center = windowFrame.midX
        current.waitForFrame { abs($0.midX - center) <= 2 }
        current.dragPageRight()
        older.waitForFrame { abs($0.midX - center) <= 2 }
        return (older, current)
    }

    @MainActor
    func testStackBrowsesSidewaysAndClosesTheCenteredTabUpward() {
        let (older, current) = centerOlderPrivateTab()
        older.swipeUp()
        XCTAssertTrue(older.disappears())
        XCTAssertTrue(current.isHittable)
        XCTAssertEqual(current.frame.midX, windowFrame.midX, accuracy: 2)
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
        app.alerts.buttons["Cancel"].answerAlert()
        XCTAssertTrue(card.isHittable)
        XCTAssertEqual(card.frame.midX, windowFrame.midX, accuracy: 2)
    }

    @MainActor
    func testConfirmingAPullInPrivateClosesOnlyThePrivateStack() {
        let (older, current) = centerOlderPrivateTab()
        let regular = app.segmentedControls.buttons.element(boundBy: 1)
        let before = regular.label
        pullPastFirstCard(older)
        let confirm = app.alerts.buttons["Close All 2 Private Tabs"]
        XCTAssertTrue(confirm.appears())
        confirm.answerAlert()
        XCTAssertTrue(older.disappears())
        XCTAssertTrue(current.disappears())
        XCTAssertTrue(app.buttons["New private tab"].exists)
        XCTAssertEqual(regular.label, before)
    }

    @MainActor func testTabSearchKeepsAMatchReadableAndTappableAboveTheKeyboard() {
        orientation = .portrait
        let match = openBlankPrivateTab()
        app.buttons["Tabs"].firstMatch.tap()
        chooseTabOption("Search Tabs")
        waitForAddressKeyboard()
        let field = app.textFields["Search tabs"].firstMatch
        field.typeText("start")
        XCTAssertTrue(match.appears())
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            self.orientation = orientation
            waitForAddressKeyboard()
            XCTAssertGreaterThan(match.frame.width, field.frame.width / 2, "The match needs room for its title")
            XCTAssertLessThanOrEqual(match.frame.maxY, app.keyboards.firstMatch.frame.minY)
            XCTAssertTrue(match.isHittable)
        }
        match.tap()
        XCTAssertTrue(app.buttons["Tab options"].disappears())
    }

    func testSwipingATileLeftClosesTheTab() {
        configure(["-xenon.tabs.layout": "Tiles"])
        let card = openBlankPrivateTab()
        app.buttons["Tabs"].firstMatch.tap()
        XCTAssertTrue(card.appears())
        card.dragLeft()
        XCTAssertTrue(card.disappears())
        // The swipe took the card and did not turn the page: the private tabs are still up, now empty.
        XCTAssertTrue(app.buttons["New private tab"].exists)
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
}
