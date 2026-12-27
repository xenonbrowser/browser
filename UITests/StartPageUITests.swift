import XCTest

final class StartPageUITests: BrowserUITests {
    @MainActor private func openScrollableStartPage(favoriteCount: Int, secondTitle: String) throws {
        XCUIDevice.shared.orientation = .portrait
        let favorites = (1...favoriteCount).map { index in
            ["id": UUID().uuidString, "title": index == 2 ? secondTitle : "Tile \(index)",
             "address": "https://example.test/\(index)",
             "icon": ["mark": ["_0": "X", "colour": 0]]] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: favorites)
        seedLibrary("-browser.shortcuts.v1", data)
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
            XCTAssertTrue(menu.buttons["Add Bookmark"].isHittable)
            XCTAssertTrue(menu.buttons["Add to Reading List"].isHittable)
            XCTAssertTrue(move.isHittable)
            XCTAssertTrue(remove.exists && remove.isHittable, "Removal must be available without scrolling")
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
                XCTAssertTrue(remove.appears() && remove.isHittable)
                XCTAssertFalse(menu.buttons["Move Earlier"].exists || menu.buttons["Move Later"].exists)
            }
        }
    }
}
