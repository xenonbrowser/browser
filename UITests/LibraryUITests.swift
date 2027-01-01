import XCTest

final class LibraryUITests: BrowserUITests {
    @MainActor func testLibraryActionsUseTheDuoRail() throws {
        seedLibrary("-browser.history.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Library page","url":"https://a.test","lastVisitedAt":720014400,"visitCount":1}]
        """.utf8))
        try requireDuoCover()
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

    @MainActor func testFoldingKeepsTheLibraryListBesideItsNames() throws {
        seedLibrary("-browser.history.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Library page","url":"https://a.test","lastVisitedAt":720014400,"visitCount":1}]
        """.utf8))
        // A recent tile on the start page would have the visit's name.
        configure(["-xenon.start.sections": "favorites"])
        try setDuoPosture(.book)
        XCTAssertTrue(settles { app.buttons["Xenon menu"].isHittable }, "The display did not finish folding")
        openPageMenu()
        chooseMenuItem("Library", "Bookmarks")
        let history = app.buttons["History"].firstMatch
        let fold = windowFrame.midX
        history.waitForFrame { $0.maxX < fold }
        history.tap()
        let visit = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Library page'")).firstMatch
        visit.waitForFrame { $0.minX > fold }
        XCTAssertTrue(history.isSelected, "The names must mark the list beside them")
        attachScreenshot(named: "Book History")

        try setDuoPosture(.open)
        XCTAssertTrue(settles { app.segmentedControls.buttons["History"].isSelected && visit.isHittable },
                      "Unfolding must keep the chosen list")

        try setDuoPosture(.laptop)
        let middle = windowFrame.midY
        history.waitForFrame { $0.maxY < middle }
        visit.waitForFrame { $0.minY > middle }
        visit.waitForRest()
        XCTAssertTrue(settles { app.buttons["Close"].firstMatch.isHittable }, "The lower half must offer Close")
        attachScreenshot(named: "Laptop History")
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

    @MainActor func testDraggedBookmarksChangePlacesAndGoIntoAFolder() throws {
        seedLibrary("-browser.bookmarkFolders.v1", Data(#"[[{"name":"Work","occurrence":1}]]"#.utf8))
        seedLibrary("-browser.bookmarks.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Atlas","url":"https://a.test","createdAt":720014400},
         {"id":"F04182DE-E7DA-4EB6-AC79-189FD29C6D90","title":"Birch","url":"https://b.test","createdAt":719755200},
         {"id":"0B7C6B0E-0F3B-4B0B-9C55-3C2B4C1D7E11","title":"Cedar","url":"https://c.test","createdAt":719755100}]
        """.utf8))
        openPageMenu()
        chooseMenuItem("Library", "Bookmarks")
        let folder = app.buttons["Work"], atlas = app.buttons["Atlas, a.test"]
        let birch = app.buttons["Birch, b.test"], cedar = app.buttons["Cedar, c.test"]
        XCTAssertTrue(cedar.appears())
        func drag(_ row: XCUIElement, to target: XCUIElement, _ height: CGFloat) {
            row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 1, thenDragTo: target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: height)),
                       withVelocity: .slow, thenHoldForDuration: 0.5)
        }
        drag(cedar, to: atlas, 0.1)
        XCTAssertTrue(settles { cedar.frame.minY < atlas.frame.minY && atlas.frame.minY < birch.frame.minY },
                      "A bookmark dropped between two rows stays there")
        app.buttons["Bookmark options"].tap()
        app.buttons["Select Bookmarks"].tap()
        atlas.tap()
        birch.tap()
        drag(birch, to: folder, 0.5)
        XCTAssertTrue(atlas.disappears(), "Dragging one selected bookmark onto a closed folder takes the others along")
        XCTAssertTrue(birch.disappears())
        folder.tap()
        XCTAssertTrue(settles { atlas.exists && atlas.frame.minY < birch.frame.minY && birch.frame.minY < cedar.frame.minY })
    }
}
