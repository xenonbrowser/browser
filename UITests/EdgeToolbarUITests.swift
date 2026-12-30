import os
import UIKit
import XCTest

final class EdgeToolbarUITests: BrowserUITests {
    private func openDuoSplit(_ posture: DuoPosture) throws -> XCUIElementQuery {
        configure(["-xenon.address.open": "Bottom", "-xenon.address.folded": "Bottom",
                   "-xenon.pill.bottom": "NO", "-xenon.defaultBrowser.offerDone": "YES"])
        try setDuoPosture(posture)
        openPageMenu()
        chooseMenuItem("Tab Actions", "Open Split View")
        let addresses = app.textFields.matching(identifier: "Address")
        XCTAssertTrue(settles { addresses.count == 2 })
        return addresses
    }

    func testLaptopKeyboardKeepsSplitPagesStacked() throws {
        let addresses = try openDuoSplit(.laptop)
        let middle = windowFrame.midY
        let upper = addresses.element(boundBy: 0), lower = addresses.element(boundBy: 1)
        for (field, word) in [(lower, "lower"), (upper, "upper")] {
            upper.waitForFrame { $0.maxY < middle }
            lower.waitForFrame { $0.minY > middle }
            field.waitForRest()
            XCTAssertTrue(settles { field.isHittable })
            field.tap()
            waitForAddressKeyboard()
            let keyboard = app.keyboards.firstMatch
            keyboard.waitForRest()
            // The lower editor moves ahead of the other field in accessibility order.
            // Find the field that actually received the keystrokes after it moved.
            app.typeText(word)
            let editor = addresses.matching(NSPredicate(format: "value == %@", word)).firstMatch
            XCTAssertTrue(editor.appears())
            editor.waitForRest()
            attachScreenshot(named: "\(word) address")
            XCTAssertGreaterThan(editor.frame.width, windowFrame.width / 2, "Editing flipped the pages into columns")
            XCTAssertLessThanOrEqual(editor.frame.maxY, keyboard.frame.minY + 1)
            XCTAssertTrue(editor.isHittable)
            endAddressEditing()
        }
        lower.waitForFrame { $0.minY > middle }
    }

