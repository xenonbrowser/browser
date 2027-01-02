import XCTest

final class PageToolsUITests: BrowserUITests {
    func testReaderChoosesAnInstalledFont() throws {
        orientation = .portrait
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.buttons": "tabs,handle,reader"],
                  usingSavedValuesFor: ["-xenon.reader.font"])
        _ = try launchOntoReadingFixture(path: "reader-auto")
        openReader().tap()
        XCTAssertTrue(app.buttons["Sepia"].appears(), "Reader Appearance did not open")
        let fonts = app.buttons["Installed Fonts"]
        XCTAssertTrue(fonts.appears(), "Reader must offer fonts beyond its five presets")
        let family = app.staticTexts["American Typewriter"].firstMatch
        XCTAssertTrue(SystemView.fontPicker.shows(family) { fonts.tap() }, "The font picker did not show installed families")
        family.waitForRest()
        attachScreenshot(named: "Installed fonts")
        family.tap()
        XCTAssertTrue(settles { fonts.exists && fonts.value as? String == "American Typewriter" },
                      "Reader Appearance did not adopt the selected family")
        attachScreenshot(named: "Reader with American Typewriter")
    }

    private func openPageToolsAtScreenshot() {
        openPageMenu()
        chooseMenuItem("More Page Tools")
        // A phone exposes only the first rows until the submenu scrolls.
        let pageTools = app.collectionViews.containing(.button, identifier: "Website Settings").firstMatch
        guard pageTools.appears() else { return XCTFail("More Page Tools did not open") }
        if !pageTools.buttons["Full Page Screenshot"].exists { pageTools.swipeUp(velocity: .fast) }
    }

    func testFullPageScreenshotOpensShareSheet() throws {
        _ = try openReadingFixture(path: "reader-scroll")
        openPageToolsAtScreenshot()
        let menu = app.collectionViews.buttons
        guard menu["Export PDF"].firstMatch.appears() else { return XCTFail("Missing page tools") }
        guard menu["Full Page Screenshot"].firstMatch.exists else {
            return XCTFail("Full Page Screenshot is missing beside Export PDF")
        }
        attachScreenshot(named: "More Page Tools")
        chooseMenuItem("Full Page Screenshot")
        let sheet = app.otherElements["ShareSheet.RemoteContainerView"].firstMatch
        XCTAssertTrue(sheet.appears(), "Full Page Screenshot must open the system share sheet")
        sheet.waitForRest()
        attachScreenshot(named: "Share full page")
    }

    func testMoreToolbarButtonsOpensMarkup() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": "printPage,exportPDF,markup",
                   "-xenon.pill.buttons": "tabs,handle,newPrivateTab"])
        _ = try openReadingFixture()
        let more = app.buttons["More Toolbar Buttons"]
        guard more.appears() else { return XCTFail("Page output kept in More needs its menu") }
        more.tap()
        XCTAssertTrue(SystemView.quickLook.shows(app.navigationBars["Page"]) { chooseMenuItem("Markup") },
                      "Markup must open the page's PDF for editing")
    }

    func testWebsiteSettingsStaysOffTheFoldAndTheToolbar() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.onRight": "NO", "-xenon.pill.buttons": "tabs,handle,siteSettings"])
        _ = try launchOntoReadingFixture()
        try setDuoPosture(.book)
        let tabs = app.buttons["Tabs"].firstMatch
        XCTAssertTrue(tabs.appears())
        app.buttons["Website Settings"].firstMatch.tapAfterFold()
        let bar = app.navigationBars["Website Settings"]
        let fold = windowFrame.midX
        XCTAssertLessThan(tabs.frame.maxX, fold)
        bar.waitForFrame { $0.minX > fold }
        bar.waitForRest()
        attachScreenshot(named: "Book Website Settings")

        try setDuoPosture(.laptop)
        let middle = windowFrame.midY
        bar.waitForFrame { $0.minY > middle }
        bar.waitForRest()
        attachScreenshot(named: "Laptop Website Settings")
        XCTAssertTrue(settles { bar.buttons["Close"].isHittable }, "The lower half must offer Close")
    }

    func testReaderExplainsWhenThePageHasNoArticle() throws {
        configure(["-xenon.address.open": "Bottom", "-xenon.address.folded": "Bottom"])
        let page = try openReadingFixture()
        openPageMenu()
        app.buttons["Show Reader"].tap()

        XCTAssertTrue(app.staticTexts["Reader isn’t available for this page."].appears())
        XCTAssertTrue(page.staticTexts["Long article"].exists)
        // This page notice stays until dismissed, so the check doesn't race a timed banner.
        let dismiss = app.buttons["Dismiss Reader notice"].firstMatch
        dismiss.waitForRest()
        let shown = dismiss.frame
        page.swipeUp(onceDrawn: page.staticTexts["Long article"])
        XCTAssertTrue(app.buttons["Show toolbars"].appears())
        dismiss.waitForRest()
        XCTAssertGreaterThan(dismiss.frame.midY, shown.midY, "The notice must follow the address down")
        app.buttons["Show toolbars"].firstMatch.tap()
        dismiss.waitForFrame { $0.matches(shown) }
        // swipeDown on this short label travels only six points. Drag from its center across the bar.
        let start = app.staticTexts["Reader isn’t available for this page."]
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 58)),
                    withVelocity: XCUIGestureVelocity(480), thenHoldForDuration: 0)
        XCTAssertTrue(dismiss.disappears(), "A downward swipe must dismiss the notice")
    }

    func testSecondPaneWebsiteSettingsReportItsPrivatePage() throws {
        // Toolbar buttons open the private tab and the second pane's Website Settings in one tap each, not a walk
        // through the page menu and a submenu. The menu item runs the same pane action.
        configure(["-xenon.pill.buttons": "tabs,newPrivateTab,siteSettings"])
        let url = try readingFixture(title: "Companion fixture")
        let bookmark = "62E01356-D3F5-4CB1-A59B-639339DA3DE5"
        seedLibrary("-browser.bookmarks.v1", Data("""
        [{"id":"\(bookmark)","title":"Primary fixture","url":"\(url.absoluteString)primary","createdAt":720014400}]
        """.utf8))
        openPrivateTab()
        openAddress(url.absoluteString)
        let companion = app.webViews.staticTexts["Long article"]
        XCTAssertTrue(companion.appears())
        // A widget's link to a saved page opens it in a regular tab in front. Through the page menu and the address
        // it took 10 s of a hosted iPad's 30 s budget (XEN-385). WebKit launches the page's process cold, up to 4 s,
        // so the page loads while the test opens the split.
        let saved = try XCTUnwrap(URL(string: "xenon://bookmark/" + bookmark))
        awaitFixtureResponse(for: "/primary", createsPage: true) {
            XCUIDevice.shared.system.open(saved)
            XCTAssertTrue(companion.disappears(), "The saved page's tab did not come forward")
            app.buttons["Tabs"].firstMatch.tap()
            app.segmentedControls.buttons["Private"].tap()
            app.buttons["Private tab, Companion fixture"].firstMatch.press(forDuration: 1)
            app.buttons["Open in Split View"].tap()
        }
        XCTAssertTrue(app.webViews.staticTexts["Primary page"].appears())
        let settings = app.buttons.matching(identifier: "Website Settings").element(boundBy: 1)
        XCTAssertTrue(settings.appears())
        settings.tap()
        XCTAssertTrue(app.navigationBars["Website Settings"].appears())
        let report = app.buttons["Report a Problem with This Page"]
        revealSettingsControl(report)
        report.tap()
        XCTAssertTrue(app.navigationBars["Report a Problem"].appears())
        XCTAssertTrue(app.staticTexts[url.absoluteString].appears())
    }
}
