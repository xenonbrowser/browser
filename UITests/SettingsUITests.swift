import XCTest

final class SettingsUITests: BrowserUITests {
    override var setsOrientationAtLaunch: Bool { true }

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
            let foldedWidth = windowFrame.width
            fold(to: .pi)
            app.windows.firstMatch.waitForFrame { $0.width > foldedWidth }
        } else {
            XCUIDevice.shared.orientation = .landscapeLeft
        }
        XCTAssertTrue(title.appears())
        title.waitForRest()
        captureHighlight("Expanded window")
        // Nothing takes touches while the system fades the inner display in.
        XCTAssertTrue(settles { title.isHittable }, "The selected page must stay on screen after resizing")
        let close = app.buttons["Close What’s New"].frame
        let next = app.buttons["Next"].frame
        XCTAssertEqual(title.frame.midX, (close.midX + next.midX) / 2, accuracy: 8,
                       "Page two should stay centered above its navigation, without a slice of page three")
        if hinge != nil {
            XCTAssertTrue(height.isHittable, "The inner screen should show both sliders without scrolling")
            XCTAssertLessThanOrEqual(height.frame.maxY, next.minY)
            fold(to: .zero)
        }
        XCUIDevice.shared.orientation = .portrait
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
        let search = app.buttons["Search"]
        XCTAssertFalse(search.exists && search.frame.minY < appIcon.frame.minY, "Personalization must stand above Search")
        revealSettingsControl(search)
        search.tap()
        XCTAssertTrue(app.buttons["DuckDuckGo"].appears(within: controlTimeout))

        attachScreenshot(named: "Xenon iPad settings")

        // About opens the legal notices and the licence the app ships with.
        app.navigationBars.buttons.firstMatch.tap()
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

    func testUnexpectedCloseOpensCrashReportForReview() {
        orientation = .portrait
        configure(["-xenon.feedback.activeSession": UUID().uuidString])
        let review = app.buttons["Send Report"]
        guard review.appears() else { return XCTFail("An interrupted foreground session should offer Send Report") }
        captureHighlight("Unexpected close notice")
        review.tap()
        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        XCTAssertTrue(settles { message.exists && message.value as? String == "Xenon closed unexpectedly." })
        XCTAssertTrue(app.buttons["feedback.sendButton"].appears())
        captureHighlight("Review crash report")
        let barTop = app.navigationBars["Send Feedback"].frame.minY
        let area = app.staticTexts["Area"]
        revealSettingsControl(area)
        area.tap()
        let category = app.buttons["Crash or freeze"]
        XCTAssertTrue(category.appears())
        category.waitForRest()
        captureHighlight("Crash report area")
        let bar = app.navigationBars["Area"]
        XCTAssertEqual(bar.frame.minY, barTop, accuracy: 2, "Pushing Area must not move the status rail above the sheet")
        // Back lives in the side rail on Duo and in the navigation bar elsewhere.
        let leading = bar.buttons.firstMatch
        if leading.exists {
            leading.tap()
        } else {
            let rail = app.buttons.matching(identifier: "Back")
            guard let back = rail.allElementsBoundByIndex.first(where: { $0.isHittable }) else {
                return XCTFail("Area needs a reachable rail Back action")
            }
            back.tap()
        }
        XCTAssertTrue(message.appears())
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(message.disappears(within: controlTimeout))
        XCTAssertFalse(review.exists)
    }

    /// Opens Send Feedback from `button`, then the general topic beside This Page.
    private func openGeneralFeedback(from button: XCUIElement) {
        XCTAssertTrue(button.appears(within: controlTimeout))
        button.tap()
        guard app.buttons["This Page"].appears() else { return XCTFail("Send Feedback should open the topic sheet") }
        app.buttons["Xenon in General"].tap()
        XCTAssertTrue(app.navigationBars["Send Feedback"].appears())
        XCTAssertTrue(app.staticTexts["Area"].appears(within: controlTimeout))
    }

    private func submitSampleReport() {
        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        message.tap()
        message.typeText("A sample report")
        let send = app.buttons["feedback.sendButton"]
        XCTAssertTrue(settles(within: controlTimeout) { send.isEnabled })
        send.tap()
    }

    func testFeedbackFollowChoiceIsVoluntary() {
        previewFeedback(landscapePad: true)
        openGeneralFeedback(from: app.buttons["Send Feedback"].firstMatch)
        submitSampleReport()
        let follow = app.switches["Follow Report"].firstMatch
        XCTAssertTrue(follow.appears(), "Send should ask about following before submitting the report")
        XCTAssertEqual(follow.value as? String, "1")
        XCTAssertEqual(app.switches["Always Follow"].firstMatch.value as? String, "0")
        captureHighlight("Follow Report")
        app.buttons["About Follow Report"].firstMatch.tap()
        let help = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "private, even from us")).firstMatch
        XCTAssertTrue(help.appears())
        captureHighlight("About following")
        XCTAssertEqual(follow.value as? String, "1")
    }

    private func previewFeedback(landscapePad: Bool = false) {
        if !landscapePad || UIDevice.current.userInterfaceIdiom == .phone { orientation = .portrait }
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO",
                   "-xenon.feedback.preview": UUID().uuidString])
    }

    func testFollowedFeedbackOpensVerifiedHistory() {
        previewFeedback()
        openGeneralFeedback(from: app.buttons["Send Feedback"].firstMatch)
        submitSampleReport()
        let always = app.switches["Always Follow"].firstMatch
        XCTAssertTrue(always.appears())
        always.setSwitch(on: true)
        app.buttons["Send Report"].firstMatch.tap()
        let reports = app.buttons["My Reports"].firstMatch
        XCTAssertTrue(reports.appears())
        XCTAssertTrue(app.switches["Report Notifications"].firstMatch.appears())
        captureHighlight("Following confirmation")
        reports.tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "In progress")).firstMatch
        XCTAssertTrue(row.appears(), "The local receipt must match the preview’s authenticated update")
        XCTAssertFalse(row.label.contains("A sample report"), "Keep the written description inside Report Details")
        XCTAssertTrue(row.label.contains("General Report"), "General feedback must have a consistent list title")
        captureHighlight("My Reports list")
        row.tap()
        XCTAssertTrue(app.navigationBars["Report Details"].appears(), "Opening a report must push its own page")
        XCTAssertTrue(app.staticTexts["Issue created"].appears())
        XCTAssertTrue(app.staticTexts["A sample report"].appears())
        XCTAssertTrue(app.navigationBars["Report Details"].buttons["Forget Report"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "First seen")).firstMatch.appears())
        captureHighlight("My Reports history")
    }

    private func openAvailableReportList(_ messages: [String] = ["Sample fix"], fromSettings: Bool = false) -> XCUIElement {
        previewFeedback()
        launchSettings(fromSettings ? "feedback" : "myReports", reports: messages)
        if fromSettings {
            let reports = app.buttons["My Reports"].firstMatch
            XCTAssertTrue(reports.appears())
            reports.tap()
        }
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Fix available")).firstMatch
        XCTAssertTrue(row.appears(), "Missing verified available milestone")
        return row
    }

    /// View fix opens the bundled changelog in a new tab, whose page process WebKit launches cold. On hosted iPads
    /// the tab still showed 10% progress and no document 5.5 s after the tap in all three attempts of run
    /// 50867698632, inside the cold-launch range `pageStartTimeout` documents. Wait for WebKit to start the load
    /// under that ceiling, then time the commit and the page's contents under the interaction one.
    private func openReportedFix(_ link: XCUIElement, file: StaticString = #filePath,
                                 line: UInt = #line) -> XCUIElement? {
        link.tap()
        let page = app.webViews.matching(identifier: "Page.committed").firstMatch
        for (stage, ceiling) in [(self.page(reaching: "Page.started"), pageStartTimeout), (page, uiTimeout)]
            where !stage.appears(within: ceiling) {
            let reached = app.webViews.firstMatch.exists ? app.webViews.firstMatch.identifier : "no web view"
            XCTFail("View fix must open the bundled changelog in a tab. The page reached \(reached)", file: file, line: line)
            return nil
        }
        return page
    }

    func testInstalledFixNoticeOpensTheChangeWithoutAlerts() {
        configure(["-xenon.appearance.theme": "Dark", "-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryXL",
                   "-xenon.feedback.reportAlerts": "NO", "-xenon.feedback.backgroundPush": "NO"])
        // Reports refresh only in My Reports here, so both fixes are known before the notice. The one sent first is
        // the first on the page, which saved order would put second.
        _ = openAvailableReportList(["Sample fix 2", "Sample fix"])
        app.navigationBars["My Reports"].buttons["Close"].firstMatch.tap()
        let notice = app.staticTexts["You helped make Xenon better"]
        XCTAssertTrue(notice.appears())
        captureHighlight("Installed fix notice")
        guard let page = openReportedFix(app.buttons["View fix"].firstMatch) else { return }
        XCTAssertTrue(page.staticTexts["You reported this"].firstMatch.appears())
        XCTAssertEqual(page.staticTexts.matching(identifier: "You reported this").count, 2)
        XCTAssertFalse(notice.exists, "One notice covers every reported fix in this update")
        captureHighlight("Release notes from notice")
    }

    func testFollowedFixOpensItsInstalledEntry() {
        openAvailableReportList().tap()
        XCTAssertTrue(app.staticTexts["Sample fix"].appears())
        captureHighlight("Report with available fix")
        let link = app.buttons["View fix"].firstMatch
        guard link.exists else { return XCTFail("No View fix for the verified installed build") }
        guard let page = openReportedFix(link) else { return }
        XCTAssertTrue(page.staticTexts["You reported this"].firstMatch.appears())
        XCTAssertEqual(page.staticTexts.matching(identifier: "You reported this").count, 1)
        XCTAssertTrue(page.staticTexts["Tabs reopen in the right order."].firstMatch.isHittable)
        XCTAssertTrue(page.links.matching(NSPredicate(format: "label CONTAINS %@", "All releases")).firstMatch.exists)
        captureHighlight("Reported release entry")
    }

    func testInstalledFixMovesItsOpenedReportToArchived() {
        let row = openAvailableReportList()
        XCTAssertTrue(settles { row.value as? String == "Updated" })
        let archive = app.buttons["Archived Reports"].firstMatch
        XCTAssertFalse(archive.exists, "An unopened update stays in the main list")
        captureHighlight("Fixed report before opening")
        row.tap()
        let details = app.navigationBars["Report Details"]
        XCTAssertTrue(app.staticTexts["Sample fix"].appears())
        details.waitForRest()
        XCTAssertTrue(details.exists, "Archiving a report must leave its open details in place")
        details.buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["No Active Reports"].appears())
        XCTAssertFalse(row.exists, "Archived reports must not lengthen the main list")
        captureHighlight("Archived row")
        archive.tap()
        XCTAssertTrue(app.navigationBars["Archived Reports"].appears())
        XCTAssertTrue(row.appears())
        captureHighlight("Archived page")
        row.tap()
        XCTAssertTrue(app.staticTexts["Sample fix"].appears(), "An archived report keeps its message")
        XCTAssertTrue(app.staticTexts["Status History"].exists)
        XCTAssertTrue(details.buttons["Forget Report"].exists, "An archived report can be forgotten")
    }

    func testMarkAllAsReadClearsEveryUpdatedReport() {
        let fixed = openAvailableReportList(["A sample report", "Sample fix for the App Store", "Sample fix"])
        let open = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "In progress")).firstMatch
        XCTAssertTrue(settles { fixed.value as? String == "Updated" && open.value as? String == "Updated" })
        captureHighlight("Updated reports before Mark All as Read")
        let list = app.navigationBars["My Reports"]
        let markAll = list.buttons["Mark All as Read"].firstMatch
        guard markAll.exists else { return XCTFail("My Reports must offer Mark All as Read while reports have news") }
        markAll.tap()
        XCTAssertTrue(app.buttons["Archived Reports"].firstMatch.appears(), "An installed fix moves to Archived once read")
        XCTAssertTrue(settles { !fixed.exists && open.exists && open.value as? String != "Updated" })
        XCTAssertTrue(markAll.disappears(), "Nothing is left to mark")
        captureHighlight("Reports after Mark All as Read")

        // The other channel's fix must remain reachable in the active list after marking it read.
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Fixed")).firstMatch
        XCTAssertTrue(row.appears(), "A build this channel can't install is not an available fix")
        captureHighlight("Fix on the other channel in the list")
        row.tap()
        XCTAssertTrue(app.staticTexts["Fixed, coming in a future update"].appears())
        XCTAssertFalse(app.staticTexts["Fix available"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "App Store")).firstMatch.exists,
                       "Never name a version this channel can't install")
        captureHighlight("Fix on the other channel")
    }

    func testStillHappeningSendsANewReportAboutAFixWithoutANote() {
        configure(["-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryAccessibilityM"])
        let sample = "Sample fix without a note"
        openAvailableReportList([sample]).tap()
        XCTAssertTrue(app.staticTexts["Your version of Xenon should already have this fix."].appears())
        XCTAssertFalse(app.buttons["View fix"].exists, "A fix without a note has no entry to open")
        captureHighlight("Report with a fix that has no note")
        let again = app.buttons["Still Happening"].firstMatch
        revealSettingsControl(again)
        again.tap()

        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        XCTAssertTrue(message.appears(), "Still Happening must open the feedback form")
        XCTAssertEqual(message.value as? String, sample)
        captureHighlight("Still Happening report")
        let diagnostics = app.switches["Include Browser Diagnostics"].firstMatch
        revealSettingsControl(diagnostics)
        diagnostics.setSwitch(on: false)
        let version = app.descendants(matching: .any).matching(identifier: "feedback.version").firstMatch
        revealSettingsControl(version, reading: true)
        let shown = version.label + (version.value as? String ?? "")
        XCTAssertTrue(shown.contains(/Xenon Version.*\d+\.\d+.* \(\d+\)/), "Show the version that will be sent, not \(shown)")
        captureHighlight("Still Happening version")
        app.buttons["feedback.sendButton"].firstMatch.tap()
        let send = app.buttons["Send Report"].firstMatch
        XCTAssertTrue(send.appears())
        send.tap()
        XCTAssertTrue(app.staticTexts["Feedback Sent"].appears())
    }

    func testStillHappeningReplacesSettingsWithTheFilledReport() {
        openAvailableReportList(fromSettings: true).tap()
        let again = app.buttons["Still Happening"].firstMatch
        XCTAssertTrue(again.appears())
        XCTAssertTrue(app.buttons["View fix"].firstMatch.exists)
        captureHighlight("Report with an installed fix")
        again.tap()
        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        XCTAssertTrue(message.appears(), "The report must open once Settings has closed")
        XCTAssertEqual(message.value as? String, "Sample fix")
        XCTAssertFalse(app.navigationBars["Report Details"].exists)
    }

    func testReportNotificationOpensDetailsFromMyReports() {
        previewFeedback()
        configure(["-xenon.feedback.notice.started": "NO"])
        sendFollowedSample()
        allowReportAlerts()
        app.buttons["My Reports"].firstMatch.tap()
        tapReportUpdate()
    }

    func testReportNotificationOpensDetailsWithNoOpenTabs() {
        previewFeedback()
        configure(["-xenon.feedback.notice.started": "NO"])
        sendFollowedSample()
        allowReportAlerts()
        app.buttons["My Reports"].firstMatch.tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "In progress")).firstMatch
        XCTAssertTrue(row.appears())
        XCTAssertTrue(settles { row.value as? String == "Updated" })
        app.navigationBars["My Reports"].buttons.firstMatch.tap()
        closeWithDone()
        closeTabsFromShortcut()
        let empty = app.staticTexts["No Tabs"]
        XCTAssertTrue(empty.appears())
        openReportAlert()
        app.navigationBars["Report Details"].buttons["Close"].firstMatch.tap()
        XCTAssertTrue(empty.appears(), "Closing the report must go back to the empty overview")
        app.buttons["New tab"].firstMatch.tap()
        XCTAssertTrue(app.textFields.firstMatch.appears(), "The overview's controls must still work")
    }

    func testReportNotificationOpensDetailsOverSettings() {
        previewFeedback()
        configure(["-xenon.feedback.notice.started": "NO"])
        // iOS's permission prompt can send Xenon inactive and back, which refreshes the reports. Answer it before
        // there is a report, or the banner can come and go before My Reports opens.
        openSettings()
        openSettingsPage("Feedback")
        openSettingsPage("Notifications")
        allowReportAlerts()
        app.navigationBars["Notifications"].buttons.firstMatch.tap()
        app.navigationBars["Feedback"].buttons.firstMatch.tap()
        closeWithDone()
        sendFollowedSample()
        let done = app.buttons["Done"].firstMatch
        // A tap through Xenon waits for it to go idle, and a quick host has closed the sheet by then. SpringBoard's
        // returns while the sheet still slides away.
        let target = done.frame
        springboard.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.midX, dy: target.midY)).tap()
        // The page menu counts the lists on screen before its tap. A closing sheet's list still counts, and the menu
        // that replaces it adds none, so the sheet must be gone first. Done leaves with it only if
        // Feedback Sent stays up until then.
        XCTAssertTrue(done.disappears())
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch.exists,
                       "Feedback Sent must stay until its sheet has closed")
        openSettings()
        openSettingsPage("Feedback")
        let reports = app.buttons["My Reports"].firstMatch
        XCTAssertTrue(reports.appears())
        reports.tap()
        // The banner arrives while Xenon stays active, as it does on a device.
        let banner = reportBanner
        guard banner.appears(within: alertTimeout) else { return XCTFail("The update should show a banner over Settings") }
        banner.tap()
        let opened = app.navigationBars["Report Details"].appears()
        captureHighlight("Report opened over Settings")
        XCTAssertTrue(opened, "Tapping the banner must open Report Details above Settings")
        XCTAssertFalse(app.navigationBars["Feedback"].exists, "Settings must close for the report")
    }

    /// iOS ranks a notification before it shows it, and gives up on that after 10 s. On a busy host 3 of 9 alerts
    /// took 10.3 to 11.5 s, all marked `inferenceTimedOut`, and the rest at most 2.4 s (XEN-516).
    private let alertTimeout: TimeInterval = 15

    /// Sends a followed sample report from the start page.
    private func sendFollowedSample() {
        openGeneralFeedback(from: app.buttons["Send Feedback"].firstMatch)
        submitSampleReport()
        let send = app.buttons["Send Report"].firstMatch
        XCTAssertTrue(send.appears())
        send.tap()
    }

    /// Closes the sheet on screen, and waits until it is gone so the next tap reaches the page under it.
    private func closeWithDone() {
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.appears())
        done.tap()
        XCTAssertTrue(done.disappears())
    }

    private func allowReportAlerts() {
        let alerts = app.switches["Report Notifications"].firstMatch
        XCTAssertTrue(alerts.appears())
        // Xenon keeps the switch off limits until iOS answers for its permission, which a cold simulator can delay.
        XCTAssertTrue(settles(within: controlTimeout) { alerts.isEnabled },
                      "iOS never returned the notification permission")
        if alerts.value as? String != "1" {
            // A first grant must finish before the switch can reflect it.
            alerts.switches.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)).press(forDuration: 0.2)
            let allow = springboard.alerts.buttons["Allow"].firstMatch
            XCTAssertTrue(settles { allow.exists || alerts.value as? String == "1" })
            if allow.exists { allow.tap() }
        }
        XCTAssertTrue(settles { alerts.value as? String == "1" })
        captureHighlight("Report notification consent")
    }

    private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }
    private var reportBanner: XCUIElement {
        springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").firstMatch
    }

    /// My Reports has refreshed and posted the sample's alert. Opens it from Notification Center.
    private func tapReportUpdate() {
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "In progress")).firstMatch
        XCTAssertTrue(row.appears())
        XCTAssertTrue(settles { row.value as? String == "Updated" }, "A report with news is marked until it is opened")
        captureHighlight("Updated report in My Reports")
        openReportAlert()
        XCTAssertTrue(app.staticTexts["A sample report"].exists)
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

    func testMyReportsWithNoOpenTabs() {
        previewFeedback()
        openSettingsFromEmptyOverview()
        openSettingsPage("Feedback")
        let reports = app.buttons["My Reports"].firstMatch
        XCTAssertTrue(reports.appears())
        reports.tap()
        XCTAssertTrue(app.navigationBars["My Reports"].appears())
        XCTAssertTrue(app.staticTexts["No Followed Reports"].exists, "The regular empty group must show report content")
    }

    func testAlwaysFollowHelpFitsBesideOtherInfoButtons() {
        previewFeedback()
        launchSettings("feedback")
        let help = app.buttons["About Always Follow Reports"].firstMatch
        XCTAssertTrue(help.appears())
        help.tap()
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Turning this off keeps")).firstMatch
        XCTAssertTrue(text.appears())
        text.waitForRest()
        let reader = app.scrollViews.containing(.staticText, identifier: text.label).firstMatch
        XCTAssertTrue(reader.appears())
        captureHighlight("Always Follow help")
        XCTAssertLessThanOrEqual(text.frame.maxY, reader.frame.maxY + 1, "The next info button must not clip the explanation")
        XCTAssertTrue(app.buttons["Close help"].isHittable)
    }

    func testAlwaysFollowSettingOffersSkipAfterRelaunch() throws {
        previewFeedback()
        launchSettings("feedback")
        let preference = app.switches["Always Follow Reports"].firstMatch
        XCTAssertTrue(preference.appears())
        preference.setSwitch(on: true)
        captureHighlight("Feedback settings")
        try relaunch()
        openGeneralFeedback(from: app.buttons["Send Feedback"].firstMatch)
        let follow = app.switches.matching(NSPredicate(format: "label CONTAINS[c] 'report'")).firstMatch
        revealSettingsControl(follow)
        XCTAssertEqual(follow.label, "Follow This Report")
        XCTAssertEqual(follow.value as? String, "1", "Always Follow should start the report switch on")
        follow.setSwitch(on: false)
        submitSampleReport()
        XCTAssertTrue(app.staticTexts["Feedback Sent"].appears(), "Always Follow should bypass the sheet even when skipping")
        XCTAssertFalse(app.buttons["My Reports"].exists)
    }

    func testPrivateGeneralFeedbackDoesNotOfferFollowing() throws {
        previewFeedback()
        configure(["-xenon.pill.buttons": "tabs,handle,share,reload,bookmarks,newTab,find,newPrivateTab,history"])
        _ = try openReadingFixture()
        openGeneralFeedback(from: app.buttons["Send Feedback"].firstMatch)
        submitSampleReport()
        XCTAssertTrue(app.staticTexts["Feedback Sent"].appears(), "Private feedback must bypass the follow sheet")
        XCTAssertFalse(app.buttons["My Reports"].exists)
        XCTAssertFalse(app.switches["Report Notifications"].exists)
    }

    /// A build without report following still has Feedback, led by Send Feedback. About no longer offers it.
    func testFeedbackPageLeadsWithSendFeedbackWithoutFollowing() {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        openSettings()
        openSettingsPage("About")
        XCTAssertTrue(app.navigationBars["About"].appears())
        XCTAssertFalse(app.collectionViews.buttons["Send Feedback"].exists, "Send Feedback moved to Feedback")
        app.navigationBars["About"].buttons.firstMatch.tap()
        openSettingsPage("Feedback")
        let send = app.collectionViews.buttons["Send Feedback"].firstMatch
        XCTAssertTrue(send.appears())
        XCTAssertFalse(app.buttons["My Reports"].exists)
        XCTAssertFalse(app.switches["Always Follow Reports"].exists)
        captureHighlight("Feedback without following")
        openGeneralFeedback(from: send)
    }

    /// With following, Send Feedback stays first, Always Follow stays on Feedback and the alerts get their own page.
    func testFeedbackPageKeepsAlwaysFollowAndMovesAlertsToNotifications() {
        previewFeedback()
        openSettings()
        openSettingsPage("Feedback")
        let send = app.collectionViews.buttons["Send Feedback"].firstMatch
        let reports = app.buttons["My Reports"].firstMatch
        XCTAssertTrue(send.appears())
        XCTAssertTrue(reports.appears())
        XCTAssertLessThan(send.frame.maxY, reports.frame.minY, "Send Feedback must lead the page")
        XCTAssertTrue(app.switches["Always Follow Reports"].firstMatch.exists)
        XCTAssertFalse(app.switches["Report Notifications"].exists, "Report alerts belong on the Notifications page")
        captureHighlight("Feedback page")
        openSettingsPage("Notifications")
        XCTAssertTrue(app.navigationBars["Notifications"].appears())
        XCTAssertTrue(app.switches["Report Notifications"].firstMatch.appears())
        captureHighlight("Feedback notifications")
        expandSheet()
        let started = app.switches["Work Started"].firstMatch
        captureHighlight("Feedback notification settings")
        XCTAssertTrue(started.appears(), "Choose milestones before requesting iOS permission")
        guard started.exists else { return }
        let master = app.switches["Report Notifications"].firstMatch
        let initial = master.value as? String
        started.flipSwitch()
        XCTAssertEqual(master.value as? String, initial)
        let push = app.switches["Background Push"].firstMatch
        revealSettingsControl(push, reading: true)
        XCTAssertFalse(push.isEnabled, "The preview build has no live relay")
        captureHighlight("Report privacy choices")
    }

    // The form is the same from every entry. The TestFlight toolbar reaches it without the About route above.
    func testGeneralFeedbackLetsYouOptOutOfTriage() {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        openGeneralFeedback(from: app.buttons["Send Feedback"].firstMatch)
        // Complete the app's own saved draft through the sheet, so each edit below passes its revision check.
        // A launch argument for the draft key would hide the app's writes and refuse every edit after the first.
        // The draft outlives the launch, so set each switch from whatever an earlier run left.
        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        XCTAssertTrue(message.appears())
        message.tap()
        message.typeText("General feedback")
        // The iPad keyboard covers the switches below, and a drag that starts on it types.
        // iPadOS can also remember a minimized keyboard offscreen, leaving Hide keyboard non-hittable.
        let hide = app.keyboards.descendants(matching: .any).matching(NSPredicate(format: "label ==[c] %@", "Hide keyboard")).firstMatch
        let keyboard = app.keyboards.firstMatch
        if hide.exists && hide.isHittable {
            hide.tap()
        } else if keyboard.exists, !keyboard.frame.intersection(windowFrame).isEmpty {
            // With no Hide key, a downward drag can dismiss the whole sheet. Resume the draft from the TestFlight toolbar.
            app.buttons["Close"].firstMatch.tap()
            XCTAssertTrue(message.disappears())
            openGeneralFeedback(from: app.buttons["Send Feedback"].firstMatch)
            XCTAssertTrue(settles { message.exists && (message.value as? String)?.contains("General feedback") == true })
        }
        waitForKeyboardDismissal()
        let diagnostics = app.switches["Include Browser Diagnostics"]
        revealSettingsControl(diagnostics)
        diagnostics.setSwitch(on: false)
        let triage = app.switches["AI triage"]
        revealSettingsControl(triage)
        triage.setSwitch(on: true)
        let send = app.buttons["feedback.sendButton"]
        XCTAssertTrue(settles(within: controlTimeout) { send.isEnabled })
        let email = app.descendants(matching: .any).matching(identifier: "Email Support").firstMatch
        XCTAssertFalse(email.exists)
        triage.flipSwitch()
        XCTAssertTrue(email.appears())
        XCTAssertFalse(send.isEnabled)
        // Each later edit must still save: a refused one leaves the switch as it was and shows the error.
        diagnostics.flipSwitch()
        XCTAssertEqual(triage.value as? String, "0")
        XCTAssertFalse(send.isEnabled)
        let changedElsewhere = NSPredicate(format: "label BEGINSWITH %@", "This report changed in another window")
        XCTAssertFalse(app.staticTexts.matching(changedElsewhere).firstMatch.exists)
        // Simulators have no configured Mail account. The fallback must still offer the diagnostics file.
        revealSettingsControl(email)
        let row = app.cells.containing(.button, identifier: "Email Support").firstMatch
        XCTAssertTrue(row.appears())
        captureHighlight("Email Support row")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Share Diagnostics"].appears(), "The trailing end of Email Support must open the draft")
        captureHighlight("Email Support with diagnostics")
    }

}