    func testClosingDuoKeepsTheRightAddressSelection() throws {
        let addresses = try openDuoSplit(.open)
        let right = addresses.element(boundBy: 1)
        let middle = windowFrame.midX
        right.waitForFrame { $0.minX > middle }
        right.waitForRest()
        XCTAssertTrue(settles { right.isHittable })
        right.tap()
        waitForAddressKeyboard()
        right.typeText("cobalt")
        waitForAddress(right, toEqual: "cobalt")
        right.waitForRest()
        right.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).doubleTap()
        try setDuoPosture(.closed)
        XCTAssertTrue(settles { addresses.count == 1 })
        let cover = addresses.firstMatch
        cover.waitForRest()
        XCTAssertEqual(cover.value as? String, "cobalt", "Folding discarded the active address")
        // No tap to restore focus. Typing must replace precisely the selected word.
        cover.typeText("jade")
        waitForAddress(cover, toEqual: "jade")
        attachScreenshot(named: "Closed onto the right address")
        try setDuoPosture(.open)
        XCTAssertTrue(settles { addresses.count == 2 })
        right.waitForFrame { $0.minX > middle }
        waitForAddress(right, toEqual: "jade")
        attachScreenshot(named: "Both addresses restored")
    }

    func testBookDragMovesBothControlsOverOneStartPage() throws {
        // A launch argument for the side would override the drag. Start on either saved edge.
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.buttons": "backForward,handle,share,tabs",
                   "-xenon.start.glow": "YES", "-xenon.support.theme": "Default",
                   "-xenon.support.background": "Default", "-xenon.defaultBrowser.offerDone": "YES"])
        try setDuoPosture(.book)
        let handle = app.buttons["Toolbar handle"].firstMatch
        let address = app.textFields["Address"].firstMatch
        XCTAssertTrue(app.buttons["Customize start page"].appears())
        XCTAssertTrue(settles { handle.exists && handle.isHittable && address.exists })
        handle.waitForRest()
        let window = windowFrame
        address.waitForFrame { $0.maxX < window.midX || $0.minX > window.midX }
        address.waitForRest()
        let right = handle.frame.midX > window.midX
        func onSide(_ frame: CGRect, right: Bool) -> Bool {
            right ? frame.minX > window.midX : frame.maxX < window.midX
        }
        address.waitForFrame { onSide($0, right: right) }
        attachScreenshot(named: "Book before dragging")
        let grip = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let distance = (right ? -0.8 : 0.8) * window.width
        grip.press(forDuration: 0.05, thenDragTo: grip.withOffset(CGVector(dx: distance, dy: 0)))
        handle.waitForFrame { onSide($0, right: !right) }
        address.waitForFrame { onSide($0, right: !right) }
        address.waitForRest()
        attachScreenshot(named: "Book after dragging")
        // The blue landscape must reach both leaves, including the one without any controls.
        for x in [0.15, 0.85] {
            XCTAssertTrue(settles {
                guard let pixel = displayedColor(in: { image in
                    CGRect(x: CGFloat(image.width) * x, y: CGFloat(image.height) * 0.8, width: 16, height: 16)
                }) else { return false }
                return pixel.blue > pixel.red + 10
            }, "Missing start page landscape at \(x) of the book")
        }
    }

    func testReturningToLoadedProfileShowsTheDocumentEvenAfterReload() throws {
        launchWithWorkProfile()
        let hinge = simulatorHinge()
        fold(to: .pi)
        if hinge == nil { orientation = .landscapeLeft }
        let first = OSAllocatedUnfairLock(initialState: true)
        let local = try LocalPageFixture { path in
            let color: String
            if path == "/home" {
                let original = first.withLock { initial in
                    defer { initial = false }
                    return initial
                }
                color = original ? "#00ff00" : "#00ffff"
            } else { color = "#ff0000" }
            let html = """
                <meta name="viewport" content="width=device-width">
                <meta name="theme-color" content="#131e47">
                <style>html,body{margin:0;background:#131e47}main{position:fixed;inset:15%;background:\(color)}</style>
                <main>\(path == "/home" ? "Home document" : "Work document")</main>
                """
            return ("text/html", Data(html.utf8))
        }
        origin = local
        launchOntoRestoredPage(try local.url("/home"), title: "Home")
        if hinge != nil {
            // The upright Duo opens to a landscape interface on its inner display.
            app.windows.firstMatch.waitForFrame { $0.width > $0.height && $0.height > 600 }
        }
        // A completed request and a live DOM can both belong to a detached web view.
        func showsHome(reloaded: Bool = false) -> Bool {
            let pixel = displayedColor { image in
                CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)
            }
            guard let pixel else { return false }
            return pixel.green > 180 && pixel.red < 100 && (reloaded ? pixel.blue > 180 : pixel.blue < 100)
        }
        guard settles({ showsHome() }) else { return XCTFail("Initial profile never displayed its green document") }
        let control = app.buttons["Switch Profile"].firstMatch
        func choose(_ name: String) {
            control.tap()
            let target = app.buttons["Switch to " + name]
            XCTAssertTrue(target.appears())
            target.tap()
            XCTAssertTrue(settles { control.value as? String == name })
        }
        choose("Work")
        let address = app.textFields["Address"].firstMatch
        address.tap()
        waitForAddressKeyboard()
        address.typeText(try local.url("/work").absoluteString)
        awaitFixtureResponse(for: "/work", submitsAddress: true) { address.typeText("\n") }
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Work document"].appears())
        waitForKeyboardDismissal(resting: control)
        choose("Default")
        let visibleBeforeReload = settles { showsHome() }
        awaitFixtureResponse(for: "/home", commits: false) { app.buttons["Reload"].firstMatch.tap() }
        XCTAssertTrue(settles { showsHome(reloaded: true) }, "The returning profile stayed blank after Reload")
        XCTAssertTrue(visibleBeforeReload, "The returning profile lost its already loaded document")
    }

    func testEachDuoDisplayKeepsItsOwnBrowserLayout() throws {
        orientation = .portrait
        configure(["-xenon.browserLayout": "Classic Browser", "-xenon.browserLayout.open": "Xenon",
                   "-xenon.pill.bottom": "NO", "-xenon.pill.buttons": "backForward,handle,share,tabs"])
        try requireDuoCover()
        let handle = app.buttons["Toolbar handle"].firstMatch
        let tabs = app.buttons["Tabs"].firstMatch
        let address = app.textFields["Address"].firstMatch
        /// Classic Browser's tab button shares the address's row. Xenon's stands in the rail, under its handle.
        func shows(classic: Bool, _ display: String, line: UInt = #line) {
            XCTAssertTrue(settles {
                handle.exists != classic && tabs.exists && (abs(tabs.frame.midY - address.frame.midY) < 4) == classic
            }, "The \(display) display must use \(classic ? "Classic Browser" : "Xenon")", line: line)
        }
        shows(classic: true, "cover")
        try setDuoPosture(.open)
        shows(classic: false, "inner")
        try setDuoPosture(.closed)
        shows(classic: true, "cover")
    }

    func testToolbarTrayScrollsFromAButtonWithoutAddingIt() {
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": "",
                   "-xenon.pill.buttons": "backForward,handle,share,tabs"])
        let handle = app.descendants(matching: .any)["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears())
        // Move before lifting. If opening waits for release this moves the whole pill instead.
        let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: toolbarHold, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -60)))
        let items = app.descendants(matching: .any)
        let tile = items["toolbar.tray.history"].firstMatch
        XCTAssertTrue(tile.appears())
        let initialY = tile.frame.midY
        tile.swipeUp()
        XCTAssertTrue(settles { !tile.exists || tile.frame.midY < initialY - 44 },
                      "A vertical swipe on a tile must scroll the tray")
        XCTAssertFalse(items["toolbar.slot.history"].firstMatch.exists)
        items["toolbar.slot.handle"].firstMatch.tap()
        XCTAssertTrue(handle.appears(), "Tapping the editing handle should close the tray and leave the toolbar visible")
    }

    func testCustomizeToolbarFromTheHandle() {
        configure(["-xenon.pill.bottom": "NO"])
        // The launch's start page already shows every standard button at rest.
        let handle = app.descendants(matching: .any)["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears())
        handle.waitForRest()
        handle.press(forDuration: toolbarHold)
        let settings = app.buttons["Toolbar Settings"]
        XCTAssertTrue(settings.appears(), "Holding the handle should open Customize Toolbar")
        // XCTest reports a modal view as an alert and checks it before each action outside it. VoiceOver keeps to it.
        XCTAssertTrue(app.alerts.firstMatch.buttons["Toolbar Settings"].exists,
                      "The editor's controls must belong to its modal view")

        let items = app.descendants(matching: .any)
        let share = items["toolbar.slot.share"].firstMatch
        let grip = items["toolbar.slot.handle"].firstMatch
        let search = items["toolbar.slot.search"].firstMatch
        let unpinnedShare = items["toolbar.tray.share"].firstMatch
        // A launch override would hide this test's own edits, so put back what an interrupted run saved: Search in the
        // tray and Share below the handle.
        if search.exists {
            search.tap()
            XCTAssertTrue(search.disappears())
        }
        if share.exists, share.frame.midY < grip.frame.midY {
            share.tap()
            XCTAssertTrue(share.disappears())
        }
        if !share.exists {
            unpinnedShare.waitForRest()
            unpinnedShare.tap()
            share.waitForFrame { $0.midY > grip.frame.midY }
            share.waitForRest()
        }
        share.press(forDuration: 0.15, thenDragTo: grip)
        share.waitForFrame { $0.midY < grip.frame.midY }

        items["toolbar.tray.search"].firstMatch.press(forDuration: 0.15, thenDragTo: share)
        search.waitForFrame { $0.midY < share.frame.midY }
        share.press(forDuration: 0.15, thenDragTo: items["toolbar.tray.bookmarks"].firstMatch)
        XCTAssertTrue(unpinnedShare.appears())
        XCTAssertFalse(share.exists)

        settings.tap()
        let toolbars = app.navigationBars["Toolbars & Menus"]
        XCTAssertTrue(toolbars.appears())
        // The inline demo has room for Back and the handle, so Search can move into More.
        // Compare the saved order at the same window size as the live toolbar.
        app.buttons["Expand toolbar demo"].tap()
        let demo = app.navigationBars["Toolbar Demo"]
        XCTAssertTrue(demo.appears())
        let preview = items["Toolbar preview"].firstMatch
        let order = preview.value as? String ?? ""
        XCTAssertTrue(order.contains("Search, Handle"), order)
        demo.buttons["Done"].tap()
        XCTAssertTrue(toolbars.appears())
        app.buttons["Toolbar Buttons"].tap()
        let reset = app.buttons["Reset Toolbar Buttons"]
        // Reset is the final row, so a fling cannot overshoot it.
        let form = app.collectionViews.firstMatch
        for _ in 0..<5 {
            if reset.exists && reset.isHittable { break }
            form.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(reset.isHittable)
        reset.tap()
        // Later launches read the saved order. Reset disables itself once the standard toolbar is back.
        XCTAssertTrue(settles { !reset.isEnabled }, "Reset should restore the standard toolbar buttons")
    }

    func testExistingTesterCanDismissTheTipAndGiveGeneralFeedbackAfterRelaunch() throws {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "NO",
                   "-xenon.pill.bottom": "NO", "-xenon.pill.buttons": "tabs,search"])
        let dismiss = app.buttons["Dismiss feedback tip"]
        XCTAssertTrue(dismiss.appears())
        dismiss.tap()
        try relaunchUsingSavedValue(for: "-xenon.feedback.tipSeen")
        XCTAssertTrue(app.buttons["Send Feedback"].appears())
        XCTAssertFalse(dismiss.exists)
        openFeedbackTopics()
        app.buttons["Xenon in General"].tap()
        XCTAssertTrue(app.navigationBars["Send Feedback"].appears())
        XCTAssertTrue(app.staticTexts["Area"].appears())
    }

    /// The toolbar slides into place after a launch or a turn. A tap on Send Feedback resolved on the way landed on Tabs
    /// beside it and opened the tab overview (run 51883778975).
    private func openFeedbackTopics() {
        let feedback = app.buttons["Send Feedback"]
        XCTAssertTrue(feedback.appears())
        feedback.waitForRest()
        feedback.tap()
        XCTAssertTrue(app.buttons["This Page"].appears(), "Send Feedback must offer its topics")
    }

    private func reportCurrentPage() {
        openFeedbackTopics()
        app.buttons["This Page"].tap()
        XCTAssertTrue(app.navigationBars["Report a Problem"].appears())
    }

    /// Uses the edit menu, which ends in the same `paste(_:)` as Command-V. A hardware key makes the on-screen keyboard
    /// give way, which loses that key, and the next touch brings the keyboard back, so the sheet moves under the finger
    /// and no menu opens (XEN-519).
    private func paste(into message: XCUIElement) {
        message.waitForRest()
        message.press(forDuration: 1)
        let paste = app.menuItems["Paste"].firstMatch
        XCTAssertTrue(paste.appears(), "The message must offer Paste")
        paste.waitForRest()
        paste.tap()
    }

    private var openedScreenshot: XCUIElement { app.images["Attached screenshot"].firstMatch }

    private var screenshotControls: XCUIElement { app.navigationBars["Screenshot"].firstMatch }

    private var screenshotMarkup: XCUIElement { app.buttons["Markup"].firstMatch }

    private func openScreenshot(_ thumbnail: XCUIElement) {
        XCTAssertTrue(thumbnail.appears())
        thumbnail.waitForRest()
        thumbnail.tap()
        XCTAssertTrue(openedScreenshot.appears(), "An attached screenshot must open for inspection")
        openedScreenshot.waitForRest()
    }

    private func closeScreenshot() {
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(openedScreenshot.disappears())
    }

    func testFeedbackActionsUseTheLowerDuoRail() throws {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        try requireDuoCover()
        reportCurrentPage()
        let close = app.buttons["Close"]
        let send = app.buttons["feedback.sendButton"]
        XCTAssertTrue(send.appears())
        XCTAssertEqual(close.frame.midX, send.frame.midX, accuracy: 2)
        XCTAssertLessThan(app.frame.maxY - max(close.frame.maxY, send.frame.maxY), close.frame.height * 1.5,
                          "Keep Close and Send at the bottom of the rail")
    }

    // iPadOS opens its menu bar from any touch in its status row, so the address takes the row only without one.
    func testTopAddressTakesTheRowOfAHiddenStatusBarOnAnIPad() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else { throw XCTSkip("Requires an iPad") }
        orientation = .portrait
        configure(["-xenon.address.open": "Top", "-xenon.address.hideStatusBar": "YES", "-xenon.pill.bottom": "NO"])
        try launchOntoPanelPage()
        let menu = app.buttons["Xenon menu"].firstMatch, header = app.webViews.firstMatch.staticTexts["Inbox"]
        let ownsRow = { menu.frame.minY < 20 && header.frame.minY >= menu.frame.maxY }
        XCTAssertTrue(settles(ownsRow), "The address rests at \(menu.frame), over a page that starts at \(header.frame)")
        app.textFields.firstMatch.tap()
        waitForAddressKeyboard()
        endAddressEditing()
        XCTAssertTrue(settles(ownsRow), "The address came back to \(menu.frame), with the page at \(header.frame)")
        // With neither the status bar nor the address at the top, the page takes the row.
        let below = header.frame.minY
        openPageMenu()
        chooseMenuItem("Move Aside")
        XCTAssertTrue(settles { menu.frame.minY > 200 && header.frame.minY <= below - 40 },
                      "The address moved to \(menu.frame), over a page that starts at \(header.frame)")
    }

    func testTopAddressRestsBesideTheClockOnTheDuoCover() throws {
        try launchOnTheDuoCover(address: "Top")
        assertAddressRestsBesideTheClock()
        assertAddressIsTypedInAcrossTheCover()
    }

    func testMoveAsideLiftsTheAddressBesideTheClockOnTheDuoCover() throws {
        try launchOnTheDuoCover(address: "Bottom")
        _ = try openReadingFixture()
        XCTAssertGreaterThan(app.textFields.firstMatch.frame.minY, windowFrame.midY)
        openPageMenu()
        chooseMenuItem("Move Aside")
        assertAddressRestsBesideTheClock()
        assertAddressIsTypedInAcrossTheCover()
        XCTAssertLessThan(app.keyboards.firstMatch.frame.minY - app.textFields.firstMatch.frame.maxY, 40,
                          "A bottom address must be typed in at the bottom")
        endAddressEditing()
        assertAddressRestsBesideTheClock()
    }

    private func launchOnTheDuoCover(address: String) throws {
        configure(["-xenon.address.folded": address, "-xenon.pill.bottom": "NO"])
        try requireDuoCover()
    }

    private func assertAddressRestsBesideTheClock(file: StaticString = #filePath, line: UInt = #line) {
        // The cover's status band is 82 points tall, and its clock starts right of the middle.
        let address = app.textFields.firstMatch
        XCTAssertTrue(settles { address.frame.maxY < 82 && address.frame.maxX < 276 },
                      "The address rests at \(address.frame), outside the status band", file: file, line: line)
        attachScreenshot()
    }

    /// The band is too narrow to type in, so a tapped address leaves it for the pane's full width.
    private func assertAddressIsTypedInAcrossTheCover(file: StaticString = #filePath, line: UInt = #line) {
        let address = app.textFields.firstMatch
        address.tap()
        XCTAssertTrue(app.keyboards.firstMatch.appears(), file: file, line: line)
        XCTAssertTrue(settles { address.frame.minY > 82 && address.frame.width > 250 },
                      "The address is typed in at \(address.frame), not across the pane", file: file, line: line)
        attachScreenshot()
    }

    func testFeedbackMarkupSavesTheSelectedAreaInTheAttachment() throws {
        orientation = .portrait
        // PencilKit turns black ink white in dark mode, where it would not cover anything on a white page.
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO",
                   "-xenon.appearance.theme": "Dark"])
        _ = try launchOntoReadingFixture()
        reportCurrentPage()
        app.buttons["Attach Current Page Screenshot"].tap()
        app.buttons["Current View"].firstMatch.tap()
        let thumbnail = app.buttons["View screenshot"].firstMatch
        openScreenshot(thumbnail)
        // A thin upright strip of blank page, which the line below crosses. The pen's colour is whatever was used last.
        func blank() -> Bool {
            guard let strip = displayedColor(in: { screen in
                CGRect(x: screen.width / 2, y: screen.height / 2 - 20, width: 1, height: 40)
            }) else { return false }
            return min(strip.red, strip.green, strip.blue) > 250
        }
        XCTAssertTrue(settles { blank() }, "The fixture must leave the middle of the page blank")
        XCTAssertTrue(screenshotControls.appears(), "The picture must open with its controls")
        openedScreenshot.tap()
        XCTAssertTrue(screenshotControls.disappears(), "A tap must hide the controls")
        openedScreenshot.tap()
        XCTAssertTrue(screenshotControls.appears(), "Another tap must bring them back")
        screenshotMarkup.tap()
        XCTAssertTrue(app.otherElements["Drawing-Palette"].appears(), "Markup must bring its pens")
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)))
        XCTAssertTrue(settles { !blank() }, "The pen must draw across the middle")
        attachScreenshot(named: "Marking up a feedback screenshot")
        closeScreenshot()
        thumbnail.waitForRest()
        XCTAssertTrue(app.staticTexts["Screenshots 1/3"].exists)
        openScreenshot(thumbnail)
        XCTAssertTrue(settles { !blank() }, "The line must still be visible after reopening the saved image")
        attachScreenshot(named: "Reopened markup")
    }

    /// Opens a screenshot of the page with Apple's pens over it, and returns the pens.
    private func openMarkupOnTheDuoCover() throws -> XCUIElement {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        try requireDuoCover { _ = try launchOntoReadingFixture() }
        reportCurrentPage()
        app.buttons["Attach Current Page Screenshot"].tap()
        app.buttons["Current View"].firstMatch.tap()
        openScreenshot(app.buttons["View screenshot"].firstMatch)
        screenshotMarkup.tap()
        let palette = app.otherElements["Drawing-Palette"]
        XCTAssertTrue(palette.appears())
        return palette
    }

    func testFeedbackColorPickerCoversTheMarkupRailOnTheDuoCover() throws {
        let palette = try openMarkupOnTheDuoCover()
        let done = app.buttons["Done"].firstMatch
        let colors = app.buttons["Color picker"].firstMatch
        // The cover opens with the pens folded into one, and asking whether a folded pen is hittable takes over 2 s.
        if palette.frame.width < app.frame.width / 2 { palette.tap() }
        XCTAssertTrue(settles { colors.isHittable })
        colors.waitForRest()
        let close = app.buttons["close"].firstMatch
        // The wheel misses a tap as short as XCTest's.
        XCTAssertTrue(SystemView.colorPicker.shows(close) { colors.press(forDuration: 0.1) },
                      "The color wheel must open the color picker")
        close.waitForRest()
        attachScreenshot(named: "Color picker over the Duo rail")
        XCTAssertFalse(done.isHittable, "The color picker must cover the rail's buttons")
        close.tap()
        XCTAssertTrue(close.disappears())
        XCTAssertTrue(settles { done.isHittable })
    }

    func testFeedbackMarkupKeepsItsPensOnBothDuoDisplays() throws {
        let palette = try openMarkupOnTheDuoCover()
        let done = app.buttons["Done"].firstMatch, undo = app.buttons["Undo"].firstMatch
        XCTAssertTrue(undo.appears())
        let rail = app.frame.width * 0.8
        for button in [done, undo, screenshotMarkup] {
            XCTAssertGreaterThan(button.frame.minX, rail, "\(button.label) belongs in the side rail")
        }
        attachScreenshot(named: "Marking up on a Duo")
        func draw() {
            openedScreenshot.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: openedScreenshot.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)))
        }
        draw()
        XCTAssertTrue(settles { undo.isEnabled })
        for (display, posture) in [("inner", DuoPosture.open), ("cover", .closed)] {
            try setDuoPosture(posture)
            XCTAssertTrue(settles { undo.exists && undo.isEnabled }, "The drawing must stay on the \(display) display")
            XCTAssertTrue(palette.appears(), "The pens must stay out on the \(display) display")
            attachScreenshot(named: "Marking up on the \(display) display")
        }
        undo.tap()
        XCTAssertTrue(settles { !undo.isEnabled })
        draw()
        XCTAssertTrue(settles { undo.isEnabled }, "The pen must still draw")
    }

    /// iOS names the app a pasted image came from in a notice over the top of the screen, for about 3 s and in a process
    /// XCTest cannot see. Across an upright iPhone it covers Markup, which still reads as hittable, and takes its tap.
    /// This test stays on its side, where the notice is in the middle and clear of the buttons.
    func testPrivateLockClosesAnOpenFeedbackScreenshot() throws {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO",
                   "-xenon.private.lock": "YES"])
        // The lock covers a private tab with or without a page, and typing an address took a quarter of the time budget.
        openPrivateTab()
        endAddressEditing(resting: app.buttons["Send Feedback"])
        reportCurrentPage()
        addTeardownBlock { @MainActor in UIPasteboard.general.items = [] }
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 60)).image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
        }
        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        message.tap()
        XCTAssertTrue(app.keyboards.keys.firstMatch.appears())
        paste(into: message)
        openScreenshot(app.buttons["View screenshot"].firstMatch)
        screenshotMarkup.waitForRest()
        attachScreenshot(named: "Markup clear of the paste notice")
        // The pens have a window of their own.
        screenshotMarkup.tap()
        let palette = app.otherElements["Drawing-Palette"]
        XCTAssertTrue(palette.appears())
        XCUIDevice.shared.press(.home)
        app.activate()
        let lock = app.staticTexts["Private Browsing Is Locked"].firstMatch
        XCTAssertTrue(lock.appears(), "The private tab must come back locked")
        XCTAssertFalse(openedScreenshot.exists, "The lock must close the picture over it")
        XCTAssertFalse(palette.exists, "The lock must put the pens away")
        XCTAssertTrue(settles { lock.isHittable }, "Nothing may stay over the lock")
        XCTAssertTrue(settles {
            guard let center = displayedColor(in: { screen in
                CGRect(x: screen.width / 2, y: screen.height / 2, width: 1, height: 1)
            }) else { return false }
            return !(center.green > 150 && center.red < 100 && center.blue < 130)
        }, "The private picture must not stay on the screen")
        attachScreenshot(named: "Private lock over a feedback screenshot")
    }

    func testPullingTheEdgeNubInwardBringsTheToolbarsBack() throws {
        _ = try openTabBarFixture(["-xenon.pill.bottom": "NO", "-xenon.pill.onRight": "YES", "-xenon.pill.fraction": "1"])
        let nub = try hideToolbarsWithTheHandle()
        let start = nub.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // Lifting this far from the nub is no tap on it.
        let inward: CGFloat = nub.frame.midX > app.frame.midX ? -160 : 160
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: inward, dy: 0)))
        XCTAssertTrue(app.buttons["Tabs"].firstMatch.appears())
        XCTAssertTrue(app.textFields.firstMatch.isHittable)
    }

    func testTheEdgeNubMovesAndTheButtonsComeOutWhereItIsPutDown() throws {
        // The buttons keep their place between launches, and a launch argument would pin it, so the nub is
        // moved from wherever it stands.
        let page = try openTabBarFixture(["-xenon.pill.bottom": "NO"])
        let nub = try hideToolbarsWithTheHandle()
        let middle = CGVector(dx: 0.5, dy: 0.5)
        assertTheNubStaysWhereItIsPutDownAlongItsEdge(nub)
        // Put down across the page, it takes the other edge at the height it had.
        let second = nub.frame
        let startedOnRight = second.midX > app.frame.midX
        let lift = nub.coordinate(withNormalizedOffset: middle)
        let far = app.frame.width * (startedOnRight ? 0.2 : 0.8) - second.midX
        lift.press(forDuration: 0.05, thenDragTo: lift.withOffset(CGVector(dx: far, dy: 0)))
        func crossed() -> Bool {
            nub.exists && (nub.frame.midX > self.app.frame.midX) != startedOnRight
                && abs(nub.frame.midY - second.midY) < 30
        }
        XCTAssertTrue(settles(crossed), "The nub rests at \(nub.frame), put down across the page from \(second)")
        nub.waitForRest()
        // The buttons come out where the nub stands.
        let stood = nub.frame
        tapRecallNub(nub, in: page)
        let back = app.buttons["Back"].firstMatch, tabs = app.buttons["Tabs"].firstMatch
        tabs.waitForFrame { frame in
            back.exists && abs((back.frame.minY + frame.maxY) / 2 - stood.midY) <= 30
        }
        XCTAssertEqual(tabs.frame.midX > app.frame.midX, stood.midX > app.frame.midX,
                       "The buttons came out on the edge the nub left")
        XCTAssertEqual((back.frame.minY + tabs.frame.maxY) / 2, stood.midY, accuracy: 30,
                       "The buttons came out away from where the nub stood")
    }

    func testTheEdgeNubOfControlsMovedAsideStaysWhereItIsPutDown() throws {
        // Put down, the controls go back to their own place, where the address takes other room than it did
        // moved aside.
        _ = try openTabBarFixture(["-xenon.pill.bottom": "NO"])
        let handle = app.descendants(matching: .any)["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears())
        let rested = handle.frame
        openPageMenu()
        chooseMenuItem("Move Aside")
        XCTAssertTrue(settles { handle.exists && handle.frame != rested }, "The buttons stay where they rested")
        handle.waitForRest()
        assertTheNubStaysWhereItIsPutDownAlongItsEdge(try hideToolbarsWithTheHandle())
    }

    private func assertTheNubStaysWhereItIsPutDownAlongItsEdge(_ nub: XCUIElement, file: StaticString = #filePath,
                                                               line: UInt = #line) {
        let first = nub.frame
        let along: CGFloat = first.midY > app.frame.midY ? -200 : 200
        let grip = nub.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.05, thenDragTo: grip.withOffset(CGVector(dx: 0, dy: along)))
        XCTAssertTrue(settles { nub.exists && abs(nub.frame.midY - (first.midY + along)) < 30 },
                      "The nub rests at \(nub.frame), put down \(along)pt along its edge from \(first)", file: file, line: line)
        nub.waitForRest(file: file, line: line)
    }

    /// Opens a page that does not scroll and pins a header and a tab bar of its own, with Xenon's buttons
    /// where `layout` puts them, whatever an earlier session chose.
    private func openTabBarFixture(_ layout: [String: String]) throws -> XCUIElement {
        configure(["-xenon.pill.buttons": Self.standardButtons])
        configure(layout)
        return try openReadingFixture(path: "tabbar")
    }

    // The nub's hit box extends beyond the page. On a letterboxed iPad, XCTest can send
    // a tap relative to that clipped box into the screen margin. Start from the page edge
    // and tap the inboard part of the same target, clear of the system edge gesture.
    private func tapRecallNub(_ nub: XCUIElement, in page: XCUIElement) {
        let target = nub.frame, bounds = page.frame
        let right = target.midX > bounds.midX
        let inset = target.width * 0.6
        let edge = CGVector(dx: right ? 1 : 0, dy: (target.midY - bounds.minY) / bounds.height)
        page.coordinate(withNormalizedOffset: edge)
            .withOffset(CGVector(dx: right ? -inset : inset, dy: 0)).tap()
    }

    /// Sends the toolbars away with the pill's handle, as on a page that does not scroll, and returns what recalls them.
    private func hideToolbarsWithTheHandle(
        matching frame: @escaping (CGRect) -> Bool = { abs($0.width - 44) <= 1 && abs($0.height - 60) <= 1 }
    ) throws -> XCUIElement {
        let handle = app.descendants(matching: .any)["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears())
        handle.tap()
        let nub = app.buttons["Show toolbars"]
        // During the transition the accessibility frame can still span most of the window.
        nub.waitForFrame(frame)
        return nub
    }
}
