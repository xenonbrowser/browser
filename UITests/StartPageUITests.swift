import XCTest

final class StartPageUITests: BrowserUITests {
    /// XCTest reads every favorite's tile into the tree each query snapshots, about four elements apiece, so seed only
    /// what the scroll needs: at most 8 tiles share a row of the 700-point column, rows stand 94.5 points apart from
    /// 228 points down, and 15 rows run about 250 points past the bottom of a 13-inch iPad in portrait, the tallest
    /// window, leaving two full drags. 180 favorites cost every query about 0.4 s on a hosted iPad (XEN-334).
    @MainActor private func openScrollableStartPage(favoriteCount: Int = 120, secondTitle: String = "Tile 2",
                                                   firstURL: URL? = nil) throws {
        XCUIDevice.shared.orientation = .portrait
        let favorites = (1...favoriteCount).map { index in
            ["id": UUID().uuidString, "title": index == 2 ? secondTitle : "Tile \(index)",
             "address": (index == 1 ? firstURL?.absoluteString : nil) ?? "https://example.test/\(index)",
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

    @MainActor private func scrollStartPage(past top: CGFloat) {
        let add = app.buttons["Add favorite"]
        // Under runner CPU load, a single slow drag can drop mid-flight and leave the grid barely moved.
        // Repeat the drag only until the content actually moves past the threshold.
        for _ in 0..<4 {
            guard add.frame.midY >= top - 50, !app.scrollViews["browser.previewGrid"].exists else { break }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.68))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -125)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }

    func testTopAddressLeavesTheStartPageMarkClear() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.address.folded": "Top", "-xenon.address.open": "Top", "-xenon.start.glow": "YES",
                   "-xenon.appearance.previewDate": "2026-12-24T12:00:00Z"])
        let mark = app.buttons["Make Xenon sparkle"]
        XCTAssertTrue(mark.appears())
        let address = app.textFields["Address"].firstMatch
        XCTAssertTrue(address.appears())
        XCTAssertLessThanOrEqual(address.frame.maxY, mark.frame.minY)
        // A hosted iPad read the mark unhittable 0.2 s after finding it, in 3 of 3 attempts of main run 50892433424,
        // while its recording showed the mark drawn clear. Wait under the shared ceiling, and name what lies over
        // its centre if it never becomes hittable.
        guard settles({ mark.isHittable }) else {
            let centre = CGPoint(x: mark.frame.midX, y: mark.frame.midY)
            func covering(_ node: XCUIElementSnapshot) -> [String] {
                (node.frame.contains(centre) ? ["\(node.elementType.rawValue) '\(node.identifier)' \(node.frame)"] : [])
                    + node.children.flatMap(covering)
            }
            let report = XCTAttachment(string: "Mark \(mark.frame). At its centre: "
                                       + ((try? app.snapshot()).map(covering) ?? []).joined(separator: "; "))
            report.name = "Elements over the start page mark"
            add(report)
            return XCTFail("The start page mark must respond to a tap below a top address")
        }
    }

    @MainActor func testStartPageKeepsItsAlignmentWhileScrollingPastTheToolbar() throws {
        try openScrollableStartPage()
        let customize = app.buttons["Customize start page"]
        let add = app.buttons["Add favorite"]
        let header = customize.frame
        let before = add.frame
        let mark = app.buttons["Make Xenon sparkle"]
        XCTAssertTrue(mark.isHittable, "The start page mark must respond to a tap")
        mark.tap()
        XCTAssertEqual(customize.frame, header)
        XCTAssertEqual(add.frame, before)

        app.textFields["Address"].firstMatch.tap()
        waitForAddressKeyboard()
        XCTAssertEqual(add.frame, before, "Editing the address must preserve the space for the side toolbar")
        endAddressEditing()
        XCTAssertEqual(add.frame, before, "Dismissing the keyboard must leave Favorites in place")

        scrollStartPage(past: before.midY)
        // The overview's preview of this page has its own Add favorite. Only the live page may answer the reads below.
        XCTAssertFalse(app.scrollViews["browser.previewGrid"].exists, "Scrolling the start page opened the tabs")
        XCTAssertLessThan(add.frame.midY, before.midY - 50)
        // Once Customize leaves the visible window, XCTest returns its unscaled layout frame.
        let scrolled = customize.frame
        let bounds = windowFrame
        let x = scrolled.intersects(bounds) ? scrolled.midX : bounds.minX + scrolled.midX * windowScale
        XCTAssertEqual(x, header.midX, accuracy: 1, "Scrolling must not move Customize sideways")
        XCTAssertEqual(add.frame.midX, before.midX, accuracy: 1, "Favorites must keep their width while scrolling")
    }

    @MainActor func testReturningFromTheNextTabKeepsTheStartPagePosition() throws {
        try openScrollableStartPage()
        let add = app.buttons["Add favorite"]
        let top = add.frame.midY
        scrollStartPage(past: top)
        let scrolled = add.frame.midY
        XCTAssertLessThan(scrolled, top - 50)

        // Open the next tab from the page menu. From the overview, its New tab page flies out over two live cards
        // full of favorites before the address takes the keyboard, and XCTest's idle wait ends before that flight
        // does: on a hosted iPad the flight used the keyboard's whole ceiling. The overview's New tab is covered in
        // TabOverviewUITests.
        openTab(named: "New Tab")
        endAddressEditing()
        XCTAssertEqual(add.frame.midY, top, accuracy: 1, "A new tab starts at the top")
        let tabs = app.buttons["Tabs"].firstMatch
        tabs.tap()
        app.buttons["Close Start Page"].firstMatch.tap()
        app.buttons["Start Page"].firstMatch.tap()
        XCTAssertTrue(app.scrollViews["browser.previewGrid"].disappears())
        XCTAssertEqual(add.frame.midY, scrolled, accuracy: 1, "The original tab must keep its scroll position")
    }

    func testTheStartPageShowsTheSectionsChosenForIt() {
        // The choice is given to this launch alone, so it is not left behind for the next test.
        configure(["-xenon.start.sections": "recentlyClosed"])
        openPrivateTab()
        let customize = app.buttons["Customize start page"]
        XCTAssertTrue(customize.appears())
        XCTAssertFalse(app.buttons["Add favorite"].exists)
        // Its own button opens the choice, where Favorites waits to be shown again.
        customize.tap()
        XCTAssertTrue(app.navigationBars["Start Page"].appears())
        XCTAssertTrue(app.buttons["Show Favorites"].exists)
        // The sheet keeps a stack of its own, which must carry the Background page too.
        app.buttons["Background"].tap()
        XCTAssertTrue(app.navigationBars["Background"].appears())
    }

    func testAnUpdateOffersWhatChangedOnTheStartPageUntilTheOfferIsClosed() {
        configure(["-xenon.notes.owed": "YES"])
        // A restored window may still be showing an article from its own session.
        openTab(named: "New Tab")
        let offer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'What’s New in Xenon'")).firstMatch
        XCTAssertTrue(offer.appears())
        app.buttons["Close What’s New"].tap()
        XCTAssertTrue(offer.disappears())
    }

    func testTheStartPageStaysInUseWhileTheAddressHasTheKeyboard() {
        // A new tab opens with the keyboard up, and nothing lies over its start page.
        openPrivateTab()
        app.buttons["Add favorite"].firstMatch.tap()
        XCTAssertTrue(app.textFields["URL"].appears())
    }

    func testOpeningAFavoriteEndsAddressEditing() throws {
        let page = try readingFixture()
        configure(["-xenon.address.startPage": "YES"])
        try openScrollableStartPage(favoriteCount: 1, firstURL: page)
        let address = app.textFields["Address"].firstMatch
        // Open from the blank tab, then from the start page over the site, even at the same URL.
        for createsPage in [true, false] {
            address.waitForRest()
            address.tap()
            waitForAddressKeyboard()
            let favorite = app.buttons["Tile 1"].firstMatch
            favorite.waitForRest()
            awaitFixtureResponse(for: "/", createsPage: createsPage) { favorite.tap() }
            XCTAssertTrue(app.webViews.staticTexts["Long article"].appears())
            waitForKeyboardDismissal(resting: address)
            waitForAddress(address, toEqual: "127.0.0.1")
        }
    }

    @MainActor func testSwitchingCollectionsEndsFavoriteReordering() throws {
        try openScrollableStartPage(favoriteCount: 2)
        app.buttons["Favorites"].firstMatch.tap()
        let reorder = app.buttons["Reorder Favorites"]
        XCTAssertTrue(reorder.appears())
        reorder.tap()
        XCTAssertTrue(app.buttons["Done Reordering"].exists)
        let picker = app.segmentedControls.firstMatch
        picker.buttons["Bookmarks"].tap()
        XCTAssertTrue(app.buttons["New Folder"].appears(within: controlTimeout))
        picker.buttons["Favorites"].tap()
        XCTAssertTrue(reorder.appears(within: controlTimeout), "Leaving Favorites must end reordering")
    }
}
