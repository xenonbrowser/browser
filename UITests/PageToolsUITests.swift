import XCTest

final class PageToolsUITests: BrowserUITests {
    func testReaderChoosesAnInstalledFont() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": "reader",
                   "-xenon.pill.buttons": "tabs,handle,share"], usingSavedValuesFor: ["-xenon.reader.font"])
        _ = try launchOntoReadingFixture(path: "reader-auto")
        openPageMenu()
        chooseMenuItem("Show Reader")
        let appearance = app.buttons["Reader Appearance"]
        XCTAssertTrue(appearance.appears(), "Reader did not open")
        appearance.waitForRest()
        appearance.tap()
        XCTAssertTrue(app.buttons["Sepia"].appears(), "Reader Appearance did not open")
        let fonts = app.buttons["Installed Fonts"]
        XCTAssertTrue(fonts.appears(), "Reader must offer fonts beyond its five presets")
        let family = app.staticTexts["American Typewriter"].firstMatch
        XCTAssertTrue(SystemView.fontPicker.shows(family) { fonts.tap() }, "The font picker did not show installed families")
        family.waitForRest()
        let picker = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picker.name = "Installed fonts"
        picker.lifetime = .keepAlways
        add(picker)
        family.tap()
        XCTAssertTrue(settles { fonts.exists && fonts.value as? String == "American Typewriter" },
                      "Reader Appearance did not adopt the selected family")
        let selected = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        selected.name = "Reader with American Typewriter"
        selected.lifetime = .keepAlways
        add(selected)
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
        let tools = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        tools.name = "More Page Tools"
        tools.lifetime = .keepAlways
        add(tools)
        chooseMenuItem("Full Page Screenshot")
        let sheet = app.otherElements["ShareSheet.RemoteContainerView"].firstMatch
        XCTAssertTrue(sheet.appears(), "Full Page Screenshot must open the system share sheet")
        sheet.waitForRest()
        let share = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        share.name = "Share full page"
        share.lifetime = .keepAlways
        add(share)
    }

    func testScreenshotOfAPanelPageExplainsTheVisibleAreaBeforeSharing() throws {
        try launchOntoPanelPage(fixed: true)
        openPageToolsAtScreenshot()
        chooseMenuItem("Full Page Screenshot")
        let notice = app.alerts["Only the visible area was captured"]
        guard notice.appears() else { return XCTFail("The page scrolls in a panel, but nothing said the image stops there") }
        notice.waitForRest()
        let explained = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        explained.name = "Visible area only"
        explained.lifetime = .keepAlways
        add(explained)
        notice.buttons["Share"].tap()
        XCTAssertTrue(app.otherElements["ShareSheet.RemoteContainerView"].firstMatch.appears(),
                      "Share must still offer the visible area")
    }

    func testScreenshotOfAPanelPageSharesItAndKeepsThePlaceInThePanel() throws {
        try launchOntoPanelPage()
        let page = app.webViews.firstMatch
        page.swipeUp(velocity: .slow)
        let message = page.staticTexts["Message 12"]
        XCTAssertTrue(message.appears())
        message.waitForRest()
        let place = message.frame
        XCTAssertFalse(page.staticTexts["Message 1"].isHittable, "The panel did not scroll")
        openPageToolsAtScreenshot()
        chooseMenuItem("Full Page Screenshot")
        let sheet = app.otherElements["ShareSheet.RemoteContainerView"].firstMatch
        guard sheet.appears() else { return XCTFail("A panel that opens up must go straight to the share sheet") }
        sheet.waitForRest()
        let share = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        share.name = "Share full panel"
        share.lifetime = .keepAlways
        add(share)
        XCTAssertEqual(message.frame.minY, place.minY, accuracy: 1, "The page must keep its place in the panel")
    }

    func testToolbarScreenshotWaitsForAPageAndOpensTheShareSheet() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": "",
                   "-xenon.pill.buttons": "tabs,newPrivateTab,fullPageScreenshot,printPage,exportPDF,markup,listen"])
        let names = ["Full Page Screenshot", "Print", "Export PDF", "Markup", "Listen to Page"]
        for name in names {
            let button = app.buttons[name].firstMatch
            guard button.appears() else { return XCTFail("The side toolbar must offer \(name)") }
            XCTAssertFalse(button.isEnabled, "\(name) has no page to act on over the start page")
        }
        _ = try openReadingFixture(path: "reader-scroll")
        let screenshot = app.buttons["Full Page Screenshot"].firstMatch
        XCTAssertTrue(screenshot.wait(for: \.isEnabled, toEqual: true, timeout: uiTimeout))
        for name in names { XCTAssertTrue(app.buttons[name].firstMatch.isEnabled, "\(name) must act on the open page") }
        screenshot.tap()
        XCTAssertTrue(app.otherElements["ShareSheet.RemoteContainerView"].firstMatch.appears(),
                      "The toolbar's Full Page Screenshot must open the system share sheet")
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

    func testToolbarListenGivesItsPlaceToPauseUntilStopped() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.listen.voiceTipConsidered": "YES",
                   "-xenon.pill.overflow": "", "-xenon.pill.buttons": "tabs,handle,listen,share"])
        _ = try launchOntoReadingFixture(path: "reader-auto")
        let listen = app.buttons["Listen to Page"].firstMatch
        guard listen.appears() else { return XCTFail("The side toolbar must offer Listen to Page") }
        listen.waitForRest()
        let place = listen.frame
        listen.tap()
        let pause = app.buttons["Pause Listening"]
        XCTAssertTrue(pause.appears(), "The toolbar button must start reading the page")
        XCTAssertFalse(listen.exists, "Listen and Pause must not show together")
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "Listening from the toolbar"
        image.lifetime = .keepAlways
        add(image)
        app.buttons["Stop Listening"].tap()
        XCTAssertTrue(listen.appears(), "Stop must bring the button back")
        listen.waitForFrame { $0.matches(place) }
        XCTAssertFalse(pause.exists)
    }

    func testListenKeptInMorePausesWhenThePauseButtonIsOff() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.listen.voiceTipConsidered": "YES",
                   "-xenon.toolbars.hiddenContextualButtons": "pauseResume",
                   "-xenon.pill.overflow": "listen", "-xenon.pill.buttons": "tabs,handle,share"])
        _ = try launchOntoReadingFixture(path: "reader-auto")
        let more = app.buttons["More Toolbar Buttons"]
        guard more.appears() else { return XCTFail("Listen to Page kept in More needs its menu") }
        more.tap()
        chooseMenuItem("Listen to Page")
        XCTAssertTrue(app.buttons["Stop Listening"].appears(), "More must start reading the page")
        more.tap()
        chooseMenuItem("Pause Listening")
        more.tap()
        // A second reading would offer Pause again.
        chooseMenuItem("Resume Listening")
        more.tap()
        XCTAssertTrue(app.collectionViews.buttons["Pause Listening"].firstMatch.appears())
    }

    func testReaderAndListeningShareTheSideToolbar() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.buttons": "tabs,handle,share",
                   "-xenon.pill.overflow": "reader", "-xenon.listen.voiceTipConsidered": "YES"])
        _ = try openReadingFixture(path: "reader-auto")
        openPageMenu()
        chooseMenuItem("Show Reader")
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["3 min read"].appears())
        let appearance = app.buttons["Reader Appearance"]
        XCTAssertTrue(appearance.appears(), "Reader should put its appearance button on the side toolbar")
        XCTAssertTrue(app.buttons["Hide Reader"].isHittable)
        openPageMenu()
        chooseMenuItem("More Page Tools", "Listen to Page")
        let stop = app.buttons["Stop Listening"]
        XCTAssertTrue(stop.appears())
        XCTAssertTrue(app.buttons["Pause Listening"].isHittable)
        XCTAssertTrue(appearance.isHittable)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "Reading and listening"
        image.lifetime = .keepAlways
        add(image)
        stop.tap()
        appearance.waitForRest()
        appearance.tap()
        XCTAssertTrue(app.buttons["Sepia"].appears(), "The toolbar should open Reader Appearance")
        XCTAssertTrue(app.buttons["Increase text size"].isHittable)
        let popup = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        popup.name = "Reader toolbar popup"
        popup.lifetime = .keepAlways
        add(popup)
    }

    func testDisablingContextualButtonsLeavesListeningInThePageMenu() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.listen.voiceTipConsidered": "YES",
                   "-xenon.toolbars.smartButtons": "NO", "-xenon.pill.overflow": "settings",
                   "-xenon.pill.buttons": "tabs,handle,share"])
        // The toolbar above is under test and listening has no private path, so the page is restored at launch.
        _ = try launchOntoReadingFixture(path: "reader-auto")
        openPageMenu()
        chooseMenuItem("More Page Tools", "Listen to Page")
        openPageMenu()
        chooseMenuItem("More Page Tools")
        XCTAssertTrue(app.collectionViews.buttons["Stop Listening"].firstMatch.appears())
        chooseMenuItem("Pause Listening")
        let more = app.buttons["More Toolbar Buttons"]
        XCTAssertTrue(more.appears())
        XCTAssertFalse(app.buttons["Resume Listening"].exists, "The side toolbar must respect the contextual setting")
        more.tap()
        XCTAssertTrue(app.collectionViews.buttons["Settings"].firstMatch.appears())
        XCTAssertFalse(app.collectionViews.buttons["Stop Listening"].firstMatch.exists)
    }

    func testListeningMakesRoomOnTheSideToolbar() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.listen.voiceTipConsidered": "YES",
                   "-xenon.pill.overflow": "",
                   "-xenon.pill.buttons": "tabs,handle,share,reload,bookmarks,newTab,find,newPrivateTab,history"])
        _ = try openReadingFixture(path: "reader-auto")
        let history = app.buttons["History"].firstMatch
        XCTAssertTrue(history.appears())
        openPageMenu()
        chooseMenuItem("More Page Tools", "Listen to Page")
        let pause = app.buttons["Pause Listening"]
        XCTAssertTrue(pause.appears(), "Listening should add transport controls to the side toolbar")
        XCTAssertFalse(history.exists)
        pause.tap()
        let resume = app.buttons["Resume Listening"]
        XCTAssertTrue(resume.appears())
        app.buttons["More Toolbar Buttons"].tap()
        chooseMenuItem("History")
        XCTAssertTrue(app.staticTexts["No history"].appears())
        app.buttons["Close"].tap()
        XCTAssertTrue(resume.wait(for: \.isHittable, toEqual: true, timeout: uiTimeout))
        resume.tap()
        XCTAssertTrue(pause.appears())
        app.buttons["Stop Listening"].tap()
        XCTAssertTrue(history.appears())
        XCTAssertFalse(app.buttons["More Toolbar Buttons"].exists)
    }

    func testListenRetryClearsTheUnavailableNoticeOnTheSamePage() throws {
        configure(["-xenon.pill.bottom": "NO", "-xenon.listen.voiceTipConsidered": "YES",
                   "-xenon.notifications.reader.seconds": "-1"])
        let local = try LocalPageFixture { _ in
            ("text/html", Data("""
                <meta name="viewport" content="width=device-width">
                <main style="padding:120px 24px">
                <button onclick="this.replaceWith(document.querySelector('template').content)">Show article</button>
                <template><article><h1>The river walk</h1>
                <p>The path follows the river from the bridge, past the old mill, and into the hills.
                Follow the trail along the bank until you reach the stone steps beside the waterfall.</p></article></template>
                </main>
                """.utf8))
        }
        origin = local
        launchOntoRestoredPage(try local.url(), title: "The river walk")
        let reveal = app.webViews.buttons["Show article"]
        XCTAssertTrue(reveal.appears())
        openPageMenu()
        chooseMenuItem("More Page Tools", "Listen to Page")
        let notice = app.buttons["Dismiss Reader notice"]
        XCTAssertTrue(notice.appears())
        reveal.tap()
        XCTAssertTrue(app.webViews.staticTexts["The river walk"].appears())
        XCTAssertTrue(notice.exists)
        openPageMenu()
        chooseMenuItem("More Page Tools", "Listen to Page")
        XCTAssertTrue(app.buttons["Stop Listening"].appears())
        let retry = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        retry.name = "Listen after showing the article"
        retry.lifetime = .keepAlways
        add(retry)
        XCTAssertFalse(notice.exists, "The previous failure must disappear when listening starts")
        app.buttons["Stop Listening"].tap()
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
        page.swipeUp()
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

    func testWebsiteReaderOpensArticlesOnTheNextVisit() throws {
        _ = try launchOntoReadingFixture()
        let url = try XCTUnwrap(origin).url()
        openPageMenu()
        chooseMenuItem("More Page Tools", "Website Settings")
        expandSheet()
        let automatic = app.switches["Use Reader Automatically"]
        guard automatic.appears() else { return XCTFail("Website Settings needs the automatic Reader switch") }
        automatic.flipSwitch()
        app.buttons["Close"].tap()

        openTab(named: "New Tab")
        openAddress(url.absoluteString + "reader-auto")
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["3 min read"].appears())
    }

    func testLeavingReaderRestoresTheOriginalPageScrollPosition() throws {
        configure(["-xenon.pill.bottom": "NO"])
        let page = try openReadingFixture(path: "reader-scroll")
        let prefix = "Scroll position "
        let position = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        let savedPosition = page.staticTexts[prefix + String(Self.fixtureScroll)]
        XCTAssertTrue(savedPosition.appears(), "The live fixture must reach its starting scroll position")

        openPageMenu()
        app.buttons["Show Reader"].tap()
        XCTAssertTrue(position.disappears())
        let hide = app.buttons["Hide Reader"]
        XCTAssertTrue(hide.appears(), "Reader should offer Hide Reader directly on the toolbar")
        hide.tap()
        XCTAssertTrue(hide.disappears())
        XCTAssertFalse(app.buttons["Reader Appearance"].exists)

        XCTAssertTrue(savedPosition.appears(),
                      "Reader must restore the original page’s scroll position")
    }

    func testTranslationFailureLeavesThePageAndFormAvailable() throws {
        let url = try readingFixture(onlyAForm: true)
        openPrivateTab()
        openAddress(url.absoluteString)
        let page = app.webViews.firstMatch
        let note = page.textFields["Fixture note"]
        XCTAssertTrue(note.appears())
        XCTAssertEqual(note.value as? String, "Keep this note")
        openPageMenu()
        let translate = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Translate to ")).firstMatch
        translate.tap()

        XCTAssertTrue(app.staticTexts["Couldn’t translate page"].appears())
        XCTAssertTrue(app.buttons["Retry Translation"].exists)
        XCTAssertTrue(note.isHittable)
        XCTAssertEqual(note.value as? String, "Keep this note")
    }

    func testShowOriginalRestoresATranslatedPageFromTheSideToolbar() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": "",
                   "-xenon.pill.buttons": "tabs,handle,translate,share", "-xenon.translation.simulated": "YES"])
        let page = try launchOntoReadingFixture(path: "reader-auto")
        let translate = app.buttons["Translate"]
        XCTAssertTrue(translate.appears())
        translate.tap()
        let dismiss = app.buttons["Dismiss Translation notice"]
        XCTAssertTrue(dismiss.appears(within: pageStartTimeout), "The page was never translated")
        XCTAssertTrue(page.staticTexts["Traduit : Long article"].exists, "The fixture still shows its original words")
        dismiss.tap()
        XCTAssertTrue(dismiss.disappears())
        let original = app.buttons["Show Original"]
        XCTAssertTrue(original.appears(), "The side toolbar must offer Show Original after the notice closes")
        XCTAssertFalse(translate.exists, "Show Original takes the pinned Translate slot")
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "Show Original on the side toolbar"
        image.lifetime = .keepAlways
        add(image)
        original.tap()
        XCTAssertTrue(page.staticTexts["Long article"].appears(), "Show Original did not restore the page")
        XCTAssertTrue(original.disappears())
        XCTAssertTrue(translate.appears(), "Translate returns to its slot")
    }

    func testReadingOfflineAfterOriginStops() throws {
        _ = try openReadingFixture()
        openPageMenu()
        chooseMenuItem("Library", "Add to Reading List")
        openPageMenu()
        chooseMenuItem("Library", "Reading List")
        let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reading fixture'")).firstMatch
        XCTAssertTrue(item.appears())
        item.press(forDuration: 1)
        let save = app.buttons["Save Offline"]
        XCTAssertTrue(save.appears(), "A saved link needs an explicit offline action")
        awaitFixtureResponse(for: "/", commits: false) { save.tap() }
        let saved = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Available offline'")).firstMatch
        // The save reads the fetched page in a new web view, whose page process launches cold. Its row reports when
        // the extraction returns, and the write and row label then get the interaction ceiling.
        let parsed = app.buttons["Save.ready"]
        XCTAssertTrue(settles(within: pageStartTimeout) { parsed.exists || saved.exists },
                      "The save's parser never read the page")
        XCTAssertTrue(saved.appears(), "The save did not finish the offline copy")
        origin = nil
        saved.tap()
        XCTAssertTrue(app.staticTexts["Long article"].appears())
        app.buttons["Close offline article"].tap()
        item.press(forDuration: 1)
        app.buttons["Remove Offline Copy"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reading fixture' AND label CONTAINS 'Online only'"))
            .firstMatch.appears())
    }

    func testPromptShowsTheRequestingOriginAndReturnsTheEditedText() throws {
        let local = try LocalPageFixture { _ in
            let html = """
            <meta name="viewport" content="width=device-width">
            <main style="padding:120px"><button onclick="this.textContent=prompt('Name', 'First') || 'Cancelled'">Ask</button></main>
            """
            return ("text/html", Data(html.utf8))
        }
        origin = local
        openPrivateTab()
        let page = try local.url()
        openAddress(page.absoluteString)
        let ask = app.webViews.buttons["Ask"]
        XCTAssertTrue(ask.appears())
        // A tap sent the moment the page's button appears can be focused by WebKit without a click, while the
        // toolbars still settle from the address field. The prompt appeared every time the button had held still.
        ask.waitForRest()
        ask.tap()
        let panel = app.alerts["http://127.0.0.1:\(try XCTUnwrap(page.port))"]
        XCTAssertTrue(panel.appears(), "The prompt must identify the requesting origin")
        let field = panel.textFields.firstMatch
        field.tap()
        field.typeText(" choice")
        panel.buttons["OK"].tap()
        XCTAssertTrue(app.webViews.buttons["First choice"].appears())
    }

    func testInterruptedDownloadOffersRetryAndReplacesTheFailure() throws {
        let name = "Notes-\(UUID().uuidString).txt"
        let file = "/" + name
        let local = try LocalPageFixture(truncateFirst: file) { path in
            if path == file { return ("application/octet-stream", Data(repeating: 65, count: 16384)) }
            return ("text/html", Data("<main style='padding:100px'><a download href='\(file)'>Get notes</a></main>".utf8))
        }
        origin = local
        // A private tab saves through WebKit, not the download manager. Its toolbar button and Downloads each take one
        // tap, where the page menu took three apiece (XEN-400).
        configure(["-xenon.pill.buttons": "tabs,newPrivateTab,downloads"])
        openPrivateTab()
        openAddress(try local.url().absoluteString)
        let link = app.webViews.links["Get notes"]
        XCTAssertTrue(link.appears())
        let sent = local.nextResponse(for: file)
        link.tap()
        wait(for: [sent], timeout: uiTimeout)
        app.buttons["Downloads"].firstMatch.tap()
        let retry = app.buttons["Retry \(name)"]
        XCTAssertTrue(retry.appears(), "An interrupted download must offer retry for its file")
        XCTAssertFalse(app.staticTexts["No downloads"].exists)
        // A retry visits the address in a new web view, so its page process starts cold before it can ask (XEN-125).
        // Xenon takes Retry away as it starts that visit, so its own part keeps the shared ceiling.
        let resent = local.nextResponse(for: file)
        retry.tap()
        XCTAssertTrue(retry.disappears(), "Xenon did not start the retry")
        wait(for: [resent], timeout: pageStartTimeout)
        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
        XCTAssertTrue(saved.appears())
        let size = Int64(16384).formatted(.byteCount(style: .file))
        XCTAssertTrue(saved.label.contains(size), "Only the complete retry belongs in Files, got \(saved.label)")
        XCTAssertFalse(retry.exists)
        XCTAssertEqual(local.count(file), 2)
        saved.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(saved.disappears())
    }

    func testSecondPaneBookmarkKeepsTheFirstFormAndScroll() throws {
        configure(["-xenon.pill.buttons": "tabs,bookmarks,newPrivateTab"])
        let url = try readingFixture(title: "Saved section")
        app.buttons["New Private Tab"].firstMatch.tap()
        waitForAddressKeyboard()
        openAddress(url.absoluteString + "saved")
        XCTAssertTrue(app.webViews.staticTexts["Saved destination"].appears())
        openPageMenu()
        app.buttons["Add Bookmark"].tap()
        app.webViews.links["Continue"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Long article"].appears())
        app.buttons["New Private Tab"].firstMatch.tap()
        waitForAddressKeyboard()
        openAddress(url.absoluteString + "primary")
        XCTAssertTrue(app.webViews.staticTexts["Primary page"].appears())
        app.buttons["Tabs"].firstMatch.tap()
        // Bring the companion out from behind the front card before opening its context menu.
        app.buttons["Private tab, Primary fixture"].firstMatch.swipeRight()
        app.buttons["Private tab, Companion"].firstMatch.press(forDuration: 1)
        app.buttons["Open in Split View"].tap()
        let second = app.buttons.matching(identifier: "Bookmarks").element(boundBy: 1)
        XCTAssertTrue(second.appears())
        app.webViews.buttons["Edit note"].tap()
        let marker = app.webViews.staticTexts["Edited at 320"]
        XCTAssertTrue(marker.appears())
        second.tap()
        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Saved section'")).firstMatch
        XCTAssertTrue(saved.appears())
        saved.tap()
        let target = app.webViews.staticTexts["Saved destination"]
        XCTAssertTrue(target.appears())
        XCTAssertGreaterThan(target.frame.midX, app.frame.midX)
        XCTAssertTrue(marker.exists)
        XCTAssertLessThan(marker.frame.midX, app.frame.midX)
        XCTAssertEqual(app.webViews.textFields["Note"].value as? String, "Edited")
    }

    func testSecondPaneWebsiteSettingsReportItsPrivatePage() throws {
        // Toolbar buttons open the private tab and the second pane's Website Settings in one tap each, not a walk
        // through the page menu and a submenu. The menu item runs the same pane action. The regular tab still comes
        // from the menu: the toolbar's New Tab keeps the current tab's privacy.
        configure(["-xenon.pill.buttons": "tabs,newPrivateTab,siteSettings"])
        let url = try readingFixture(title: "Companion fixture")
        app.buttons["New Private Tab"].firstMatch.tap()
        waitForAddressKeyboard()
        openAddress(url.absoluteString)
        XCTAssertTrue(app.webViews.staticTexts["Long article"].appears())
        openTab(named: "New Tab")
        openAddress(url.absoluteString + "primary")
        XCTAssertTrue(app.webViews.staticTexts["Primary page"].appears())
        app.buttons["Tabs"].firstMatch.tap()
        app.segmentedControls.buttons["Private"].tap()
        app.buttons["Private tab, Companion fixture"].firstMatch.press(forDuration: 1)
        app.buttons["Open in Split View"].tap()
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
