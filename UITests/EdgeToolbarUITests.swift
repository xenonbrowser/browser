import os
import UIKit
import XCTest

final class EdgeToolbarUITests: BrowserUITests {
    func testSideToolbarSwitchesProfileInPlace() {
        launchWithWorkProfile()
        let control = app.buttons["Switch Profile"].firstMatch
        guard control.appears() else { return XCTFail("Multiple profiles need a quick switcher on the side toolbar") }
        XCTAssertEqual(control.value as? String, "Default")
        control.tap()
        let work = app.buttons["Switch to Work"]
        XCTAssertTrue(work.appears())
        XCTAssertTrue(app.buttons["Profile settings"].exists)
        work.tap()
        XCTAssertTrue(settles { control.value as? String == "Work" }, "The switcher still names the old profile")
        control.tap()
        XCTAssertTrue(app.buttons["Switch to Default"].appears())
    }

    func testFirstAddressLoadsAfterSwitchingIntoAProfile() throws {
        launchWithWorkProfile()
        let url = try readingFixture()
        let control = app.buttons["Switch Profile"].firstMatch
        XCTAssertTrue(control.appears())
        control.tap()
        let work = app.buttons["Switch to Work"]
        XCTAssertTrue(work.appears())
        work.tap()
        XCTAssertTrue(settles { control.value as? String == "Work" }, "The switcher still names the old profile")
        let address = app.textFields["Address"].firstMatch
        address.tap()
        waitForAddressKeyboard()
        address.typeText(url.absoluteString)
        // The profile's first address creates the tab's web view, so WebKit's cold start is a stage of its own.
        awaitFixtureResponse(for: "/", createsPage: true, submitsAddress: true) { address.typeText("\n") }
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Long article"].appears(),
                      "The first page must render without opening a second tab")
    }

    func testReturningToLoadedProfileShowsTheDocumentEvenAfterReload() throws {
        launchWithWorkProfile()
        let hinge = simulatorHinge()
        hinge?.setValue(CGFloat.pi, forKey: "angle")
        if hinge == nil { XCUIDevice.shared.orientation = .landscapeLeft }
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
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.browserLayout": "Classic Browser", "-xenon.browserLayout.open": "Xenon",
                   "-xenon.pill.bottom": "NO", "-xenon.pill.buttons": "backForward,handle,share,tabs"])
        try requireDuoCover()
        let hinge = try XCTUnwrap(simulatorHinge())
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
        hinge.setValue(CGFloat.pi, forKey: "angle")
        app.windows.firstMatch.waitForFrame { $0.width > $0.height && $0.height > 600 }
        shows(classic: false, "inner")
        hinge.setValue(CGFloat.zero, forKey: "angle")
        app.windows.firstMatch.waitForFrame { $0.width < $0.height && $0.width < 500 }
        shows(classic: true, "cover")
    }

    func testProfileGearOpensProfileSettingsAndRemovalUsesTheToolbar() {
        launchWithWorkProfile()
        let control = app.buttons["Switch Profile"].firstMatch
        guard control.appears() else { return XCTFail("Missing profile popover entry point") }
        control.tap()
        let gear = app.buttons["Profile settings"]
        XCTAssertTrue(gear.appears())
        gear.tap()
        let edit = app.buttons["Edit Work"]
        XCTAssertTrue(edit.appears(), "The gear should open Profiles directly")
        edit.tap()
        let remove = app.toolbars.buttons["Remove Work"].firstMatch
        XCTAssertTrue(remove.appears(), "Removal should be in the editor toolbar")
        remove.tap()
        let confirm = app.buttons["Remove from This Device"]
        XCTAssertTrue(confirm.appears())
        confirm.tap()
        XCTAssertTrue(remove.disappears())
        XCTAssertTrue(edit.disappears())
        XCTAssertTrue(app.buttons["Edit Default"].appears())
    }

    func testEditingInReaderShowsTheUsualButtonsAndMore() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": "settings",
                   "-xenon.pill.buttons": "tabs,handle,reader,share,reload,bookmarks,find,newTab,history"])
        _ = try openReadingFixture(path: "reader-auto")
        XCTAssertTrue(app.buttons["New Tab"].firstMatch.appears(), "The saved seventh button should fit before Reader")
        openPageMenu()
        chooseMenuItem("Show Reader")
        let appearance = app.buttons["Reader Appearance"]
        XCTAssertTrue(appearance.appears())
        let items = app.descendants(matching: .any)
        let handle = items["Toolbar handle"].firstMatch
        handle.waitForRest()
        handle.press(forDuration: toolbarHold)
        XCTAssertTrue(items["toolbar.slot.handle"].firstMatch.appears())
        XCTAssertTrue(items["toolbar.slot.reader"].firstMatch.exists, "Editing must restore the saved Reader shortcut")
        XCTAssertTrue(items["toolbar.slot.newTab"].firstMatch.exists, "Editing must restore the seventh saved button")
        XCTAssertFalse(items["toolbar.slot.history"].firstMatch.exists)
        XCTAssertTrue(items["toolbar.slot.more"].firstMatch.exists)
        attachScreenshot(named: "Editing the normal toolbar in Reader")
        app.buttons["Done"].tap()
        XCTAssertTrue(appearance.appears())
        XCTAssertFalse(app.buttons["New Tab"].firstMatch.exists)
    }

    func testKeepAnExtraButtonInMoreFromTheHandle() {
        XCUIDevice.shared.orientation = .portrait
        // A launch override would hide this test's own edit, so the More choice an earlier run saved on this
        // simulator (a retry's included) is cleared in the editor below.
        configure(["-xenon.pill.bottom": "NO",
                   "-xenon.pill.buttons": "backForward,handle,share,tabs,reload,find,newTab,history"],
                  usingSavedValuesFor: ["-xenon.pill.overflow"])
        let handle = app.descendants(matching: .any)["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears())
        handle.waitForRest()
        handle.press(forDuration: toolbarHold)
        let more = app.segmentedControls.buttons["More"]
        XCTAssertTrue(more.appears(), "Holding the handle should let me edit More")
        more.tap()
        let search = app.buttons["toolbar.more.search"]
        XCTAssertTrue(search.appears())
        let history = app.buttons["toolbar.more.history"]
        if search.isSelected {
            search.tap()
            XCTAssertTrue(settles { !search.isSelected })
        }
        if history.exists { history.tap() }
        XCTAssertTrue(history.disappears(), "History should fill the last regular slot")
        // A cleared Search slides from More back into the grid.
        search.waitForRest()
        let hint = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Tap a button to keep'")).firstMatch
        XCTAssertTrue(hint.appears())
        XCTAssertLessThanOrEqual(hint.frame.maxY, search.frame.minY, "More instructions should sit above the grid")
        search.tap()
        XCTAssertTrue(settles { search.isSelected })
        XCTAssertTrue(history.appears())
        XCTAssertTrue(history.isSelected, "The displaced last button must immediately belong to More")
        history.waitForRest()
        XCTAssertEqual(history.frame.midY, search.frame.midY, accuracy: 1)
        XCTAssertLessThan(history.frame.midX, search.frame.midX, "The displaced button goes first")
        attachScreenshot(named: "Keep in More from the handle")
        app.segmentedControls.buttons["Toolbar"].tap()
        let items = app.descendants(matching: .any)
        XCTAssertTrue(items["toolbar.slot.more"].firstMatch.appears())
        XCTAssertFalse(items["toolbar.tray.history"].firstMatch.exists)
        app.buttons["Done"].tap()
        let menu = app.buttons["More Toolbar Buttons"]
        XCTAssertTrue(menu.appears())
        // The rail is still leaving the editor when its menu appears. A tap then lands on New Tab.
        menu.waitForRest()
        menu.tap()
        chooseMenuItem("Search")
        waitForAddressKeyboard()
    }

    func testSavedOverflowOpensItsToolbarAction() {
        configure(["-xenon.pill.bottom": "NO",
                   "-xenon.pill.buttons": "tabs,handle,share,reload,bookmarks,newTab,find,newPrivateTab,history",
                   "-xenon.pill.overflow": "settings"])
        let more = app.buttons["More Toolbar Buttons"]
        XCTAssertTrue(more.appears(), "Saved overflow actions need a menu even on a tall toolbar")
        let items = app.descendants(matching: .any)
        let handle = items["Toolbar handle"].firstMatch
        XCTAssertFalse(app.buttons["History"].firstMatch.exists)
        handle.waitForRest()
        handle.press(forDuration: toolbarHold)
        XCTAssertTrue(items["toolbar.slot.handle"].firstMatch.appears())
        XCTAssertFalse(items["toolbar.slot.history"].firstMatch.exists, "Editing must not bring the eighth button back")
        let editMore = items["toolbar.slot.more"].firstMatch
        XCTAssertTrue(editMore.appears())
        editMore.tap()
        let displaced = app.buttons["toolbar.more.history"]
        XCTAssertTrue(displaced.appears())
        XCTAssertTrue(displaced.isSelected, "A previously saved full toolbar should also put its last action in More")
        app.buttons["Done"].tap()
        more.waitForRest()
        more.tap()
        XCTAssertTrue(app.collectionViews.buttons["History"].firstMatch.appears())
        chooseMenuItem("Settings")
        XCTAssertTrue(app.buttons["Search Settings"].appears())
    }

    func testShortEditingRailScrollsToTheLastButton() throws {
        configure(["-xenon.pill.bottom": "NO",
                   "-xenon.pill.buttons": "tabs,handle,share,reload,bookmarks,newTab,find,newPrivateTab,history"])
        try XCTSkipUnless(app.frame.height < 504, "Requires a pane shorter than nine editing slots")
        let items = app.descendants(matching: .any)
        let grip = items["Toolbar handle"].firstMatch
        XCTAssertTrue(grip.appears())
        grip.waitForRest()
        grip.press(forDuration: toolbarHold)
        let middle = items["toolbar.slot.bookmarks"].firstMatch
        XCTAssertTrue(middle.appears())
        XCTAssertFalse(items["toolbar.slot.history"].firstMatch.exists)
        let last = items["toolbar.slot.more"].firstMatch
        XCTAssertTrue(last.appears())
        // More replaces the last saved actions. The shorter editing rail can now fit without a swipe on some
        // phones, but a clipped last slot must still scroll. The rail slides in with the editor, so decide only
        // once More holds still: during the slide it reads as clipped, and on a rail that fits a swipe drags the
        // slot it starts on instead of scrolling.
        last.waitForRest()
        var reachable = last.isHittable
        if !reachable {
            middle.swipeUp()
            last.waitForRest()
            reachable = last.isHittable
        }
        XCTAssertTrue(reachable, "The last editing slot must stay reachable")
        last.tap()
        XCTAssertTrue(app.segmentedControls.buttons["More"].isSelected)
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

    func testTapToAddAndRemoveToolbarButton() {
        // Leave the saved button order writable for both taps.
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": ""])
        let items = app.descendants(matching: .any)
        let handle = items["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears())
        handle.waitForRest()
        handle.press(forDuration: toolbarHold)

        let tile = items["toolbar.tray.search"].firstMatch
        let slot = items["toolbar.slot.search"].firstMatch
        XCTAssertTrue(items["toolbar.slot.handle"].firstMatch.appears())
        // An interrupted run can leave Search pinned after the first tap.
        if slot.exists {
            slot.waitForRest()
            slot.tap()
        }
        XCTAssertTrue(tile.appears())
        tile.waitForRest()
        tile.tap()
        guard slot.appears() else { return XCTFail("Tapping Search should add it to the toolbar") }
        slot.waitForRest()
        XCTAssertGreaterThan(slot.frame.midY, items["toolbar.slot.tabs"].firstMatch.frame.midY)
        XCTAssertFalse(tile.exists)
        attachScreenshot(named: "Search added by tapping")

        slot.tap()
        XCTAssertTrue(tile.appears(), "Tapping the toolbar button should return it to the tray")
        XCTAssertTrue(slot.disappears())
    }

    func testTestFlightFeedbackStaysLockedInBothToolbarEditors() {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO",
                   "-xenon.pill.buttons": "handle,tabs", "-xenon.pill.overflow": "feedback"])
        let items = app.descendants(matching: .any)
        XCTAssertTrue(app.buttons["Send Feedback"].appears())
        let handle = items["Toolbar handle"].firstMatch
        handle.waitForRest()
        handle.press(forDuration: toolbarHold)
        let settings = app.buttons["Toolbar Settings"]
        XCTAssertTrue(settings.appears())
        settings.waitForRest()
        attachScreenshot(named: "TestFlight toolbar editor")
        let slot = items["toolbar.slot.feedback"].firstMatch
        XCTAssertTrue(slot.exists, "Editing must keep the reserved Send Feedback slot")
        XCTAssertEqual(slot.label, "Send Feedback")
        XCTAssertFalse(slot.isEnabled)
        let explanation = app.staticTexts["You can’t remove Send Feedback from the toolbar in TestFlight builds."]
        let close = app.buttons["Close help"]
        let center = CGVector(dx: 0.5, dy: 0.5)
        slot.coordinate(withNormalizedOffset: center).tap()
        XCTAssertTrue(explanation.appears(), "Tapping the locked shortcut should explain why it stays")
        XCTAssertTrue(close.appears(), "Show inline help next to the shortcut instead of a modal alert")
        close.waitForRest()
        attachScreenshot(named: "Why Send Feedback stays")
        close.tap()
        XCTAssertTrue(explanation.disappears())
        XCTAssertTrue(slot.appears())
        let tabs = items["toolbar.slot.tabs"].firstMatch
        let destination = tabs.frame
        let moveUp = slot.frame.midY > destination.midY
        slot.coordinate(withNormalizedOffset: center).press(forDuration: 0.3, thenDragTo: tabs.coordinate(withNormalizedOffset: center))
        XCTAssertTrue(settles { destination.contains(CGPoint(x: destination.midX, y: slot.frame.midY)) },
                      "Send Feedback must move past Tabs without leaving the toolbar")
        slot.waitForRest()
        attachScreenshot(named: "Reordered TestFlight shortcut")
        settings.tap()
        let buttons = app.buttons["Toolbar Buttons"]
        XCTAssertTrue(buttons.appears())
        let preview = items["Toolbar preview"].firstMatch
        let firstPair = moveUp ? "Handle, Send Feedback" : "Handle, Show Tabs"
        XCTAssertTrue((preview.value as? String)?.contains(firstPair) == true, "Settings must show the new toolbar order")
        buttons.tap()
        XCTAssertTrue(app.navigationBars["Toolbar Buttons"].appears())
        attachScreenshot(named: "TestFlight toolbar settings")
        // The live toolbar behind the sheet still has its enabled Send Feedback button.
        let feedback = app.collectionViews.buttons["Send Feedback"].firstMatch
        XCTAssertTrue(feedback.appears(), "Settings must list Send Feedback among the included buttons")
        XCTAssertFalse(feedback.isEnabled, feedback.debugDescription)
        feedback.coordinate(withNormalizedOffset: center).tap()
        XCTAssertTrue(explanation.appears(), "The locked Settings row should give the same explanation")
        XCTAssertTrue(close.appears())
        close.waitForRest()
        attachScreenshot(named: "Why Send Feedback stays in Settings")
        feedback.coordinate(withNormalizedOffset: center).tap()
        XCTAssertTrue(explanation.disappears())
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
        let toolbars = app.navigationBars["Toolbars"]
        XCTAssertTrue(toolbars.appears())
        let preview = items["Toolbar preview"].firstMatch
        XCTAssertTrue((preview.value as? String)?.contains("Search, Handle") == true)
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
        let feedback = app.buttons["Send Feedback"]
        XCTAssertTrue(feedback.appears())
        XCTAssertFalse(dismiss.exists)
        feedback.tap()
        XCTAssertTrue(app.buttons["This Page"].appears())
        app.buttons["Xenon in General"].tap()
        XCTAssertTrue(app.navigationBars["Send Feedback"].appears())
        XCTAssertTrue(app.staticTexts["Area"].appears())
    }

    func testExistingTesterSeesTheTipOverTheRestoredWebsite() throws {
        let url = try readingFixture()
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "NO",
                   "-xenon.pill.bottom": "NO", "-xenon.pill.buttons": "tabs,search"])
        // The update that brings the tip reopens the website the tester left in front.
        launchOntoRestoredPage(url, title: "Reading fixture")
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Long article"].appears(),
                      "The restored website did not draw after its response")
        XCTAssertTrue(app.buttons["Dismiss feedback tip"].appears(), "The feedback tip did not appear over the restored website")
    }

    private func reportCurrentPage() {
        let feedback = app.buttons["Send Feedback"]
        XCTAssertTrue(feedback.appears())
        feedback.tap()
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
        XCUIDevice.shared.orientation = .portrait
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

    func testStartPageCanBeReportedFromTheSideToolbar() {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        // A launch with no saved tabs opens on the start page.
        reportCurrentPage()
        XCTAssertTrue(app.staticTexts["Start Page"].appears())
    }

    func testWholePageReportOfAPanelPageSaysOnlyTheVisibleAreaWasCaptured() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        try launchOntoPanelPage(fixed: true)
        reportCurrentPage()
        let capture = app.buttons["Attach Current Page Screenshot"]
        XCTAssertTrue(capture.appears())
        capture.waitForRest()
        capture.tap()
        let whole = app.buttons["Whole Page"].firstMatch
        XCTAssertTrue(whole.appears())
        whole.tap()
        let note = app.staticTexts["This page scrolls inside a panel, so only the visible area was captured."]
        XCTAssertTrue(app.staticTexts["Screenshots 1/3"].appears(), "The visible area must still reach the draft")
        guard note.appears() else { return XCTFail("The report never said the image stops at the visible area") }
        let remove = app.buttons["Remove screenshot"].firstMatch
        remove.waitForRest()
        attachScreenshot(named: "Visible area attached")
        remove.tap()
        XCTAssertTrue(note.disappears(), "The note must leave with its screenshot")
    }

    func testPageReportAttachesAndRemovesTheCurrentScreenshot() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        // The tab preview can be white before a page paints its content.
        let local = try LocalPageFixture { _ in
            let html = """
                <meta name="viewport" content="width=device-width">
                <body style="background:white;margin:0"><button style="position:fixed;top:25%;left:35%"
                onclick="document.body.style.background='lime'">Paint page</button>
                <div style="height:100vh"></div><div style="height:200vh;background:blue"></div>
                """
            return ("text/html", Data(html.utf8))
        }
        origin = local
        launchOntoRestoredPage(try local.url("/"), title: "Page capture")
        func showsGreen() -> Bool {
            guard let pixel = displayedColor(in: { image in
                CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)
            }) else { return false }
            return pixel.green > 180 && pixel.red < 100 && pixel.blue < 100
        }
        app.webViews.firstMatch.buttons["Paint page"].tap()
        guard settles({ showsGreen() }) else { return XCTFail("The website never painted its green content") }
        reportCurrentPage()
        let capture = app.buttons["Attach Current Page Screenshot"]
        XCTAssertTrue(capture.appears())
        capture.waitForRest()
        capture.tap()
        let current = app.buttons["Current View"].firstMatch
        let whole = app.buttons["Whole Page"].firstMatch
        XCTAssertTrue(current.appears(), "The camera must ask what to attach before capturing")
        XCTAssertTrue(whole.exists)
        XCTAssertTrue(app.staticTexts["Screenshots 0/3"].exists)
        current.tap()
        XCTAssertTrue(app.staticTexts["Screenshots 1/3"].appears(), "The page never reached the draft")
        let thumbnail = app.buttons["View screenshot"].firstMatch
        openScreenshot(thumbnail)
        XCTAssertTrue(settles { showsGreen() }, "The attachment must show the current green page, not a white tab preview")
        closeScreenshot()
        let remove = app.buttons["Remove screenshot"].firstMatch
        remove.waitForRest()
        remove.tap()
        XCTAssertTrue(app.staticTexts["Screenshots 0/3"].appears())
        XCTAssertTrue(capture.appears(), "The report should allow another capture after removal")
        capture.tap()
        XCTAssertTrue(whole.appears())
        whole.tap()
        XCTAssertTrue(thumbnail.appears(), "Whole Page must attach the image to the draft")
        openScreenshot(thumbnail)
        XCTAssertTrue(settles {
            guard let center = displayedColor(in: { image in
                CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)
            }) else { return false }
            return center.blue > 180 && center.red < 100 && center.green < 100
        }, "The full screenshot must include the blue content below the visible page")
    }

    func testFeedbackMarkupSavesTheSelectedAreaInTheAttachment() throws {
        XCUIDevice.shared.orientation = .portrait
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

    func testFeedbackMarkupKeepsItsPensOnBothDuoDisplays() throws {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        _ = try launchOntoReadingFixture()
        try requireDuoCover()
        reportCurrentPage()
        app.buttons["Attach Current Page Screenshot"].tap()
        app.buttons["Current View"].firstMatch.tap()
        openScreenshot(app.buttons["View screenshot"].firstMatch)
        screenshotMarkup.tap()
        let palette = app.otherElements["Drawing-Palette"]
        XCTAssertTrue(palette.appears())
        let done = app.buttons["Done"].firstMatch, undo = app.buttons["Undo"].firstMatch
        XCTAssertTrue(undo.appears())
        for button in [done, undo, screenshotMarkup] {
            XCTAssertGreaterThan(button.frame.minX, windowFrame.width * 0.8, "\(button.label) belongs in the side rail")
        }
        attachScreenshot(named: "Marking up on a Duo")
        let colors = app.buttons["Color picker"].firstMatch
        // The cover opens with the pens folded into one.
        if !colors.isHittable { palette.tap() }
        XCTAssertTrue(settles { colors.isHittable })
        colors.waitForRest()
        // The wheel misses a tap as short as XCTest's.
        colors.press(forDuration: 0.1)
        let close = app.buttons["close"].firstMatch
        XCTAssertTrue(close.appears(), "The color wheel must open the color picker")
        close.waitForRest()
        attachScreenshot(named: "Color picker over the Duo rail")
        XCTAssertFalse(done.isHittable, "The color picker must cover the rail's buttons")
        close.tap()
        XCTAssertTrue(close.disappears())
        XCTAssertTrue(settles { done.isHittable })
        func draw() {
            openedScreenshot.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
                .press(forDuration: 0.1, thenDragTo: openedScreenshot.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)))
        }
        draw()
        XCTAssertTrue(settles { undo.isEnabled })
        let hinge = try XCTUnwrap(simulatorHinge())
        for (display, angle) in [("inner", CGFloat.pi), ("cover", .zero)] {
            hinge.setValue(angle, forKey: "angle")
            app.windows.firstMatch.waitForFrame { ($0.width > 500) == (display == "inner") }
            XCTAssertTrue(settles { undo.exists && undo.isEnabled }, "The drawing must stay on the \(display) display")
            XCTAssertTrue(palette.appears(), "The pens must stay out on the \(display) display")
            attachScreenshot(named: "Marking up on the \(display) display")
        }
        undo.tap()
        XCTAssertTrue(settles { !undo.isEnabled })
        draw()
        XCTAssertTrue(settles { undo.isEnabled }, "The pen must still draw")
    }

    func testPrivateLockClosesAnOpenFeedbackScreenshot() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO",
                   "-xenon.private.lock": "YES"])
        _ = try openReadingFixture()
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

    func testPastedImagesAttachToTheReportUpToTheLimit() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        reportCurrentPage()
        addTeardownBlock { @MainActor in UIPasteboard.general.items = [] }
        let copied = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 60)).image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 60, height: 60))
        }
        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        message.tap()
        XCTAssertTrue(app.keyboards.keys.firstMatch.appears())
        func paste() { self.paste(into: message) }
        UIPasteboard.general.string = "Pasted words"
        paste()
        XCTAssertTrue(settles { message.value as? String == "Pasted words" }, "Copied text must still paste into the message")
        XCTAssertTrue(app.staticTexts["Screenshots 0/3"].exists)

        UIPasteboard.general.images = [copied]
        paste()
        XCTAssertTrue(app.staticTexts["Screenshots 1/3"].appears(), "The copied image never reached the report")
        XCTAssertTrue(app.buttons["View screenshot"].firstMatch.appears())
        XCTAssertEqual(message.value as? String, "Pasted words", "Pasting an image must leave the message alone")

        UIPasteboard.general.images = [copied, copied, copied]
        paste()
        XCTAssertTrue(app.staticTexts["Screenshots 3/3"].appears(), "The remaining places must fill from the clipboard")
        XCTAssertTrue(app.staticTexts["Attach up to 3 images."].appears(), "The report must say why an image was left out")
    }

    func testPrivatePageCanResumeAnOlderReportWithoutAddingTheCurrentAddress() throws {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        seedLibrary("-xenon.feedback.privateRecovery.v1", Data("""
            {"draft":{"requestId":"\(UUID())","mode":"pageProblem","kind":"bug","title":"","notes":"Saved page issue",
            "includeDiagnostics":false,"pageContext":{"isPrivate":true},"siteSharing":"omit","images":[],"problems":[],"areas":[]},
            "refused":false}
            """.utf8))
        _ = try openReadingFixture()
        reportCurrentPage()
        let resume = app.buttons["Resume Saved Private Report"]
        XCTAssertTrue(resume.appears())
        resume.tap()
        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        waitForAddress(message, toEqual: "Saved page issue")
        XCTAssertFalse(app.switches["Include Page URL"].exists)
    }

    func testPrivatePageReportOffersTheAddressAndCanOmitIt() throws {
        configure(["-xenon.testFlight": "YES", "-xenon.feedback.tipSeen": "YES", "-xenon.pill.bottom": "NO"])
        _ = try openReadingFixture()
        reportCurrentPage()
        let share = app.switches["Include Page URL"].firstMatch
        XCTAssertTrue(share.appears())
        XCTAssertEqual(share.value as? String, "1")
        let preview = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "http://127.0.0.1")).firstMatch
        XCTAssertTrue(preview.appears())
        share.flipSwitch()
        XCTAssertTrue(preview.disappears(within: controlTimeout))
    }

    func testASitesBottomTabBarStandsAboveTheAddressAndTakesTaps() throws {
        // The pill stands as low on its edge as it goes, where it is nearest the site's tab bar.
        let page = try openTabBarFixture(["-xenon.pill.bottom": "NO", "-xenon.pill.onRight": "NO", "-xenon.pill.fraction": "1"])
        let address = app.textFields.firstMatch
        let deals = page.buttons["Deals"]
        XCTAssertTrue(deals.frame.minX < address.frame.midX && address.frame.midX < deals.frame.maxX,
                      "The fixture's middle tab must share the address's column")
        XCTAssertTrue(settles { deals.frame.maxY <= address.frame.minY }, "The site's tab bar lies under the address")
        assertTheSitesTabsTakeTaps(in: page)
        // Where WebKit takes obscured insets the page keeps the window's height while its bar stands clear.
        // Earlier systems end the page above the controls instead.
        if #available(iOS 26, *) { assertVHMatchesWindow(in: page, zoom: 100) }
    }

    func testASitesBottomTabBarStandsAboveAButtonBarAlongTheBottomEdge() throws {
        // The address stands a row above the button bar, and the site's tab bar above both.
        let page = try openTabBarFixture(["-xenon.pill.bottom": "YES", "-xenon.address.beside": "NO"])
        let address = app.textFields.firstMatch, buttons = app.buttons["Tabs"].firstMatch
        let deals = page.buttons["Deals"]
        XCTAssertLessThan(address.frame.maxY, buttons.frame.minY, "The fixture must stack the address on the button bar")
        XCTAssertTrue(settles { deals.frame.maxY <= min(address.frame.minY, buttons.frame.minY) },
                      "The site's tab bar lies under the address or the button bar")
        assertTheSitesTabsTakeTaps(in: page)
    }

    func testASitesBottomTabBarTakesTheBottomEdgeWhileTheControlsAreMovedAside() throws {
        let page = try openTabBarFixture(["-xenon.pill.bottom": "NO", "-xenon.pill.onRight": "YES",
                                          "-xenon.pill.fraction": "1", "-xenon.toolbars.smartButtons": "NO"])
        let address = app.textFields.firstMatch, deals = page.buttons["Deals"]
        func lifted() -> Bool { deals.frame.maxY <= address.frame.minY }
        XCTAssertTrue(settles(lifted), "The fixture must start with the site's tab bar held above the address")
        openPageMenu()
        chooseMenuItem("Move Aside")
        // With the address at the top, nothing of Xenon's is left for the site's bar to stand clear of.
        XCTAssertTrue(settles { address.frame.midY < page.frame.midY && abs(deals.frame.maxY - page.frame.maxY) < 1 },
                      "The site's tab bar stays lifted at \(deals.frame) with the address at \(address.frame)")
        assertTheSitesTabsTakeTaps(in: page)
        XCTAssertFalse(app.buttons["Put Back"].exists)
        openPageMenu()
        chooseMenuItem("Put Back")
        XCTAssertTrue(settles(lifted), "Putting the controls back should lift the site’s tab bar again")
    }

    // BrowserLayoutTests covers both ends of each edge. Exercise real page taps at rest and after Move Aside.
    func testHiddenToolbarsLeaveAnEdgeNubClearOfASitesBarsAtRest() throws {
        try assertHiddenToolbarsLeaveAnEdgeNub(["-xenon.pill.onRight": "NO", "-xenon.pill.fraction": "1"])
    }

    func testHiddenToolbarsLeaveAnEdgeNubClearOfASitesBarsWithTheControlsMovedAside() throws {
        // Move Aside crosses from the left to the right edge.
        try assertHiddenToolbarsLeaveAnEdgeNub(["-xenon.pill.onRight": "NO", "-xenon.pill.fraction": "0"], aside: true)
    }

    func testHiddenToolbarsLeaveTheHostPillAboveASitesTabBar() throws {
        // The launch argument fixes the style. testHighlightEditPersistsInToolbarSettings owns choosing it.
        configure(["-xenon.address.open": "Bottom", "-xenon.address.folded": "Bottom",
                   "-xenon.toolbars.hidden": "Address Pill"])
        let page = try openTabBarFixture(["-xenon.pill.bottom": "NO"])
        let pill = try hideToolbarsWithTheHandle { $0.width > 62 && abs($0.height - 44) <= 1 }
        XCTAssertEqual(pill.value as? String, "127.0.0.1")
        XCTAssertTrue(pill.label.contains("Private Browsing"))
        page.buttons["Deals"].waitForFrame { $0.maxY <= pill.frame.minY }
        assertTheSitesTabsTakeTaps(in: page)
        pill.tap()
        XCTAssertTrue(app.buttons["Tabs"].firstMatch.appears(), "A tap on the pill brings no toolbars back")
    }

    func testHiddenToolbarsLeaveTheHostPillAboveASitesHeader() throws {
        // Upright, a phone keeps its status band, and the pill stands below a header of this height.
        if UIDevice.current.userInterfaceIdiom == .phone { XCUIDevice.shared.orientation = .landscapeLeft }
        configure(["-xenon.address.open": "Top", "-xenon.address.folded": "Top",
                   "-xenon.toolbars.hidden": "Address Pill"])
        let page = try openTabBarFixture(["-xenon.pill.bottom": "NO"])
        let pill = try hideToolbarsWithTheHandle { $0.width > 62 && abs($0.height - 44) <= 1 }
        let menu = page.buttons["Menu"]
        menu.waitForFrame { $0.minY >= pill.frame.maxY }
        menu.tap()
        XCTAssertTrue(page.staticTexts["Chose Menu"].appears(), "The button in the site's header takes no tap")
        pill.tap()
        XCTAssertTrue(app.buttons["Tabs"].firstMatch.appears(), "A tap on the pill brings no toolbars back")
    }

    func testHiddenToolbarsLeaveAnEdgeTabSizedInSettings() throws {
        // The page menu can clip its Settings row on a landscape phone.
        if UIDevice.current.userInterfaceIdiom == .phone { XCUIDevice.shared.orientation = .portrait }
        // The shared launch arguments fix the Edge Tab style. Saved sizes stay writable, where a launch argument would
        // override the edit. The edge tab's size does not depend on a page, so the launch's start page is enough.
        configure(["-xenon.address.open": "Bottom", "-xenon.address.folded": "Bottom", "-xenon.pill.bottom": "NO"],
                  usingSavedValuesFor: ["-xenon.toolbars.width", "-xenon.toolbars.height"])
        openSettings()
        openSettingsPage("Toolbars")
        // A clipped track can report hittable. Expose both thumbs and drag each past its last step.
        revealSettingsControl(app.sliders["Edge Tab Height"])
        func points(_ slider: XCUIElement) -> CGFloat? {
            (slider.value as? String)?.split(separator: " ").first.flatMap { Double($0) }.map { CGFloat($0) }
        }
        var chosen: [CGFloat] = []
        for (name, maximum) in [("Edge Tab Width", 40), ("Edge Tab Height", 120)] as [(String, CGFloat)] {
            let slider = app.sliders[name]
            let before = try XCTUnwrap(points(slider), "\(name) has no value")
            let start = slider.coordinate(withNormalizedOffset: CGVector(dx: slider.normalizedSliderPosition, dy: 0.5))
            let end = slider.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: 16, dy: 0))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.2)
            // The thumb trails the finger, and a loaded app keeps the value where the thumb was at the lift: 36 of
            // 40 and 112 of 120 points on hosted iPads, and locally with the app at background priority. Hold
            // Settings to what it shows instead of to the track's end.
            let after = try XCTUnwrap(points(slider), "\(name) has no value")
            XCTAssertTrue(after > before || before == maximum, "Dragging \(name) left it at \(after) points")
            chosen.append(after)
        }
        app.navigationBars["Toolbars"].buttons.firstMatch.tap()
        app.buttons["Done"].tap()
        // BrowserLayout.recallTarget: the edge tab's touch target around the chosen size.
        let target = CGSize(width: max(44, chosen[0] + 22), height: max(60, chosen[1] + 8))
        _ = try hideToolbarsWithTheHandle {
            abs($0.width - target.width) <= 1 && abs($0.height - target.height) <= 1
        }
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
        configure(layout)
        return try openReadingFixture(path: "tabbar")
    }

    private func assertTheSitesTabsTakeTaps(in page: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // The bar can clear Xenon's controls while it still slides.
        page.buttons["Deals"].waitForRest(file: file, line: line)
        for name in ["Shop", "Deals", "Account"] {
            page.buttons[name].tap()
            XCTAssertTrue(page.staticTexts["Chose " + name].appears(),
                          "The site's \(name) tab takes no tap", file: file, line: line)
        }
    }

    /// Hidden with the buttons where `layout` rests them, or moved `aside` from there, the toolbars leave the
    /// site's bars alone: the tab bar takes the bottom edge, and the nub stands between the site's rows on the
    /// edge the buttons stood on, where a tap on it brings the toolbars back to a page that cannot scroll.
    private func assertHiddenToolbarsLeaveAnEdgeNub(_ layout: [String: String], aside: Bool = false,
                                                    file: StaticString = #filePath, line: UInt = #line) throws {
        configure(["-xenon.pill.bottom": "NO"])
        let page = try openTabBarFixture(layout)
        let handle = app.descendants(matching: .any)["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears(), file: file, line: line)
        if aside {
            let rested = handle.frame
            openPageMenu()
            chooseMenuItem("Move Aside")
            XCTAssertTrue(settles { handle.exists && handle.frame != rested }, "The buttons stay where they rested",
                          file: file, line: line)
            handle.waitForRest(file: file, line: line)
        }
        let onRight = handle.frame.midX > app.frame.midX
        let nub = try hideToolbarsWithTheHandle()
        let deals = page.buttons["Deals"], header = page.staticTexts["Site bar"]
        XCTAssertTrue(settles { abs(deals.frame.maxY - page.frame.maxY) < 1 },
                      "The site's tab bar stays lifted with no toolbar under it", file: file, line: line)
        XCTAssertTrue(nub.frame.minY >= header.frame.maxY && nub.frame.maxY <= deals.frame.minY,
                      "The nub \(nub.frame) covers the site's header or tab bar", file: file, line: line)
        XCTAssertTrue(onRight ? nub.frame.maxX > app.frame.maxX - 6 : nub.frame.minX < app.frame.minX + 6,
                      "The nub \(nub.frame) left the edge the buttons stood on", file: file, line: line)
        assertTheSitesTabsTakeTaps(in: page, file: file, line: line)
        tapRecallNub(nub, in: page)
        XCTAssertTrue(app.buttons["Tabs"].firstMatch.appears(),
                      "A tap on the nub brings no toolbars back", file: file, line: line)
        XCTAssertTrue(app.textFields.firstMatch.isHittable, file: file, line: line)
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
