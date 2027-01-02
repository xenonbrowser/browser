import XCTest

final class SettingsUITests: BrowserUITests {
    func testFirstFlatDuoLaunchNamesBothToolbarLayouts() throws {
        configure(["-xenon.device.folds": "NO"])
        launchSettings("toolbars")
        try setDuoPosture(.open)
        let picker = app.segmentedControls.firstMatch
        XCTAssertTrue(picker.appears())
        picker.waitForRest()
        attachScreenshot(named: "Flat Duo toolbars")
        XCTAssertTrue(picker.buttons["Unfolded"].isSelected, picker.debugDescription)
        XCTAssertTrue(picker.buttons["Folded"].exists)
    }

    func testPullingSettingsToTheTopFillsTheWindow() {
        launchSettings("haptics")
        let page = app.descendants(matching: .any)["Haptic Strength"].firstMatch
        XCTAssertTrue(page.appears())
        func pull(_ handle: XCUIElement, by distance: CGFloat) {
            handle.waitForRest()
            // Slowly and beside the handle, where iPadOS would move the window instead.
            let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)).withOffset(CGVector(dx: -70, dy: 10))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                        withVelocity: 120, thenHoldForDuration: 0.3)
        }
        let row = app.buttons["Haptics"].firstMatch
        pull(app.buttons["Full Screen"], by: -80)
        row.waitForFrame { $0.maxX < page.frame.minX }
        attachScreenshot(named: "Full Screen Settings")
        pull(app.buttons["Exit Full Screen"], by: 140)
        XCTAssertTrue(app.buttons["Full Screen"].appears(), "A pull down must bring the sheet back")
        XCTAssertFalse(row.exists, "The sheet shows one page at a time")
        XCTAssertTrue(page.exists, "The sheet must keep the page")
    }

    func testFoldingKeepsSettingsAndPutsItsListBesideThePage() throws {
        launchSettings("haptics")
        try setDuoPosture(.open)
        let page = app.descendants(matching: .any)["Haptic Strength"].firstMatch
        XCTAssertTrue(page.appears())
        try setDuoPosture(.book)
        let row = app.buttons["Haptics"].firstMatch
        let fold = windowFrame.midX
        row.waitForFrame { $0.maxX < fold }
        page.waitForFrame { $0.minX > fold }
        XCTAssertTrue(row.isSelected, "The list must mark the page beside it")
        attachScreenshot(named: "Book Settings")

        app.buttons["Search Settings"].firstMatch.tapAfterFold()
        let field = app.textFields["Search Settings"]
        XCTAssertTrue(field.appears())
        app.typeText("toolbar buttons")
        let result = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Toolbar Buttons, in '")).firstMatch
        XCTAssertTrue(result.appears())
        result.tap()
        let toolbars = app.navigationBars["Toolbars & Menus"]
        toolbars.waitForFrame { $0.minX > fold }

        try setDuoPosture(.open)
        XCTAssertTrue(settles { !result.exists }, "An open Duo shows one page at a time")
        toolbars.waitForRest()
        toolbars.buttons.firstMatch.tapAfterFold()
        XCTAssertTrue(result.appears(), "Unfolding must keep the search")
        result.waitForRest()
        result.tap()
        toolbars.waitForRest()

        try setDuoPosture(.laptop)
        let middle = windowFrame.midY
        result.waitForFrame { $0.maxY < middle }
        toolbars.waitForFrame { $0.minY > middle }
        XCTAssertEqual(field.value as? String, "toolbar buttons")
        toolbars.waitForRest()
        XCTAssertTrue(settles { app.buttons["Close"].firstMatch.isHittable }, "The lower half must offer Close")
        attachScreenshot(named: "Laptop Settings")
    }

    private func captureHighlight(_ name: String) {
        attachScreenshot(named: name)
    }

    func testResizingKeepsTheSecondHighlightInView() {
        orientation = .portrait
        configure(["-xenon.version": "0.0.0", "-xenon.highlights.seen": "()",
                   "-xenon.toolbars.width": "34", "-xenon.toolbars.height": "88"])
        let title = app.staticTexts["Choose what stays visible"]
        let height = app.sliders["Edge Tab Height"].firstMatch
        app.buttons["Next"].tap()
        XCTAssertTrue(title.appears())
        XCTAssertTrue(height.appears())
        captureHighlight("Narrow window")
        let narrow = height.frame
        let hinge = simulatorHinge()
        if hinge != nil {
            fold(to: .pi)
        } else {
            orientation = .landscapeLeft
        }
        XCTAssertTrue(title.appears())
        // Nothing takes touches while the system fades the inner display in.
        XCTAssertTrue(settles { title.isHittable }, "The selected page must stay on screen after resizing")
        title.waitForRest()
        captureHighlight("Expanded window")
        let close = app.buttons["Close What’s New"].frame
        let next = app.buttons["Next"].frame
        XCTAssertEqual(title.frame.midX, (close.midX + next.midX) / 2, accuracy: 8,
                       "Page two should stay centered above its navigation, without a slice of page three")
        if hinge != nil {
            XCTAssertTrue(height.isHittable, "The inner screen should show both sliders without scrolling")
            XCTAssertLessThanOrEqual(height.frame.maxY, next.minY)
            fold(to: .zero)
        }
        orientation = .portrait
        XCTAssertTrue(settles { title.isHittable && height.isHittable }, "The selected page must stay on screen after returning")
        title.waitForRest()
        height.waitForRest()
        captureHighlight("Restored window")
        XCTAssertEqual(height.frame.midX, narrow.midX, accuracy: 1)
        XCTAssertLessThanOrEqual(height.frame.maxY, app.buttons["Next"].frame.minY,
                                 "The full 34 × 88 Edge Tab preview and both sliders should fit")
    }

    private var walkthroughForwardEdge: XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.21))
    }

    func testLaptopKeepsTheWelcomeLessonBelowTheFold() throws {
        configure(["-xenon.walkthrough.seen": "NO"])
        try setDuoPosture(.laptop)
        let welcome = app.staticTexts["Welcome to Xenon"]
        // The window reaches portrait before the full-screen cover finishes turning.
        let center = windowFrame.midX
        welcome.waitForFrame { abs($0.midX - center) <= 1 }
        welcome.waitForRest()
        attachScreenshot(named: "Laptop welcome")
        XCTAssertGreaterThan(welcome.frame.minY, windowFrame.midY)
    }

    func testWalkthroughEssentialsKeepPracticeGesturesOnTheirPage() throws {
        orientation = .portrait
        configure(["-xenon.walkthrough.seen": "NO", "-xenon.pill.bottom": "NO",
                   "-xenon.toolbars.height": "80",
                   "-xenon.pill.buttons": "backForward,handle,share,tabs", "-xenon.pill.onRight": "YES"],
                  usingSavedValuesFor: ["-xenon.toolbars.hide", "-xenon.toolbars.hide.open"])
        let welcome = app.staticTexts["Welcome to Xenon"]
        let toolbars = app.staticTexts["Hide the toolbars"]
        XCTAssertTrue(welcome.appears())
        let center = app.frame.midX
        welcome.dragPageLeft()
        XCTAssertTrue(toolbars.appears(), "Swiping the welcome page should advance to Hide the toolbars")
        toolbars.waitForFrame { abs($0.midX - center) <= 1 }
        toolbars.dragPageRight()
        XCTAssertTrue(welcome.appears())
        welcome.waitForFrame { abs($0.midX - center) <= 1 }
        let address = app.staticTexts["xenonbrowser.com"]
        address.dragLeft()
        XCTAssertTrue(app.staticTexts["example.org"].appears())
        XCTAssertTrue(welcome.exists)

        let forward = walkthroughForwardEdge
        let back = app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.21))
        forward.tap()
        // A programmatic page change exposes its controls while they are still sliding.
        toolbars.waitForFrame { abs($0.midX - center) <= 1 }
        let handle = app.buttons["Hide toolbars"]
        let edge = handle.frame.minX
        handle.tap()
        let restore = app.buttons["Show toolbars"]
        restore.waitForFrame { abs($0.height - 88) <= 1 }
        XCTAssertGreaterThan(restore.frame.midX, edge, "The restore arrow belongs on the same edge as the hidden buttons")
        restore.tap()
        XCTAssertTrue(handle.appears())
        let hiding = app.buttons["Hide Toolbars"]
        let original = try XCTUnwrap(hiding.value as? String)
        let choice = original == "Never" ? "Until tapped" : "Never"
        hiding.tap()
        app.buttons[choice].tap()
        let next = app.buttons["Next"]
        next.tap()
        let tabs = app.staticTexts["Your tabs"]
        XCTAssertTrue(tabs.appears())
        back.tap()
        XCTAssertTrue(hiding.appears())
        XCTAssertEqual(hiding.value as? String, choice)
        next.tap()
        tabs.waitForFrame { abs($0.midX - center) <= 1 }
        app.buttons["Show Tabs"].tap()
        let sample = app.staticTexts["example.org"]
        XCTAssertTrue(sample.appears())
        sample.dragLeft()
        XCTAssertTrue(sample.disappears())
        XCTAssertTrue(tabs.exists)
        next.tap()
        app.staticTexts["The page menu"].waitForFrame { abs($0.midX - center) <= 1 }
        app.buttons["Practice page menu"].tap()
        let reader = app.buttons["Reader"]
        XCTAssertTrue(reader.appears())
        reader.tap()
        XCTAssertTrue(settles { reader.isSelected })
        next.tap()
        XCTAssertTrue(app.staticTexts["Search"].appears())
        next.tap()
        XCTAssertTrue(app.staticTexts["Privacy"].appears())
        next.tap()
        XCTAssertTrue(app.staticTexts["Dark Pages"].appears())
        next.tap()
        XCTAssertTrue(app.staticTexts["You’re set"].appears())
        forward.tap()
        XCTAssertTrue(app.buttons["Finish walkthrough"].isHittable)
    }

    /// The hosted editors verify the individual bindings. Only a new app process can
    /// prove that startup leaves all three saved choices intact. Share one restart.
    func testSavedSettingsSurviveColdRelaunch() throws {
        orientation = .portrait
        // Present the same readers of the saved preferences on both launches.
        configure(["-xenon.highlights.pending": #"("hidden-toolbars","reader-appearance")"#,
                   "-xenon.highlights.seen": "()", "-xenon.pill.bottom": "NO",
                   "-xenon.pill.buttons": "handle,settings"],
                  usingSavedValuesFor: ["-xenon.toolbars.hidden", "-xenon.reader.theme", "-xenon.haptics.strength"])

        func button(_ name: String) -> XCUIElement {
            let item = app.buttons[name].firstMatch
            XCTAssertTrue(item.appears(), name)
            item.waitForRest()
            return item
        }
        func haptics() -> XCUIElement {
            let finish = button("Finish What’s New")
            finish.tap()
            XCTAssertTrue(finish.disappears())
            button("Settings").tap()
            openSettingsPage("Haptics")
            return button("Try Haptics")
        }

        let hidden = button("Hidden Toolbars")
        let previous = try XCTUnwrap(hidden.value as? String)
        let toolbar = previous == "Edge Tab" ? "Address Pill" : "Edge Tab"
        hidden.tap()
        button(toolbar).tap()
        XCTAssertTrue(settles { hidden.value as? String == toolbar })
        button("Next").tap()
        let paper = button("Sepia").isSelected ? "Sky" : "Sepia"
        let swatch = button(paper)
        swatch.tap()
        XCTAssertTrue(settles { swatch.isSelected })
        let preview = haptics()
        // The startup default enables previews. Always persist a change to Off.
        if !preview.isEnabled {
            button("Haptic Strength").tap()
            button("Strong").tap()
            XCTAssertTrue(settles { preview.isEnabled })
        }
        button("Haptic Strength").tap()
        button("Off").tap()
        XCTAssertTrue(settles { !preview.isEnabled })

        try relaunch()
        XCTAssertEqual(button("Hidden Toolbars").value as? String, toolbar)
        button("Next").tap()
        XCTAssertTrue(button(paper).isSelected)
        XCTAssertFalse(haptics().isEnabled)
    }

    func testSkippedWalkthroughStaysClosedAfterRelaunch() throws {
        orientation = .portrait
        configure(["-xenon.walkthrough.seen": "NO"])
        let welcome = app.staticTexts["Welcome to Xenon"]
        XCTAssertTrue(welcome.appears(), "The first window should welcome a new user")
        app.buttons["Skip walkthrough"].tap()
        XCTAssertTrue(app.buttons["Xenon menu"].appears(within: controlTimeout))
        XCTAssertFalse(app.buttons["Send Feedback"].exists)
        try relaunchUsingSavedValue(for: "-xenon.walkthrough.seen")
        // The walkthrough covers the window from launch, so the page menu opens only once it stayed closed.
        openPageMenu()
        XCTAssertFalse(welcome.exists)
    }

    func testSettingsSurface() {
        openPageMenu()

        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.appears(within: controlTimeout))
        settings.tap()

        // Settings is a sheet over the page, closed with its checkmark.
        XCTAssertTrue(app.buttons["Done"].appears(within: controlTimeout))
        let appIcon = app.buttons["App Icon"]
        XCTAssertTrue(appIcon.isHittable, "Personalization must be visible when Settings opens")
        // Compared before any scrolling, which can take either row out of the list. The list opens at its top, so a row
        // it hasn't reached yet is below.
        let search = app.buttons["Search & Address Bar"]
        XCTAssertFalse(search.exists && search.frame.minY < appIcon.frame.minY, "Personalization must stand above Search")
        revealSettingsControl(search)
        search.tap()
        openSettingsPage("Search Engine")
        XCTAssertTrue(app.buttons["DuckDuckGo"].appears(within: controlTimeout))

        attachScreenshot(named: "Xenon iPad settings")

        // About opens the legal notices and the licence the app ships with.
        app.navigationBars.buttons.firstMatch.tap()
        app.navigationBars["Search & Address Bar"].buttons.firstMatch.tap()
        openSettingsPage("About")
        openSettingsPage("License")
        XCTAssertTrue(app.staticTexts
            .matching(NSPredicate(format: "label CONTAINS 'GNU General Public License v3, with no warranty'"))
            .firstMatch.appears(within: controlTimeout))
        XCTAssertTrue(app.staticTexts["GNU GENERAL PUBLIC LICENSE Version 3, 29 June 2007"].appears(within: controlTimeout))
    }

    func testSwipingBackFromSupportReturnsToLockedTheme() {
        openSettings()
        openSettingsPage("Browser Theme")
        let choice = app.buttons["Aurora"]
        XCTAssertTrue(choice.appears())
        XCTAssertEqual(choice.value as? String, "Locked")
        func swipeBack(from fraction: CGFloat, velocity: XCUIGestureVelocity) {
            choice.tap()
            let welcome = app.staticTexts["Thank you!"]
            XCTAssertTrue(welcome.appears())
            // The sheet is inset on iPad. Start relative to its own leading edge.
            let bar = app.navigationBars["Support Xenon"]
            let start = bar.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0))
                .withOffset(CGVector(dx: 2, dy: 150))
            let end = start.withOffset(CGVector(dx: bar.frame.width * 0.65, dy: 0))
            if #available(iOS 26, *) {
                start.press(forDuration: 0, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
            } else {
                // The older system edge recognizer needs contact at the edge before the drag starts.
                start.press(forDuration: 0.05, thenDragTo: end)
            }

            XCTAssertTrue(app.navigationBars["Browser Theme"].appears(),
                          "Swiping back from \(fraction) of the page width should return to Browser Theme")
            XCTAssertTrue(choice.appears())
            XCTAssertTrue(welcome.disappears())
        }

        swipeBack(from: 0, velocity: .default)
        if #available(iOS 26, *) { swipeBack(from: 0.25, velocity: .fast) }
    }

    /// Starts with one followed report, sent once iOS lets Xenon announce it. Only the notification is under test, so
    /// the report goes through the preview intake without the form, which FeedbackHostedTests owns. With `tabs: false` it
    /// waits for Settings to close onto the empty overview.
    private func launchWithFollowedReport(_ route: String, tabs: Bool = true, _ overrides: [String: String] = [:]) {
        orientation = .portrait
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO",
                   "-xenon.feedback.notice.started": "NO", "-xenon.feedback.preview": UUID().uuidString])
        configure(overrides)
        launchSettings(route, tabs: tabs, reports: ["A sample report"])
    }

    /// Opens My Reports with the sample's alert posted. A simulator that never answered iOS's permission prompt opens
    /// the Report Notifications switch first, and My Reports replaces it.
    private func launchOntoUpdatedReport() {
        launchWithFollowedReport("myReports", ["-xenon.feedback.reportAlerts": "YES"])
        let list = app.navigationBars["My Reports"]
        XCTAssertTrue(settles { list.exists || reportAlerts.exists })
        if !list.exists { turnOnReportAlerts() }
        XCTAssertTrue(list.appears())
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "In progress")).firstMatch
        XCTAssertTrue(row.appears())
        XCTAssertTrue(settles { row.value as? String == "Updated" }, "A report with news is marked until it is opened")
        captureHighlight("Updated report in My Reports")
    }

    func testReportNotificationOpensDetailsFromMyReports() {
        launchOntoUpdatedReport()
        openReportAlert()
        XCTAssertTrue(app.staticTexts["A sample report"].exists)
    }

    func testReportNotificationOpensDetailsWithNoOpenTabs() {
        launchWithFollowedReport("reportNotifications", tabs: false)
        turnOnReportAlerts()
        app.navigationBars["Report Notifications"].buttons.firstMatch.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.appears())
        done.waitForRest()
        done.tap()
        XCTAssertTrue(done.disappears())
        let empty = app.staticTexts["No Tabs"]
        XCTAssertTrue(empty.appears())
        // The report is sent once Settings has closed. A pull for Notification Center would first wait out this banner.
        tapReportBanner(over: "the empty overview")
        let opened = app.navigationBars["Report Details"].appears()
        captureHighlight("Report opened with no tabs")
        XCTAssertTrue(opened, "Tapping the banner must open Report Details with no tab in front")
        app.navigationBars["Report Details"].buttons["Close"].firstMatch.tap()
        XCTAssertTrue(empty.appears(), "Closing the report must go back to the empty overview")
        app.buttons["New tab"].firstMatch.tap()
        XCTAssertTrue(app.textFields.firstMatch.appears(), "The overview's controls must still work")
    }

    func testReportNotificationOpensDetailsOverSettings() {
        launchWithFollowedReport("feedback")
        openSettingsPage("Report Notifications")
        turnOnReportAlerts()
        XCTAssertTrue(settles { reportAlerts.value as? String == "1" })
        captureHighlight("Report notification consent")
        app.navigationBars["Report Notifications"].buttons.firstMatch.tap()
        // The report is sent once alerts are allowed, and My Reports then counts it.
        let reports = app.buttons.matching(NSPredicate(format: "identifier == 'My Reports' AND label CONTAINS 'Received'")).firstMatch
        XCTAssertTrue(reports.appears())
        reports.tap()
        // The banner arrives while Xenon stays active, as it does on a device.
        tapReportBanner(over: "Settings")
        let opened = app.navigationBars["Report Details"].appears()
        captureHighlight("Report opened over Settings")
        XCTAssertTrue(opened, "Tapping the banner must open Report Details above Settings")
        XCTAssertFalse(app.navigationBars["Feedback"].exists, "Settings must close for the report")
    }

    /// iOS ranks a notification before it shows it, and gives up on that after 10 s. On a busy host 3 of 9 alerts
    /// took 10.3 to 11.5 s, all marked `inferenceTimedOut`, and the rest at most 2.4 s (XEN-516).
    private let alertTimeout: TimeInterval = 15

    private var reportAlerts: XCUIElement { app.switches["Report Notifications"].firstMatch }

    private func turnOnReportAlerts() {
        let alerts = reportAlerts
        XCTAssertTrue(alerts.appears())
        // Xenon keeps the switch off limits until iOS answers for its permission, which a cold simulator can delay.
        XCTAssertTrue(settles(within: controlTimeout) { alerts.isEnabled },
                      "iOS never returned the notification permission")
        guard alerts.value as? String != "1" else { return }
        // A first grant must finish before the switch can reflect it.
        alerts.switches.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).press(forDuration: 0.2)
        let allow = springboard.alerts.buttons["Allow"].firstMatch
        XCTAssertTrue(settles { allow.exists || alerts.value as? String == "1" })
        if allow.exists { allow.answerAlert() }
    }

    private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }
    private var reportBanner: XCUIElement {
        springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").firstMatch
    }

    private func tapReportBanner(over screen: String) {
        let banner = reportBanner
        XCTAssertTrue(banner.appears(within: alertTimeout), "The update should show a banner over \(screen)")
        banner.tap()
    }

    /// Opens the sample's posted alert from Notification Center.
    private func openReportAlert() {
        // XCTest fails a pull that starts under a banner if the banner leaves before XCTest has looked at it.
        XCTAssertTrue(reportBanner.disappears(within: alertTimeout), "The report's banner must leave by itself")
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0))
        edge.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.85)))
        let update = springboard.buttons.matching(NSPredicate(format: "label CONTAINS %@",
                                                             "A new issue was created from your report.")).firstMatch
        guard update.appears(within: alertTimeout) else {
            captureHighlight("Notification Center")
            return XCTFail("The verified update should appear in Notification Center")
        }
        update.waitForRest()
        captureHighlight("Report milestone in Notification Center")
        update.tap()
        let confirm = springboard.buttons["Open"].firstMatch
        if confirm.exists { confirm.tap() }
        XCTAssertTrue(update.disappears(), "SpringBoard must hand the tap back to Xenon")
        let opened = app.navigationBars["Report Details"].appears()
        captureHighlight("Report opened from notification")
        XCTAssertTrue(opened, "Tapping the local alert must open Report Details above what was open")
    }
}
