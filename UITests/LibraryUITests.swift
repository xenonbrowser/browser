import XCTest

final class LibraryUITests: BrowserUITests {
    func testHistoryFromEmptyOverviewSettingsShowsTheChosenPage() throws {
        let url = try readingFixture().appendingPathComponent("saved")
        seedLibrary("-browser.history.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Saved page","url":"\(url.absoluteString)","lastVisitedAt":720014400,"visitCount":1}]
        """.utf8))
        openSettingsFromEmptyOverview()
        openSettingsPage("History")
        let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Saved page,'")).firstMatch
        // With no tab to reuse, the choice also creates the web view and its content process.
        awaitFixtureResponse(for: "/saved", createsPage: true) { row.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Saved destination"].appears())
        XCTAssertTrue(app.buttons["Tab options"].disappears())
        XCTAssertTrue(app.buttons["Tabs"].firstMatch.isHittable)
    }

    func testBookmarkEditorFromSettingsNeedsNoOpenTab() throws {
        seedLibrary("-browser.bookmarks.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Saved bookmark","url":"https://a.test","createdAt":720014400}]
        """.utf8))
        openSettingsFromEmptyOverview()
        openSettingsPage("Bookmarks")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Saved bookmark,'")).firstMatch.press(forDuration: 1)
        app.buttons["Edit Bookmark"].tap()
        XCTAssertTrue(app.navigationBars["Edit Bookmark"].appears())
    }

    func testBookmarkConfirmationUndoesTheSaveInThePresentingTab() throws {
        _ = try openReadingFixture()
        openPageMenu()
        chooseMenuItem("Add Bookmark")
        let undo = app.buttons["Undo bookmark"]
        XCTAssertTrue(undo.appears(), "Saving a bookmark must offer Undo over the page")
        undo.tap()
        openPageMenu()
        XCTAssertTrue(app.buttons["Add Bookmark"].appears())
    }

    @MainActor func testLibraryActionsUseTheDuoRail() throws {
        seedLibrary("-browser.history.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Library page","url":"https://a.test","lastVisitedAt":720014400,"visitCount":1}]
        """.utf8))
        // The UI runner has its own traits. Exercise the actual Duo cover in the app.
        let size = app.frame.size
        try XCTSkipUnless([size.width, size.height].sorted() == [466, 678], "Requires the Duo cover display")
        XCUIDevice.shared.orientation = .portrait
        openPageMenu()
        chooseMenuItem("Library", "History")
        let filter = app.buttons["Filter"]
        let clear = app.buttons["Clear history"]
        let close = app.buttons["Close"]
        XCTAssertTrue(filter.appears())
        XCTAssertTrue(clear.isHittable && close.isHittable)
        XCTAssertEqual(close.frame.midX, filter.frame.midX, accuracy: 2, "Sheet actions should share the vertical rail")
        XCTAssertEqual(clear.frame.midX, filter.frame.midX, accuracy: 2)
        let picker = app.segmentedControls.firstMatch.frame
        XCTAssertFalse(picker.intersects(filter.frame))
        let bottom = max(close.frame.maxY, filter.frame.maxY, clear.frame.maxY)
        XCTAssertLessThan(app.frame.maxY - bottom, close.frame.height * 1.5,
                          "Keep the library actions at the bottom of the rail")
        close.tap()
        XCTAssertTrue(filter.disappears())
    }

    @MainActor func testLibraryFilterClosesWithoutDiscardingTheQuery() throws {
        seedLibrary("-browser.bookmarks.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Atlas","url":"https://a.test","createdAt":720014400},
         {"id":"F04182DE-E7DA-4EB6-AC79-189FD29C6D90","title":"Birch","url":"https://b.test","createdAt":719755200}]
        """.utf8))
        openPageMenu()
        chooseMenuItem("Library", "Bookmarks")
        let filter = app.buttons["Filter"]
        XCTAssertTrue(filter.appears())
        filter.tap()
        let field = app.textFields["Title or address"]
        XCTAssertTrue(field.appears())
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.appears(), "Opening Filter must focus the field without a second tap")
        // The keyboard frame can omit the suggestion strip. The field must sit below the
        // library picker, in the lower part of the usable screen, without covering the keys.
        let screen = app.frame
        let bottom = min(keyboard.frame.minY, screen.maxY)
        let picker = app.segmentedControls.firstMatch
        let header = picker.exists ? picker : app.navigationBars.firstMatch
        XCTAssertGreaterThanOrEqual(field.frame.minY, header.frame.maxY)
        XCTAssertGreaterThan(field.frame.midY, (header.frame.minY + bottom) / 2)
        XCTAssertLessThanOrEqual(field.frame.maxY, bottom)
        let dismiss = app.buttons["Close filter"]
        dismiss.tap()
        XCTAssertTrue(field.disappears(within: controlTimeout), "The X should dismiss an empty filter")
        waitForKeyboardDismissal(resting: filter)

        filter.tap()
        XCTAssertTrue(keyboard.appears())
        app.typeText("Atlas")
        dismiss.tap()
        XCTAssertTrue(field.disappears(within: controlTimeout))
        // The chip and Filter ride the same sheet down as the keyboard leaves.
        waitForKeyboardDismissal(resting: filter)
        let remove = app.buttons["Remove filter Atlas"]
        XCTAssertTrue(remove.isHittable)
        XCTAssertTrue(app.buttons["Atlas, a.test"].exists)
        XCTAssertFalse(app.buttons["Birch, b.test"].exists)
        filter.tap()
        XCTAssertTrue(keyboard.appears())
        app.typeText("Birch")
        dismiss.tap()
        let replacement = app.buttons["Remove filter Birch"]
        XCTAssertTrue(replacement.appears(within: controlTimeout), "Reopening should select the existing query for replacement")
        // On iPad the sheet drops back as the keyboard leaves and carries the chip with it.
        waitForKeyboardDismissal(resting: replacement)
        replacement.tap()
        XCTAssertTrue(replacement.disappears(within: controlTimeout), "Removing the filter must clear the query")
        let atlas = app.buttons["Atlas, a.test"]
        let birch = app.buttons["Birch, b.test"]
        XCTAssertTrue(atlas.appears(within: controlTimeout) && birch.appears(within: controlTimeout),
                      "Removing the filter must list every bookmark again")
        XCTAssertTrue(atlas.isHittable && birch.isHittable)
    }

    func testClearLatestDayKeepsEarlierHistory() throws {
        seedLibrary("-browser.history.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Latest","url":"https://a.test","lastVisitedAt":720014400,"visitCount":1},
         {"id":"F04182DE-E7DA-4EB6-AC79-189FD29C6D90","title":"Earlier","url":"https://b.test","lastVisitedAt":719755200,"visitCount":1}]
        """.utf8))
        openPageMenu()
        chooseMenuItem("Library", "History")
        let latest = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Latest,'")).firstMatch
        XCTAssertTrue(latest.appears())
        app.buttons["Clear history"].tap()
        let clear = app.buttons["Clear Selected Dates"]
        XCTAssertTrue(clear.appears(), "Offer a date range before clearing history")
        clear.tap()
        app.buttons["Confirm Clear"].tap()
        XCTAssertTrue(latest.disappears())
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Earlier,'")).firstMatch.exists)
    }

    func testLockedHistoryHidesVisitsAndToolbarActions() throws {
        configure(["-xenon.privacy.lockHistory": "YES"])
        seedLibrary("-browser.history.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Private Visit","url":"https://a.test","lastVisitedAt":720014400,"visitCount":1}]
        """.utf8))
        openPageMenu()
        chooseMenuItem("Library", "History")
        XCTAssertTrue(app.staticTexts["History Is Locked"].appears())
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Private Visit,'")).firstMatch.exists)
        XCTAssertFalse(app.buttons["Clear history"].exists)
        XCTAssertFalse(app.buttons["Filter"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Locked history"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
