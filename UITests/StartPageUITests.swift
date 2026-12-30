import XCTest

final class StartPageUITests: BrowserUITests {
    @MainActor private func seedFavorites(_ favoriteCount: Int, secondTitle: String) throws {
        let favorites = (1...favoriteCount).map { index in
            ["id": UUID().uuidString, "title": index == 2 ? secondTitle : "Tile \(index)",
             "address": "https://example.test/\(index)",
             "icon": ["mark": ["_0": "X", "colour": 0]]] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: favorites)
        seedLibrary("-browser.shortcuts.v1", data)
    }

    @MainActor func testDuoPlacesFavoritesAcrossTheFoldFromBookmarks() throws {
        try seedFavorites(2, secondTitle: "Map")
        seedLibrary("-browser.bookmarks.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Atlas","url":"https://a.test","createdAt":720014400}]
        """.utf8))
        configure(["-xenon.start.sections": "favorites,bookmarks", "-xenon.defaultBrowser.offerDone": "YES",
                   "-xenon.pill.onRight": "YES", "-xenon.pill.bottom": "NO", "-xenon.address.open": "Bottom",
                   "-xenon.start.glow": "YES", "-xenon.support.theme": "Default", "-xenon.support.background": "Default"])
        try setDuoPosture(.book)
        let favorite = app.buttons["Map"].firstMatch
        let bookmarks = app.buttons["Bookmarks"].firstMatch
        XCTAssertTrue(favorite.appears() && bookmarks.appears())
        let book = windowFrame
        bookmarks.waitForFrame { $0.minX > book.midX }
        favorite.waitForRest()
        attachScreenshot(named: "Book start page")
        XCTAssertLessThan(favorite.frame.maxX, book.midX, "Favorites belong on the leaf opposite Bookmarks")
        try setDuoPosture(.laptop)
        let laptop = windowFrame
        bookmarks.waitForFrame { $0.minY > laptop.midY }
        favorite.waitForFrame { $0.maxY < laptop.midY }
        XCTAssertTrue(favorite.isHittable && bookmarks.isHittable)
        attachScreenshot(named: "Laptop start page")
    }

    @MainActor private func openScrollableStartPage(favoriteCount: Int, secondTitle: String) throws {
        orientation = .portrait
        try seedFavorites(favoriteCount, secondTitle: secondTitle)
        configure(["-xenon.start.sections": "favorites", "-xenon.tabs.opens": "Tab Overview",
                   "-xenon.pill.bottom": "NO",
                   "-xenon.pill.onRight": "YES", "-xenon.pill.fraction": "0.14",
                   "-xenon.defaultBrowser.offerDone": "YES", "-xenon.support.theme": "Default"])
        // The launch's empty session shows a new tab's start page at rest. Opening another tab and cancelling its
        // address only to come back to that page cost about 17 s on a hosted iPad.
        XCTAssertTrue(app.buttons["Add favorite"].appears())
    }

    @MainActor func testFavoriteMenuKeepsTheTitleAndRemovalVisible() throws {
        // XL exposes the same clipping on the Duo cover even without a system footer.
        configure(["-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryXL"])
        let title = "example.com"
        try openScrollableStartPage(favoriteCount: 2, secondTitle: title)
        let tile = app.buttons[title].firstMatch
        let first = app.buttons["Tile 1"].firstMatch
        let caption = tile.staticTexts[title].frame
        let menu = app.collectionViews.containing(.button, identifier: "Edit Favorite").firstMatch
        let remove = menu.buttons["Remove from Favorites"]
        for direction in ["Move Earlier", "Move Later"] {
            tile.press(forDuration: 1)
            let move = menu.buttons[direction]
            XCTAssertTrue(move.appears())
            // The system can report a drawn row untappable while its menu is still opening. A clipped row stays so.
            for row in [menu.buttons["Add Bookmark"], menu.buttons["Add to Reading List"], move, remove] {
                XCTAssertTrue(settles { row.exists && row.isHittable }, "\(row) must be available without scrolling")
            }
            let visible = menu.frame.intersection(app.frame)
            XCTAssertLessThanOrEqual(remove.frame.maxY, visible.maxY - move.frame.height,
                                     "Leave a full row clear below Remove from Favorites")
            let preview = app.otherElements["Preview"].firstMatch.frame
            XCTAssertGreaterThanOrEqual(preview.width, caption.width + 2 * caption.height,
                                        "Keep both ends of the title inside the rounded preview")
            if direction == "Move Earlier" {
                move.tap()
                tile.waitForFrame { $0.maxX < first.frame.minX }
            } else {
                remove.tap()
                XCTAssertTrue(tile.disappears())
                first.press(forDuration: 1)
                XCTAssertTrue(settles { remove.exists && remove.isHittable })
                XCTAssertFalse(menu.buttons["Move Earlier"].exists || menu.buttons["Move Later"].exists)
            }
        }
    }
}
