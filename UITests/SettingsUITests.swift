import XCTest

final class SettingsUITests: BrowserUITests {
    func testManageProfilesFromSettings() {
        openSettings()
        openSettingsSearchResult("Profiles, in Profiles", typing: "profiles")
        XCTAssertTrue(app.navigationBars["Profiles"].appears())
        let add = app.buttons["Add profile"]
        guard add.appears(), add.isEnabled else { return XCTFail("Creating a profile must open customization before typing a name") }
        add.tap()
        XCTAssertTrue(app.buttons["Choose symbol"].appears())
        XCTAssertTrue(app.buttons["Create profile"].isEnabled, "A name is suggested for an untitled profile")
        captureHighlight("Customize profile")
        let name = app.textFields["New profile name"]
        revealSettingsControl(name)
        name.waitForRest()
        name.tap()
        name.typeText("Research")
        app.buttons["Create profile"].tap()
        XCTAssertTrue(name.disappears())
        waitForKeyboardDismissal(resting: app.buttons["Edit Default"])
        XCTAssertTrue(app.buttons["Edit Default"].appears(), "Saving must leave the current profile selected")
        let research = app.buttons["Switch to Research"]
        revealSettingsControl(research)
        research.waitForRest()
        captureHighlight("Profiles")
        research.tap()
        let home = app.buttons["Switch to Default"]
        guard home.appears() else { return XCTFail("Switching must leave Profiles open with the previous profile selectable") }
        XCTAssertTrue(app.navigationBars["Profiles"].exists)
        XCTAssertFalse(research.exists)
        captureHighlight("Research selected in Profiles")
        app.navigationBars["Profiles"].buttons.firstMatch.tap()
        dismissSearchedSettings()
        let tabs = app.buttons["Tabs"].firstMatch
        XCTAssertTrue(tabs.appears())
        tabs.tap()
        chooseTabOption("Profiles, Research")
        XCTAssertTrue(app.buttons["Default"].firstMatch.appears())
    }

    func testSupporterPreviewIsConfinedToXenonDev() throws {
        XCUIDevice.shared.orientation = .portrait
        openSettings()
        openSettingsPage("About")
        // XCTest fails a hittability check on a row that is still sliding in with its page.
        let notes = app.buttons["Release Notes"].firstMatch
        XCTAssertTrue(notes.appears())
        notes.waitForRest()
        let preview = app.switches["Preview Xenon Supporter"].firstMatch
        let tips = app.switches["Preview Tip Rewards"].firstMatch
        #if XENON_DEV
        revealSettingsControl(preview)
        guard preview.exists else { return XCTFail("Xenon Dev needs a persistent Supporter preview") }
        revealSettingsControl(tips)
        guard tips.exists else { return XCTFail("Xenon Dev needs a persistent tip preview") }
        // A reused simulator keeps what an earlier run saved.
        preview.setSwitch(on: false)
        tips.setSwitch(on: false)
        preview.setSwitch(on: true)
        XCTAssertEqual(tips.value as? String, "0", "The Supporter switch must leave the tip preview off")
        tips.setSwitch(on: true)
        captureHighlight("DevApps Supporter and tip previews")
        try relaunch()
        openSettings()
        openSettingsPage("Browser Theme")
        let aurora = app.buttons["Aurora"].firstMatch
        XCTAssertTrue(aurora.appears())
        XCTAssertNotEqual(aurora.value as? String, "Locked")
        aurora.tap()
        XCTAssertTrue(settles { aurora.isSelected })
        captureHighlight("Supporter theme available in Xenon Dev")
        // The gallery builds the tip themes only once they are near the visible part.
        app.scrollViews.containing(.button, identifier: "Aurora").firstMatch.swipeUp()
        let diamond = app.buttons["Diamond"].firstMatch
        XCTAssertTrue(diamond.appears())
        diamond.waitForRest()
        XCTAssertNotEqual(diamond.value as? String, "Locked")
        diamond.tap()
        XCTAssertTrue(settles { diamond.isSelected })
        captureHighlight("Tip theme available in Xenon Dev")
        #else
        XCTAssertFalse(preview.exists)
        XCTAssertFalse(tips.exists)
        #endif
    }

    func testNewProfileOpensTheThemeGalleryWithOnlyDefaultUnlocked() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.appearance.t3Unlocked": "NO"])
        openSettings()
        openSettingsPage("Profiles")
        let add = app.buttons["Add profile"]
        XCTAssertTrue(add.appears())
        add.tap()
        let theme = app.buttons["Profile browser theme"].firstMatch
        XCTAssertTrue(theme.appears())
        guard theme.isEnabled else { return XCTFail("Default-only profiles must still open the theme gallery") }
        theme.tap()
        XCTAssertTrue(app.navigationBars["Browser Theme"].appears())
        XCTAssertTrue(app.buttons["Aurora"].appears())
        XCTAssertFalse(app.buttons["T3 Code"].exists)
        XCTAssertFalse(app.buttons["Private Theme"].exists)
        captureHighlight("Profile theme gallery")
        tryLockedChoice("Aurora", selected: "Default", on: "Browser Theme")
    }

    func testActiveProfilePreviewsTheBrowserThemeUntilCancelled() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.appearance.t3Unlocked": "YES", "-xenon.appearance.previewDate": "2026-12-27T12:00:00Z"])
        try XCTSkipUnless(app.frame.width >= 700, "Needs the start page visible above the editor sheet")
        openSettings()
        openSettingsPage("Profiles")
        let edit = app.buttons["Edit Default"]
        XCTAssertTrue(edit.appears())
        edit.tap()
        let row = app.buttons["Profile browser theme"].firstMatch
        XCTAssertTrue(row.appears())
        row.waitForRest()
        // The browser sky is outside the editor. A change to its swatch alone cannot pass.
        func sky() -> Int? {
            displayedColor { image in
                CGRect(x: image.width / 6, y: image.height / 25,
                       width: image.width * 2 / 3, height: image.height / 40)
            }?.blue
        }
        let original = try XCTUnwrap(sky())
        row.tap()
        let choice = app.buttons["T3 Code"].firstMatch
        XCTAssertTrue(choice.appears())
        choice.tap()
        let gallery = app.navigationBars["Browser Theme"]
        guard settles({ gallery.exists && choice.exists && choice.isSelected }) else {
            return XCTFail("Choosing a theme must keep Browser Theme open for another selection")
        }
        XCTAssertTrue(settles { sky().map { $0 < original - 35 } == true },
                      "Choosing a theme must repaint the active browser before Save")
        captureHighlight("Live theme in active profile")
        let standard = app.buttons["Default"].firstMatch
        standard.tap()
        XCTAssertTrue(settles { standard.isSelected && sky().map { abs($0 - original) < 15 } == true })
        choice.tap()
        XCTAssertTrue(settles { choice.isSelected && sky().map { $0 < original - 35 } == true })
        gallery.buttons.firstMatch.tap()
        XCTAssertTrue(row.appears())
        XCTAssertEqual(row.value as? String, "T3 Code")
        let cancel = app.buttons["Cancel"].firstMatch
        cancel.waitForRest()
        cancel.tap()
        XCTAssertTrue(row.disappears())
        XCTAssertTrue(settles { sky().map { abs($0 - original) < 15 } == true },
                      "Cancel must restore the original browser theme")
        captureHighlight("Original theme after Cancel")
    }

    func testLockedProfileKeepsItsThemeAndAppearance() {
        launchLockedProfileInItsOwnTheme()
        let title = app.staticTexts["Profile Is Locked"]
        XCTAssertTrue(title.appears(), "Launch must cover the locked profile")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Unlock with'")).firstMatch.exists,
                      "The lock must offer its unlock action")
        XCTAssertTrue(settles { showsLockedProfileTheme() },
                      "The lock must use its profile's theme and Dark appearance, not \(String(describing: lockCanvas()))")
        captureHighlight("Locked profile in its own theme")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(title.appears(), "Returning must keep the profile locked")
        XCTAssertTrue(settles { showsLockedProfileTheme() },
                      "The lock lost its profile's look after backgrounding: \(String(describing: lockCanvas()))")
    }

    func testLeavingALockedProfileShowsTheOtherProfilesTheme() {
        launchLockedProfileInItsOwnTheme()
        let title = app.staticTexts["Profile Is Locked"]
        XCTAssertTrue(title.appears(), "Launch must cover the locked profile")
        XCTAssertTrue(settles { showsLockedProfileTheme() })
        let menu = app.buttons["Profiles, Default"].firstMatch
        XCTAssertTrue(menu.appears(), "The lock must offer the other profiles")
        menu.tap()
        let work = app.buttons["Work"].firstMatch
        XCTAssertTrue(work.appears())
        work.tap()
        XCTAssertTrue(title.disappears(), "Choosing an unlocked profile must leave the lock")
        XCTAssertTrue(settles { lockCanvas().map { min($0.red, $0.green, $0.blue) > 180 } == true },
                      "Work must show its own light theme, not \(String(describing: lockCanvas()))")
        captureHighlight("Unlocked profile after leaving the lock")
    }

    func testChooseBrowserThemeWhenCreatingAndEditingAProfile() {
        configure(["-xenon.appearance.t3Unlocked": "YES", "-xenon.appearance.previewDate": "2026-12-27T12:00:00Z"])
        openSettings()
        openSettingsPage("Profiles")
        let add = app.buttons["Add profile"]
        XCTAssertTrue(add.appears())
        add.tap()
        let theme = app.buttons["Profile browser theme"].firstMatch
        guard theme.appears() else { return XCTFail("New Profile must offer a Browser Theme row") }
        func choose(_ name: String) {
            theme.waitForRest()
            theme.tap()
            XCTAssertTrue(app.navigationBars["Browser Theme"].appears())
            let choice = app.buttons[name].firstMatch
            XCTAssertTrue(choice.appears())
            choice.tap()
            XCTAssertTrue(settles { choice.exists && choice.isSelected })
            app.navigationBars["Browser Theme"].buttons.firstMatch.tap()
            XCTAssertTrue(settles { theme.exists && theme.value as? String == name })
        }
        choose("T3 Code")
        captureHighlight("New profile theme")
        app.buttons["Create profile"].tap()
        XCTAssertTrue(theme.disappears())
        let edit = app.buttons["Edit Profile 2"]
        XCTAssertTrue(edit.appears())
        XCTAssertTrue(app.buttons["Switch to Profile 2"].exists)
        edit.tap()
        XCTAssertTrue(theme.appears())
        XCTAssertEqual(theme.value as? String, "T3 Code")
        choose("Default")
        captureHighlight("Edit profile theme")
        app.buttons["Save profile"].tap()
        XCTAssertTrue(theme.disappears())
        edit.waitForRest()
        edit.tap()
        XCTAssertTrue(theme.appears())
        XCTAssertEqual(theme.value as? String, "Default")
    }

    func testEditProfileSymbolAndShowItInTheAddressBar() {
        openSettings()
        openSettingsSearchResult("Profiles, in Profiles", typing: "profiles")
        let edit = app.buttons["Edit Default"]
        guard edit.appears() else { return XCTFail("Each profile needs a separate editor") }
        let show = app.switches["Show Profile Icon in Address Bar"].firstMatch
        revealSettingsControl(show)
        show.setSwitch(on: true)
        revealSettingsControl(edit)
        edit.tap()
        let choose = app.buttons["Choose symbol"]
        XCTAssertTrue(choose.appears())
        choose.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.appears())
        search.tap()
        search.typeText("airplane")
        let plane = app.buttons["airplane"].firstMatch
        XCTAssertTrue(plane.appears())
        plane.tap()
        let save = app.buttons["Save profile"]
        XCTAssertTrue(save.appears())
        save.tap()
        XCTAssertTrue(edit.appears())
        app.navigationBars["Profiles"].buttons.firstMatch.tap()
        dismissSearchedSettings()
        let profile = app.buttons["Address bar profile"].firstMatch
        guard profile.appears() else { return XCTFail("The address bar icon must open the profile switcher") }
        XCTAssertEqual(profile.value as? String, "Default, airplane")
        profile.tap()
        XCTAssertTrue(app.buttons["Profile settings"].appears())
        captureHighlight("Address bar profile switcher")
    }

    func testSettingHelpPointsDownWhenThereIsRoomAbove() {
        XCUIDevice.shared.orientation = .portrait
        openSettings()
        openSettingsSearchResult("Scroll Bounce, in Website Settings", typing: "scroll bounce")
        let help = app.buttons["About Scroll Bounce"].firstMatch
        revealSettingsControl(help)
        help.waitForRest()
        let source = help.frame
        help.tap()
        let body = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "spring back")).firstMatch
        XCTAssertTrue(body.appears())
        body.waitForRest()
        let reader = app.scrollViews.containing(.staticText, identifier: body.label).firstMatch
        XCTAssertTrue(reader.appears())
        captureHighlight("Automatic help above")
        XCTAssertLessThanOrEqual(reader.frame.maxY, source.minY, "With space above, the bubble must sit above its own info button")
        XCTAssertLessThan(reader.frame.minX, source.midX)
        XCTAssertGreaterThan(reader.frame.maxX, source.midX)
    }

    func testPrivacyHelpLeavesTheSwitchUnchanged() throws {
        openSettings()
        openSettingsPage("Privacy & Security")
        let control = app.switches["Global Privacy Control"].firstMatch
        XCTAssertTrue(control.appears())
        let original = try XCTUnwrap(control.value as? String)
        let cleaning = app.switches["Clean Tracking Links"].firstMatch
        let originalCleaning = try XCTUnwrap(cleaning.value as? String)
        let cleaningHelp = app.buttons["About Clean Tracking Links"]
        XCTAssertTrue(cleaningHelp.isHittable)
        let help = app.buttons["About Global Privacy Control"]
        XCTAssertTrue(help.isHittable, "Help must be a separate action beside the switch")
        XCTAssertLessThanOrEqual(help.frame.maxX, control.switches.firstMatch.frame.minX,
                                 "Help belongs beside the name, before the switch")
        // Tap the visible button's position even when a modal popover hides it from accessibility.
        let bounds = app.frame
        let target = cleaningHelp.frame
        let secondTap = app.coordinate(withNormalizedOffset: CGVector(
            dx: (target.midX - bounds.minX) / bounds.width, dy: (target.midY - bounds.minY) / bounds.height))
        help.tap()
        let explanation = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'sell or share'")).firstMatch
        XCTAssertTrue(explanation.appears())
        captureHighlight("Global Privacy Control help")
        help.tap()
        XCTAssertTrue(explanation.disappears(), "Tapping the same info button again must dismiss its explanation")
        XCTAssertEqual(control.value as? String, original)
        help.tap()
        XCTAssertTrue(explanation.appears())
        secondTap.tap()
        let tracking = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'tracking tags'")).firstMatch
        XCTAssertTrue(tracking.appears(), "One tap on Clean Tracking Links help must replace the open explanation")
        XCTAssertTrue(app.staticTexts["Clean Tracking Links"].exists)
        XCTAssertFalse(explanation.exists)
        captureHighlight("Clean Tracking Links help")
        help.tap()
        XCTAssertTrue(explanation.appears())
        XCTAssertTrue(app.staticTexts["Global Privacy Control"].exists)
        XCTAssertFalse(tracking.exists)
        app.buttons["Close help"].tap()
        XCTAssertTrue(explanation.disappears())
        XCTAssertEqual(control.value as? String, original)
        XCTAssertEqual(cleaning.value as? String, originalCleaning)
    }

    func testCloseHelpStaysVisibleWhenReadingLargeText() throws {
        configure(["-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryAccessibilityL"])
        openSettings()
        openSettingsPage("Privacy & Security")
        let control = app.switches["Global Privacy Control"].firstMatch
        let help = app.buttons["About Global Privacy Control"]
        revealSettingsControl(help)
        let original = try XCTUnwrap(control.value as? String)
        help.tap()
        let explanation = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'sell or share'")).firstMatch
        XCTAssertTrue(explanation.appears())
        let close = app.buttons["Close help"]
        close.waitForRest()
        let start = close.frame
        let reader = app.scrollViews.containing(.staticText, identifier: explanation.label).firstMatch
        XCTAssertTrue(reader.appears())
        reader.swipeUp()
        explanation.waitForRest()
        XCTAssertLessThanOrEqual(explanation.frame.maxY, reader.frame.maxY + 1, "The last line must be readable")
        captureHighlight("End of large text help")
        XCTAssertTrue(close.isHittable, "Close help must stay within reach after scrolling to the last line")
        XCTAssertEqual(close.frame.midY, start.midY, accuracy: 1)
        close.tap()
        XCTAssertTrue(explanation.disappears())
        XCTAssertEqual(control.value as? String, original)
    }

    func testOpeningAnAssignedLinkHerePreservesBackHistory() throws {
        let hinge = simulatorHinge()
        hinge?.setValue(CGFloat.pi, forKey: "angle")
        launchWithWorkProfile(website: "127.0.0.1")
        let page = try launchOntoReadingFixture(path: "saved")
        let link = page.links["Continue"]
        XCTAssertTrue(link.appears())
        link.tap()
        let here = app.buttons["Open in This Profile"].firstMatch
        XCTAssertTrue(here.appears())
        XCTAssertFalse(app.alerts["Switch Profile?"].exists, "An in-page link needs a pane-local decision")
        here.waitForRest()
        captureHighlight("Choose profile for link")
        awaitFixtureResponse(for: "/companion") { here.tap() }
        XCTAssertTrue(page.staticTexts["Saved destination"].disappears())
        let back = app.buttons["Back"].firstMatch
        guard back.appears(), back.isEnabled else {
            return XCTFail("Open in This Profile must keep the source tab’s Back history")
        }
        back.tap()
        XCTAssertTrue(page.staticTexts["Saved destination"].appears())
    }

    func testWebsiteProfileAsksBeforeLeavingThePage() throws {
        launchWithWorkProfile()
        let page = try launchOntoReadingFixture()
        openPageMenu()
        chooseMenuItem("More Page Tools", "Website Settings")
        let picker = app.buttons["Open in Profile"].firstMatch
        XCTAssertTrue(app.switches["Content Blockers"].appears())
        captureHighlight("Website settings")
        guard picker.appears() else { return XCTFail("A regular website needs a profile assignment") }
        picker.tap()
        app.buttons["Work"].firstMatch.tap()
        XCTAssertTrue(app.switches["Include Subdomains"].firstMatch.appears())
        captureHighlight("Website assigned")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Website Settings"].disappears())
        let address = app.textFields["Address"].firstMatch
        address.tap()
        waitForAddressKeyboard()
        // Return must ask before any request, so openAddress's response wait cannot apply.
        let server = try XCTUnwrap(origin)
        let next = try server.url("/next").absoluteString
        let before = server.traffic("/next")
        address.typeText(next)
        waitForAddress(address, toEqual: next)
        address.typeText("\n")
        let question = app.buttons["Open in Work"].firstMatch
        XCTAssertTrue(question.appears())
        let dismiss = app.buttons["Close"].firstMatch
        dismiss.waitForRest()
        captureHighlight("Confirm profile")
        dismiss.tap()
        XCTAssertTrue(question.disappears())
        let after = server.traffic("/next")
        XCTAssertEqual(after.requests, before.requests)
        XCTAssertEqual(after.responses, before.responses)
        XCTAssertTrue(page.staticTexts["Long article"].appears())
        XCTAssertEqual(app.buttons["Switch Profile"].firstMatch.value as? String, "Default")
    }

    func testWebsiteSettingsExcludesTheCurrentSite() throws {
        XCUIDevice.shared.orientation = .portrait
        _ = try launchOntoReadingFixture()
        openPageMenu()
        chooseMenuItem("More Page Tools", "Website Settings")
        XCTAssertTrue(app.switches["Content Blockers"].appears())
        captureHighlight("Website Settings")
        let toggle = app.switches["Don’t Record"].firstMatch
        guard toggle.appears() else { return XCTFail("Regular sites need a recording switch") }
        toggle.setSwitch(on: true)
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Website Settings"].disappears())
        openSettings()
        openSettingsPage("Privacy & Security")
        openSettingsPage("Unrecorded Sites")
        XCTAssertTrue(app.staticTexts[try XCTUnwrap(XCTUnwrap(origin).url().host)].appears())
    }

    func testCustomSearchEngineIsAddedEditedAndRemoved() {
        XCUIDevice.shared.orientation = .portrait
        openSettings()
        openSettingsSearchResult("Search Engine, in Search", typing: "search engine")
        let add = app.buttons["Add search engine"]
        XCTAssertTrue(add.appears(), "Search must offer to add an engine")
        add.tap()
        let name = app.textFields["Name"], address = app.textFields["Search Address"]
        XCTAssertTrue(name.appears())
        name.tap()
        name.typeText("Find")
        address.tap()
        address.typeText("find.example/s")
        let save = app.buttons["Save search engine"]
        save.tap()
        XCTAssertTrue(app.staticTexts["Enter a web address with %s where the search goes."].appears())
        captureHighlight("Search engine problem")
        address.typeText("?q=%s")
        save.tap()

        // The new engine is the one in use.
        let find = app.buttons["Find"], standard = app.buttons["DuckDuckGo"]
        XCTAssertTrue(find.appears())
        XCTAssertTrue(find.isSelected)
        XCTAssertFalse(standard.isSelected)
        captureHighlight("Custom search engine")

        app.buttons["Edit Find"].tap()
        XCTAssertTrue(name.appears())
        XCTAssertEqual(address.value as? String, "https://find.example/s?q=%s")
        name.tap()
        name.typeText("er")
        save.tap()
        let finder = app.buttons["Finder"]
        XCTAssertTrue(finder.appears())
        XCTAssertTrue(finder.isSelected)

        finder.dragLeft()
        // A narrow row commits the full swipe. Wider rows expose the action.
        let delete = app.buttons["Delete"].firstMatch
        if delete.exists { delete.tap() }
        XCTAssertTrue(finder.disappears())
        XCTAssertTrue(standard.isSelected)
    }

    func testUnrecordedSitesLockHidesTheEditor() throws {
        configure(["-xenon.unrecordedSites.lock": "YES"])
        seedLibrary("-browser.unrecordedSites.v1", try JSONEncoder().encode(["example.org"]))
        openSettings()
        openSettingsPage("Privacy & Security")
        openSettingsPage("Unrecorded Sites")
        XCTAssertTrue(app.staticTexts["Unrecorded Sites Are Locked"].appears())
        XCTAssertFalse(app.staticTexts["example.org"].exists)
        XCTAssertFalse(app.textFields["Website address"].exists)
        captureHighlight("Locked sites")
    }

    func testUnrecordedSitesEditor() {
        XCUIDevice.shared.orientation = .portrait
        openSettings()
        openSettingsPage("Privacy & Security")
        captureHighlight("Privacy settings")
        openSettingsPage("Unrecorded Sites")
        let field = app.textFields["Website address"]
        XCTAssertTrue(field.appears())
        field.tap()
        field.typeText("https://www.www.example.org/news")
        app.buttons["Add website"].tap()
        let host = app.staticTexts["www.example.org"]
        XCTAssertTrue(host.appears())
        let adultToggle = app.switches["Automatically Exclude Adult Sites"].firstMatch
        XCTAssertTrue(adultToggle.appears())
        XCTAssertEqual(adultToggle.value as? String, "0")
        captureHighlight("Unrecorded Sites")
        host.dragPageLeft()
        // A narrow row commits the full swipe. Wider rows expose the action.
        let delete = app.buttons["Delete"].firstMatch
        if delete.exists { delete.tap() }
        XCTAssertTrue(host.disappears())
    }

    func testPrivateBrowsingControlsDefaultToCurrentBehavior() {
        XCUIDevice.shared.orientation = .portrait
        openSettings()
        openSettingsPage("Private Browsing")
        let alwaysPrivate = app.switches["Always Open Private Tabs"].firstMatch
        let showFavorites = app.switches["Show Favorites in Private Search"].firstMatch
        XCTAssertTrue(alwaysPrivate.appears())
        XCTAssertEqual(alwaysPrivate.value as? String, "0")
        XCTAssertTrue(showFavorites.appears())
        XCTAssertEqual(showFavorites.value as? String, "1")
        captureHighlight("Private Browsing settings")
        alwaysPrivate.setSwitch(on: true)
        showFavorites.setSwitch(on: false)
        XCTAssertEqual(alwaysPrivate.value as? String, "1")
        XCTAssertEqual(showFavorites.value as? String, "0")
        alwaysPrivate.setSwitch(on: false)
        showFavorites.setSwitch(on: true)
        XCTAssertEqual(alwaysPrivate.value as? String, "0")
        XCTAssertEqual(showFavorites.value as? String, "1")
    }

    func testPrivateDarkPagesCanReturnToWebsiteSettings() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.site.darkPages": "On"], usingSavedValuesFor: ["-xenon.private.darkPages"])
        openSettings()
        openSettingsPage("Private Browsing")
        let picker = app.buttons["Dark Pages in Private Tabs"]
        revealSettingsControl(picker)
        picker.tap()
        app.buttons["Off"].tap()
        XCTAssertEqual(picker.value as? String, "Off")
        picker.tap()
        app.buttons["Use Website Settings"].tap()
        XCTAssertEqual(picker.value as? String, "Use Website Settings")
        attachScreenshot(named: "Private Dark Pages")
    }

    func testContextualButtonsKeepChoicesForEachContext() {
        XCUIDevice.shared.orientation = .portrait
        configure([:], usingSavedValuesFor: ["-xenon.toolbars.hiddenContextualButtons"])
        openSettings()
        openSettingsPage("Toolbars")
        let contexts = app.buttons["Contextual Buttons"]
        XCTAssertTrue(contexts.appears(), "Toolbars should open a list of button contexts")
        contexts.tap()
        let master = app.switches["Show Contextual Buttons"].firstMatch
        XCTAssertTrue(master.appears())
        XCTAssertEqual(master.value as? String, "1")
        captureHighlight("Button contexts")
        openSettingsPage("Reader")
        let appearance = app.switches["Reader Appearance"].firstMatch
        XCTAssertTrue(appearance.appears())
        // Other tests launch with every button shown, so the choice can stay as this run leaves it.
        appearance.flipSwitch()
        let chosen = appearance.value as? String
        XCTAssertEqual(app.switches["Hide Reader"].firstMatch.value as? String, "1")
        captureHighlight("Reader buttons")
        app.navigationBars["Reader"].buttons.firstMatch.tap()
        master.flipSwitch()
        master.flipSwitch()
        openSettingsPage("Reader")
        XCTAssertEqual(appearance.value as? String, chosen)
        app.navigationBars["Reader"].buttons.firstMatch.tap()
        openSettingsPage("Listen to Page")
        XCTAssertTrue(app.switches["Pause and Resume"].firstMatch.appears())
        XCTAssertEqual(app.switches["Stop Listening"].firstMatch.value as? String, "1")
        captureHighlight("Listening buttons")
    }

    func testNotificationsHighlightEditsTheSettingsDuration() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.highlights.pending": "(\"notifications\")", "-xenon.highlights.seen": "()"])
        let duration = app.buttons["Banner Duration"].firstMatch
        guard duration.appears() else { return XCTFail("The Notifications highlight needs the live banner duration") }
        duration.waitForRest()
        let original = try XCTUnwrap(duration.value as? String)
        let changed = original == "10 seconds" ? "5 seconds" : "10 seconds"
        duration.tap()
        app.buttons[changed].firstMatch.tap()
        XCTAssertEqual(duration.value as? String, changed)
        captureHighlight("Notifications in What’s New")
        app.buttons["Finish What’s New"].tap()
        XCTAssertTrue(duration.disappears())
        openSettings()
        openSettingsPage("Notifications")
        XCTAssertTrue(duration.appears())
        duration.waitForRest()
        XCTAssertEqual(duration.value as? String, changed)
        captureHighlight("Notification settings")
        duration.tap()
        app.buttons[original].firstMatch.tap()
        XCTAssertEqual(duration.value as? String, original)
    }

    func testScreenshotHighlightShowsThePageMenuRoute() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.highlights.pending": "(\"full-page-screenshot\")", "-xenon.highlights.seen": "()"])
        let route = app.descendants(matching: .any).matching(
            NSPredicate(format: "label LIKE %@", "*Page Menu*More Page Tools*Full Page Screenshot*")
        ).firstMatch
        XCTAssertTrue(route.appears(), "The screenshot highlight should announce the menu path in order")
        let finish = app.buttons["Finish What’s New"]
        XCTAssertTrue(finish.appears())
        XCTAssertLessThanOrEqual(route.frame.maxY, finish.frame.minY)
        captureHighlight("Full Page Screenshot in What’s New")
        finish.tap()
        XCTAssertTrue(route.disappears())
    }

    func testUnrecordedSitesHighlightPracticesWithoutChangingTheList() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.highlights.pending": "(\"unrecorded-sites\")", "-xenon.highlights.seen": "()"])
        let toggle = app.switches["Don’t Record"].firstMatch
        guard toggle.appears() else { return XCTFail("Missing Unrecorded Sites preview") }
        captureHighlight("Unrecorded Sites in What’s New")
        toggle.setSwitch(on: false)
        XCTAssertTrue(app.staticTexts["Saved to History"].appears())
        toggle.setSwitch(on: true)
        app.buttons["Finish What’s New"].tap()
        openSettings()
        openSettingsPage("Privacy & Security")
        openSettingsPage("Unrecorded Sites")
        XCTAssertTrue(app.textFields["Website address"].appears())
        XCTAssertFalse(app.staticTexts["example.org"].exists)
    }

    func testContextualHighlightOffersTheSharedSetting() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.highlights.pending": "(\"contextual-buttons\")", "-xenon.highlights.seen": "()"])
        let toggle = app.switches["Show Contextual Buttons"].firstMatch
        XCTAssertTrue(toggle.appears(), "What’s New should let people choose contextual buttons")
        toggle.waitForRest()
        captureHighlight("Contextual buttons in What’s New")
        toggle.setSwitch(on: false)
        app.buttons["Finish What’s New"].tap()
        openSettings()
        openSettingsPage("Toolbars")
        openSettingsPage("Contextual Buttons")
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.setSwitch(on: true)
    }

    func testListenVoiceCanFollowSystemSpeech() {
        XCUIDevice.shared.orientation = .portrait
        openSettings()
        openSettingsPage("Features")
        expandSheet()
        let picker = app.buttons["Reading Voice"]
        XCTAssertTrue(picker.appears(), "Listen to Page needs a voice choice")
        // Automatic and System Voice must not wait for the installed voice list, which a cold device takes seconds
        // to build.
        XCTAssertTrue(settles { picker.isEnabled }, "Reading Voice must not wait for the installed voices")
        picker.tap()
        app.buttons["System Voice"].firstMatch.tap()
        XCTAssertTrue(settles { picker.value as? String == "System Voice" }, "System Voice was not selected")
        let preview = app.buttons["Preview Voice"]
        XCTAssertTrue(settles { preview.exists && preview.isEnabled }, "System Voice previews without the voice list")
        preview.tap()
        let stop = app.buttons["Stop Preview"]
        XCTAssertTrue(stop.appears(), "The preview did not start")
        stop.tap()
        XCTAssertTrue(preview.appears(), "Stop Preview did not end the preview")
        captureHighlight("Listen to Page voice choice")
        picker.tap()
        app.buttons["Automatic"].firstMatch.tap()
        XCTAssertTrue(settles { picker.value as? String == "Automatic" }, "The voice did not return to Automatic")
    }

    func testToolbarHighlightKeepsChosenActionInMore() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.highlights.pending": "(\"toolbar-overflow\")", "-xenon.highlights.seen": "()",
                   "-xenon.pill.bottom": "NO", "-xenon.pill.buttons": "tabs,handle,share"],
                  usingSavedValuesFor: ["-xenon.pill.overflow"])
        let search = app.switches["Search"].firstMatch
        XCTAssertTrue(search.appears(), "The More highlight should offer shortcuts for the side toolbar")
        search.setSwitch(on: true)
        captureHighlight("More shortcuts in What’s New")
        app.buttons["Finish What’s New"].tap()
        let more = app.buttons["More Toolbar Buttons"]
        XCTAssertTrue(more.appears())
        more.tap()
        XCTAssertTrue(app.collectionViews.buttons["Search"].firstMatch.appears())
    }

    func testHapticStrengthPersistsWhenOpenedFromSearch() throws {
        // A launch argument would hide each choice until a relaunch. Start from the saved one, show each choice
        // live, then relaunch once to read the last.
        openSettings()
        openSettingsSearchResult("Haptic Strength, in Haptics", typing: "vibration")
        let preview = app.buttons["Try Haptics"]
        XCTAssertTrue(preview.appears())
        let picker = app.buttons["Haptic Strength"]
        picker.tap()
        app.buttons["Strong"].tap()
        XCTAssertTrue(settles { preview.isEnabled })
        picker.tap()
        app.buttons["Off"].tap()
        XCTAssertTrue(settles { !preview.isEnabled })

        try relaunch()
        openSettings()
        openSettingsPage("Haptics")
        XCTAssertTrue(preview.appears())
        XCTAssertFalse(preview.isEnabled)
    }

    /// Searches Settings for `query` and opens the page of `result`, one of its matches.
    private func openSettingsSearchResult(_ result: String, typing query: String,
                                          file: StaticString = #filePath, line: UInt = #line) {
        app.buttons["Search Settings"].tap()
        waitForAddressKeyboard()
        app.typeText(query)
        let match = app.buttons[result]
        XCTAssertTrue(match.appears(), "Searching for \(query) should offer \(result)", file: file, line: line)
        match.tap()
    }

    func testClearingSettingsSearchAcceptsANewQuery() {
        openSettings()
        app.buttons["Search Settings"].tap()
        waitForAddressKeyboard()
        app.typeText("private")
        let clear = app.buttons["Clear search"]
        XCTAssertTrue(clear.appears())
        clear.tap()
        app.typeText("zoom")
        XCTAssertTrue(app.buttons["Page Zoom, in Website Settings"].appears())
    }

    /// Turns the walkthrough straight to one page with its step indicator, as a person tapping a dot would. A check on
    /// a later page then skips the taps and page turns before it, about two seconds each on a loaded runner.
    /// testWalkthroughEssentialsKeepPracticeGesturesOnTheirPage turns every page in order.
    private func showWalkthroughPage(_ title: String, number: Int, of count: Int,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let dots = app.otherElements.matching(NSPredicate(format: "label ENDSWITH %@", " of \(count)")).firstMatch
        XCTAssertTrue(dots.appears(), "The walkthrough should show \(count) steps", file: file, line: line)
        dots.coordinate(withNormalizedOffset: CGVector(dx: (CGFloat(number) - 0.5) / CGFloat(count), dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts[title].appears(), "Step \(number) should be \(title)", file: file, line: line)
    }

    func testTestFlightWelcomeExplainsFeedbackWithoutASecondTip() throws {
        configure(["-xenon.walkthrough.seen": "NO", "-xenon.testFlight": "YES",
                   "-xenon.feedback.tipSeen": "NO", "-xenon.pill.bottom": "NO"])
        app.buttons["Next"].tap()
        let lesson = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "speech bubble")).firstMatch
        XCTAssertTrue(lesson.appears())
        // Terminate on the lesson itself, before the first-launch tour was marked complete.
        try relaunchUsingSavedValue(for: "-xenon.feedback.tipSeen")
        app.buttons["Next"].tap()
        XCTAssertTrue(app.staticTexts["Hide the toolbars"].appears(), "The lesson must not follow Welcome again")
        XCTAssertFalse(lesson.exists)
        app.buttons["Skip walkthrough"].tap()
        XCTAssertTrue(app.buttons["Send Feedback"].appears())
        XCTAssertFalse(app.buttons["Dismiss feedback tip"].exists)
    }

    func testUpgradeHighlightsOfferIsolatedToolbarPractice() {
        XCUIDevice.shared.orientation = .portrait
        // The practice and its neighbour keep the pager without mounting every page since 0.0.0.
        // testHighlightsPageBySwipeAndSideTap owns the upgrade itself.
        configure(["-xenon.highlights.pending": "(\"side-toolbar-editor\",\"hidden-toolbars\")",
                   "-xenon.highlights.seen": "()",
                   "-xenon.pill.bottom": "YES", "-xenon.pill.buttons": "tabs,share"])
        let title = app.staticTexts["Make the toolbar yours"]
        XCTAssertTrue(title.appears(), "An upgrade should offer practice even with a bottom toolbar")
        let handle = app.otherElements["Toolbar handle"].firstMatch
        XCTAssertTrue(handle.appears())
        handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).press(forDuration: toolbarHold)
        let items = app.descendants(matching: .any)
        let grip = items["toolbar.slot.handle"].firstMatch
        XCTAssertTrue(grip.appears())
        let search = items["toolbar.tray.search"].firstMatch
        XCTAssertTrue(search.appears())
        search.press(forDuration: 0.15, thenDragTo: grip)
        XCTAssertTrue(items["toolbar.slot.search"].firstMatch.appears())
        // The editor owns accessibility focus until Done returns it to the lesson.
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(title.appears(), "Dragging a button must not turn the page")
        app.buttons["Close What’s New"].tap()
        XCTAssertTrue(title.disappears())
    }

    func testReportHighlightShowsWhenFollowingIsAvailable() {
        previewFeedback()
        configure(["-xenon.highlights.pending": "(\"follow-feedback\")", "-xenon.highlights.seen": "()"])
        XCTAssertTrue(app.staticTexts["Follow your feedback"].appears())
        XCTAssertTrue(app.staticTexts["My Reports"].appears())
        XCTAssertTrue(app.staticTexts["View fix"].exists)
        captureHighlight("Follow your feedback")
    }

    func testProfilesHighlightPracticesWithSampleProfiles() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.highlights.pending": "(\"window-profiles\")", "-xenon.highlights.seen": "()"])
        XCTAssertTrue(app.staticTexts["A profile for each window"].appears())
        app.buttons["Switch to Work"].tap()
        XCTAssertTrue(app.buttons["Switch to Personal"].appears(), "The example must switch inside the preview")
    }

    func testAboutReplaysThisReleasesHighlights() {
        XCUIDevice.shared.orientation = .portrait
        openSettings()
        // Search reaches About without scrolling the whole list. Other Settings tests open About from the list.
        openSettingsSearchResult("What’s New, in About", typing: "highlights")
        XCTAssertTrue(app.buttons["Release Notes"].appears())
        openSettingsPage("What’s New")
        XCTAssertTrue(app.staticTexts["Search a site directly"].appears(), "Replay should start with this release")
        captureHighlight("Current release in About")
        app.buttons["Close What’s New"].tap()
        XCTAssertTrue(app.buttons["Replay Walkthrough"].appears())
    }

    /// The locked Default profile uses T3 Code in Dark. Work, unlocked, uses the Default theme in Light. Launch
    /// arguments reach every profile's store, so each profile gets its own preferences.
    private func launchLockedProfileInItsOwnTheme() {
        XCUIDevice.shared.orientation = .portrait
        let work = UUID().uuidString
        configure(["-xenon.appearance.t3Unlocked": "YES", "-xenon.appearance.previewDate": "2026-12-27T12:00:00Z",
                   "-xenon.profilePreferences": #"{ original = { "xenon.support.theme" = "T3 Code"; "#
                       + #""xenon.appearance.theme" = "Dark"; }; "\#(work)" = { "xenon.support.theme" = "Default"; "#
                       + #""xenon.appearance.theme" = "Light"; }; }"#])
        seedLibrary("-browser.profiles.v1", Data("""
            {"ids":["\(work)"],"assignments":{},"removing":[],
             "identities":[{"id":null,"name":"Default","symbol":"person.crop.circle","locked":true},
                           {"id":"\(work)","name":"Work","symbol":"briefcase","locked":false}]}
            """.utf8))
    }

    /// Beside the lock's title and controls, where only the profile's canvas shows.
    private func lockCanvas() -> (red: Int, green: Int, blue: Int)? {
        displayedColor { image in
            CGRect(x: image.width / 25, y: image.height * 7 / 20, width: image.width / 10, height: image.height / 20)
        }
    }

    /// T3 Code's dark canvas is a neutral near-black. The app's Default theme is light, or navy blue in Dark.
    private func showsLockedProfileTheme() -> Bool {
        guard let pixel = lockCanvas() else { return false }
        return max(pixel.red, pixel.green, pixel.blue) < 60 && pixel.blue - pixel.red < 20
    }

    private func captureHighlight(_ name: String) {
        attachScreenshot(named: name)
    }

    func testHighlightsPageBySwipeAndSideTap() {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.version": "0.0.0", "-xenon.highlights.seen": "()"])
        let first = app.staticTexts["Make the toolbar yours"]
        let second = app.staticTexts["Choose what stays visible"]
        XCTAssertTrue(first.appears())
        let page = app.scrollViews.containing(.staticText, identifier: "Make the toolbar yours").firstMatch
        let right = page.coordinate(withNormalizedOffset: CGVector(dx: 0.88, dy: 0.18))
        right.tap()
        XCTAssertTrue(second.appears(), "Tapping the trailing edge should advance")
        let controls = ["Close What’s New", "Back", "Next"].map { app.buttons[$0].firstMatch }
        let anchors = controls.map(\.frame)
        let tallerTitle = second.frame.minY
        captureHighlight("Hidden Toolbars")
        let height = app.sliders["Edge Tab Height"].firstMatch
        XCTAssertTrue(height.appears())
        XCTAssertLessThanOrEqual(height.frame.maxY, app.buttons["Next"].frame.minY,
                                 "The last slider must fit above navigation without scrolling")
        let nextPage = app.scrollViews.containing(.staticText, identifier: "Choose what stays visible").firstMatch
        nextPage.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.18)).tap()
        XCTAssertTrue(first.appears(), "Tapping the leading edge should go back")
        captureHighlight("Toolbar practice")
        first.dragPageLeft()
        XCTAssertTrue(second.appears(), "Swiping left should advance")
        app.buttons["Next"].tap()
        XCTAssertTrue(app.switches["Clean Tracking Links"].firstMatch.appears())
        captureHighlight("Cleaner links")
        for (control, anchor) in zip(controls, anchors) {
            let frame = control.frame
            XCTAssertEqual(frame.midX, anchor.midX, accuracy: 0.01)
            XCTAssertEqual(frame.midY, anchor.midY, accuracy: 0.01)
        }
        let shorterTitle = app.staticTexts["Cleaner links"].frame.minY
        if app.windows.firstMatch.horizontalSizeClass == .regular {
            XCTAssertEqual(shorterTitle, tallerTitle, accuracy: 0.01, "The floating sheet should keep its height")
        } else {
            XCTAssertGreaterThan(shorterTitle, tallerTitle, "Only the bottom sheet should shrink")
        }
        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(second.appears())
        second.dragPageRight()
        XCTAssertTrue(first.appears(), "Swiping right should go back")
        app.buttons["Close What’s New"].tap()
    }

    func testResizingKeepsTheSecondHighlightInView() {
        XCUIDevice.shared.orientation = .portrait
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
        if let hinge {
            let foldedWidth = windowFrame.width
            hinge.setValue(CGFloat.pi, forKey: "angle")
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
        if let hinge {
            XCTAssertTrue(height.isHittable, "The inner screen should show both sliders without scrolling")
            XCTAssertLessThanOrEqual(height.frame.maxY, next.minY)
            hinge.setValue(CGFloat.zero, forKey: "angle")
        }
        XCUIDevice.shared.orientation = .portrait
        title.waitForRest()
        height.waitForRest()
        captureHighlight("Restored window")
        XCTAssertEqual(height.frame.midX, narrow.midX, accuracy: 1)
        XCTAssertLessThanOrEqual(height.frame.maxY, app.buttons["Next"].frame.minY,
                                 "The full 34 × 88 Edge Tab preview and both sliders should fit")
    }

    func testReaderHighlightSetsTheThemeForArticles() throws {
        XCUIDevice.shared.orientation = .portrait
        // The page under Reader is private, opened from the toolbar in one tap instead of three in the page menu.
        configure(["-xenon.highlights.pending": "(\"reader-appearance\")", "-xenon.highlights.seen": "()",
                   "-xenon.pill.buttons": "tabs,newPrivateTab"])
        let sepia = app.buttons["Sepia"]
        XCTAssertTrue(sepia.appears(), "The Reader highlight should offer the paper colors")
        let choice = sepia.isSelected ? app.buttons["Sky"] : sepia
        choice.tap()
        XCTAssertTrue(settles { choice.isSelected })
        captureHighlight("Reader appearance in What’s New")
        app.buttons["Close What’s New"].tap()
        XCTAssertTrue(choice.disappears())

        try relaunchUsingSavedValue(for: "-xenon.highlights.pending")
        _ = try openReadingFixture(path: "reader-scroll")
        openPageMenu()
        chooseMenuItem("Show Reader")
        openPageMenu()
        chooseMenuItem("Reader Appearance")
        XCTAssertTrue(choice.appears())
        XCTAssertTrue(choice.isSelected)
    }

    func testHighlightEditPersistsInToolbarSettings() throws {
        XCUIDevice.shared.orientation = .portrait
        // Open the one highlight under test, not the whole upgrade from its first page.
        configure(["-xenon.highlights.pending": "(\"hidden-toolbars\")", "-xenon.highlights.seen": "()"],
                  usingSavedValuesFor: ["-xenon.toolbars.hidden"])
        let picker = app.buttons["Hidden Toolbars"]
        XCTAssertTrue(picker.appears())
        let original = try XCTUnwrap(picker.value as? String)
        let changed = original == "Edge Tab" ? "Address Pill" : "Edge Tab"
        picker.tap()
        app.buttons[changed].tap()
        XCTAssertTrue(app.staticTexts["Choose what stays visible"].exists)
        XCTAssertEqual(picker.value as? String, changed)
        app.buttons["Close What’s New"].tap()
        XCTAssertTrue(picker.disappears())

        try relaunchUsingSavedValue(for: "-xenon.highlights.pending")
        openSettings()
        openSettingsPage("Toolbars")
        revealSettingsControl(picker)
        XCTAssertEqual(picker.value as? String, changed)
        picker.tap()
        app.buttons[original].tap()
        XCTAssertEqual(picker.value as? String, original)
    }

    private var walkthroughForwardEdge: XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.21))
    }

    func testWalkthroughEssentialsKeepPracticeGesturesOnTheirPage() throws {
        XCUIDevice.shared.orientation = .portrait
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

    func testWalkthroughPowerFeaturesPageOnFromYoureSet() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.walkthrough.seen": "NO", "-xenon.pill.bottom": "NO", "-xenon.pill.onRight": "YES"])
        let dots = app.otherElements["Step 1 of 8"]
        XCTAssertTrue(dots.appears())
        dots.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        let finish = app.staticTexts["You’re set"]
        XCTAssertTrue(finish.appears())
        let explore = app.buttons["Explore power features"]
        XCTAssertTrue(explore.appears(), "You’re set must offer the optional power walkthrough")
        let invitation = app.staticTexts["Want more? See what Xenon can do for power users."]
        XCTAssertTrue(invitation.appears())
        XCTAssertEqual(explore.frame.midX, invitation.frame.midX, accuracy: 1, "Center Explore below its invitation")
        XCTAssertTrue((0...explore.frame.height).contains(explore.frame.minY - invitation.frame.maxY))
        explore.tap()
        let move = app.staticTexts["Move the buttons"]
        XCTAssertTrue(move.appears())
        let back = app.buttons["Back"].firstMatch
        back.tap()
        XCTAssertTrue(finish.appears())
        explore.tap()
        let center = windowFrame.midX
        move.waitForFrame { abs($0.midX - center) <= 1 }
        let handle = app.otherElements["Toolbar handle"]
        XCTAssertTrue(handle.appears())
        let origin = handle.frame
        let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // Short of the top, where the handle rests between two whole percentages.
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -200, dy: -20)))
        handle.waitForFrame { $0.midX < center && $0.midY < origin.midY }
        let place = try XCTUnwrap(handle.value as? String)
        XCTAssertNotNil(place.wholeMatch(of: /Left edge, \d+% down/), "The practice handle must read like the toolbar's: \(place)")

        func swipe(from title: String, to destination: String) {
            app.staticTexts[title].dragPageLeft()
            XCTAssertTrue(app.staticTexts[destination].appears(), "Expected \(destination)")
        }
        swipe(from: "Move the buttons", to: "Bangs")
        for example in ["!g Google", "!ddg DuckDuckGo", "!w Wikipedia", "!gh GitHub"] {
            XCTAssertTrue(app.staticTexts[example].appears(), example)
        }
        swipe(from: "Bangs", to: "Tab groups and Search Tabs")
        swipe(from: "Tab groups and Search Tabs", to: "Tab layout")
        XCTAssertTrue(app.buttons["Tab Layout"].exists, "Tab layout should offer its picker")
        swipe(from: "Tab layout", to: "Website Settings")
        swipe(from: "Website Settings", to: "Lock private tabs")
        swipe(from: "Lock private tabs", to: "Open Links in Apps")
        swipe(from: "Open Links in Apps", to: "Make it yours")
        walkthroughForwardEdge.tap()
        XCTAssertTrue(app.staticTexts["Make it yours"].exists)
        app.buttons["Finish walkthrough"].tap()
        XCTAssertTrue(app.buttons["Xenon menu"].appears())
    }

    func testWalkthroughTabLayoutCarriesIntoSettings() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.walkthrough.seen": "NO"], usingSavedValuesFor: ["-xenon.tabs.layout"])
        showWalkthroughPage("You’re set", number: 8, of: 8)
        app.buttons["Explore power features"].tap()
        showWalkthroughPage("Tab layout", number: 4, of: 8)
        let picker = app.buttons["Tab Layout"]
        let original = try XCTUnwrap(picker.value as? String)
        let choice = original == "Tiles" ? "Stack" : "Tiles"
        picker.tap()
        app.buttons[choice].tap()
        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Tab groups and Search Tabs"].appears())
        app.buttons["Next"].tap()
        XCTAssertTrue(picker.appears())
        XCTAssertEqual(picker.value as? String, choice, "The choice should stay on its page while paging")
        app.buttons["Skip walkthrough"].tap()
        XCTAssertTrue(app.buttons["Xenon menu"].appears())
        openSettings()
        openSettingsPage("Toolbars")
        // Every other test launches with its own layout, so the choice can stay as this run leaves it.
        revealSettingsControl(picker, reading: true)
        XCTAssertEqual(picker.value as? String, choice)
    }

    func testSkippedWalkthroughStaysClosedAfterRelaunch() throws {
        XCUIDevice.shared.orientation = .portrait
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

    func testWalkthroughReplaysFromAboutAndEditsLiveSettings() throws {
        XCUIDevice.shared.orientation = .portrait
        openSettings()
        // Search reaches About without dragging the whole list. testFeedbackPageLeadsWithSendFeedbackWithoutFollowing
        // opens About from the list.
        openSettingsSearchResult("Replay Walkthrough, in About", typing: "walkthrough")
        openSettingsPage("Replay Walkthrough")
        XCTAssertTrue(app.staticTexts["Welcome to Xenon"].appears(within: controlTimeout))
        let next = app.buttons["Next"]
        showWalkthroughPage("Privacy", number: 6, of: 8)
        let blocker = app.switches["Block Ads and Trackers"].firstMatch
        XCTAssertTrue(blocker.appears(within: controlTimeout))
        let initial = try XCTUnwrap(blocker.value as? String)
        blocker.flipSwitch()
        // Back to Search and Next again prove the edit survives paging.
        app.buttons["Back"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Search Engine"].appears(within: controlTimeout))
        next.tap()
        XCTAssertTrue(blocker.appears(within: controlTimeout))
        XCTAssertNotEqual(blocker.value as? String, initial)
        blocker.flipSwitch()
        next.tap()
        XCTAssertTrue(app.staticTexts["Dark Pages"].appears())
        next.tap()
        XCTAssertTrue(app.staticTexts["You’re set"].appears(within: controlTimeout))
        app.buttons["Finish walkthrough"].tap()
        XCTAssertTrue(app.buttons["Replay Walkthrough"].appears(within: controlTimeout))
    }

    func testWelcomeDarkPagesChangeCarriesIntoWebsiteSettings() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.walkthrough.seen": "NO"], usingSavedValuesFor: ["-xenon.site.darkPages"])
        showWalkthroughPage("Dark Pages", number: 7, of: 8)
        let picker = app.buttons["Dark Pages"]
        let original = try XCTUnwrap(picker.value as? String)
        let choice = original == "Always On" ? "Off" : "Always On"
        picker.tap()
        app.buttons[choice].tap()
        XCTAssertTrue(app.staticTexts[choice == "Off" ? "Light page preview" : "Dark page preview"].appears())
        attachScreenshot(named: "Dark Pages walkthrough")
        app.buttons["Skip walkthrough"].tap()
        XCTAssertTrue(app.buttons["Xenon menu"].appears())
        openSettings()
        openSettingsPage("Website Settings")
        XCTAssertTrue(picker.appears())
        XCTAssertEqual(picker.value as? String, choice)
        attachScreenshot(named: "Website Settings")
    }

    func testWelcomeCookieChoiceCarriesIntoPrivacySettings() throws {
        XCUIDevice.shared.orientation = .portrait
        configure(["-xenon.walkthrough.seen": "NO"])
        showWalkthroughPage("Privacy", number: 6, of: 8)
        XCTAssertTrue(app.switches["Block Ads and Trackers"].firstMatch.appears())
        let answers = app.switches["Answer Cookie Popups"].firstMatch
        let original = try XCTUnwrap(answers.value as? String, "Privacy must offer Answer Cookie Popups")
        answers.flipSwitch()
        let changed = try XCTUnwrap(answers.value as? String)
        XCTAssertNotEqual(changed, original)
        app.buttons["Skip walkthrough"].tap()
        XCTAssertTrue(app.buttons["Xenon menu"].appears())

        try relaunchUsingSavedValue(for: "-xenon.walkthrough.seen")
        openSettings()
        openSettingsPage("Privacy & Security")
        XCTAssertTrue(answers.appears())
        XCTAssertEqual(answers.value as? String, changed)
        answers.flipSwitch()
        XCTAssertEqual(answers.value as? String, original)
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

    func testWebsiteSettingsPanel() throws {
        _ = try openReadingFixture()
        openPageMenu()
        chooseMenuItem("More Page Tools", "Website Settings")

        // The site's own switches, and the way into the filter lists.
        XCTAssertTrue(app.switches["Content Blockers"].appears(within: controlTimeout))
        XCTAssertFalse(app.switches["Don’t Record"].exists, "Private tabs never record visits")
        // The sheet can open at half height, with this row still below the fold.
        let desktop = app.switches["Request Desktop Website"]
        revealSettingsControl(desktop)
        XCTAssertTrue(desktop.isHittable)
        let details = app.buttons["Show protection details"]
        revealSettingsControl(details)
        XCTAssertTrue(details.isHittable)

        attachScreenshot(named: "Xenon iPad website settings")

        // Opening Page Problem feedback from a Private tab allows URL sharing but never a page screenshot.
        let reportButton = app.buttons["Report a Problem with This Page"]
        revealSettingsControl(reportButton)
        XCTAssertTrue(reportButton.isHittable)
        reportButton.tap()
        XCTAssertTrue(app.navigationBars["Report a Problem"].appears())
        XCTAssertTrue(app.switches["Include Page URL"].firstMatch.appears(within: controlTimeout))
        XCTAssertTrue(app.buttons["What went wrong?, Choose"].exists || app.staticTexts["What went wrong?"].exists)
        XCTAssertFalse(app.buttons["Attach Current Page Screenshot"].exists)
    }

    // BrowserMenusTests covers the query matrix. All matches use one NavigationLink in SettingsView.
    func testSettingsSearchOpensToolbarsOnTheActiveLayout() {
        configure(["-xenon.device.folds": "YES", "-xenon.pill.bottom": "NO",
                   "-xenon.pill.buttons": "tabs,handle,share", "-xenon.pill.overflow": "history,downloads,settings"])
        openSettings()
        XCTAssertFalse(app.searchFields["Search Settings"].exists)
        let search = app.buttons["Search Settings"]
        XCTAssertTrue(search.isHittable, "Settings should open with search beside Done")
        // On iPad the whole sheet rises with the keyboard, so measure the list against the sheet's own header.
        let firstRow = app.buttons["Browser Theme"]
        let done = app.buttons["Done"]
        let inset = firstRow.frame.minY - done.frame.minY
        search.tap()
        let field = app.textFields["Search Settings"]
        XCTAssertTrue(field.appears(within: controlTimeout))
        waitForAddressKeyboard()
        assertArrivesInPlace(firstRow, on: "Settings")
        XCTAssertEqual(firstRow.frame.minY - done.frame.minY, inset, accuracy: 1, "Opening search must add no inset")
        XCTAssertEqual(field.frame.midY, app.buttons["Close search"].frame.midY, accuracy: 4,
                       "Search replaces the title within the header")
        app.typeText("toolbar")
        let result = app.buttons["Toolbar Buttons, in Toolbars"]
        XCTAssertTrue(result.appears())
        result.tap()
        XCTAssertTrue(app.navigationBars["Toolbars"].appears())
        XCTAssertTrue(app.segmentedControls.buttons["Unfolded"].isSelected)
        XCTAssertTrue(app.buttons["Contextual Buttons"].appears())
        XCTAssertTrue(app.segmentedControls.buttons["Folded"].exists)
        let preview = app.descendants(matching: .any)["Toolbar preview"].firstMatch
        XCTAssertTrue(preview.appears())
        captureHighlight("Toolbar preview with More")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'In More:'")).firstMatch.exists)
        XCTAssertTrue((preview.value as? String)?.contains("Downloads") == true)
        app.navigationBars["Toolbars"].buttons.firstMatch.tap()
        dismissSearchedSettings()
    }

    private func dismissSearchedSettings() {
        let close = app.buttons["Close search"]
        XCTAssertTrue(close.appears())
        close.tap()
        XCTAssertTrue(app.buttons["Search Settings"].appears())
        waitForKeyboardDismissal()
        closeWithDone()
    }

    func testWebsiteSettingsNameInheritedValuesAndResetOnlyThisSite() throws {
        _ = try openReadingFixture()
        openPageMenu()
        chooseMenuItem("More Page Tools", "Website Settings")
        XCTAssertTrue(app.staticTexts["Default (100%)"].appears(),
                      "Default names the zoom the site inherits")
        // A half-height sheet on iPadOS 27 can absorb a switch tap as a sheet gesture; raise it first.
        expandSheet()
        let reset = app.buttons["Reset This Website"]
        XCTAssertFalse(reset.isEnabled)
        let blockers = app.switches["Content Blockers"]
        XCTAssertEqual(blockers.value as? String, "1")
        blockers.flipSwitch()
        XCTAssertTrue(reset.isEnabled)
        reset.tap()
        XCTAssertFalse(reset.isEnabled)
        XCTAssertEqual(blockers.value as? String, "1")
        let global = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Protection details apply to all websites'"))
            .firstMatch
        revealSettingsControl(global, reading: true)
        XCTAssertTrue(global.exists, "The protections every site shares say so")
    }

    @MainActor func testBackgroundChoicesOpenWhileReorderingStartSections() {
        openSettings()
        app.buttons["Start Page"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Start Page"].appears())
        let background = app.buttons["Background"]
        XCTAssertTrue(background.appears())
        XCTAssertTrue(background.isEnabled, "Editing the section order must not disable Background")
        background.tap()
        XCTAssertTrue(app.navigationBars["Background"].appears())
        XCTAssertTrue(app.buttons["Match Theme"].exists)
    }

    @MainActor func testPrivateThemeOpensSupportForNonSubscribers() {
        openSettings()
        openSettingsPage("Private Browsing")
        let link = app.buttons["Private Theme"]
        XCTAssertTrue(link.appears(), "Private Browsing should show the private theme control")
        XCTAssertEqual(link.value as? String, "Locked")
        let before = link.frame
        link.tap()
        assertArrivesInPlace(app.staticTexts["Thank you!"], on: "Support Xenon")
        app.buttons["Back to Settings"].tap()
        assertArrivesInPlace(link, on: "Private Browsing", before: before)
        XCTAssertEqual(link.value as? String, "Locked")
    }

    func testSnowfallCanStopWithoutDisablingTheChristmasTheme() {
        configure(["-xenon.appearance.previewDate": "2026-12-24T12:00:00Z", "-xenon.appearance.christmas": "YES"])
        openSettings()
        openSettingsPage("Browser Theme")
        let christmas = app.switches["Christmas"].firstMatch
        XCTAssertTrue(christmas.appears())
        let original = christmas.value as? String
        openSettingsPage("Snowfall")
        let settle = app.switches["Let Snow Settle"].firstMatch
        assertArrivesInPlace(settle, on: "Snowfall")
        let options = app.segmentedControls.buttons
        XCTAssertTrue(options["Heavy"].isHittable)
        options["Off"].tap()
        XCTAssertTrue(options["Off"].isSelected)
        XCTAssertFalse(settle.isEnabled)
        XCTAssertFalse(app.switches["Move Snow with Device"].firstMatch.isEnabled)
        options["Light"].tap()
        XCTAssertTrue(settle.isEnabled)
        settle.flipSwitch()
        let saved = settle.value as? String
        XCTAssertNotNil(saved)
        app.navigationBars["Snowfall"].buttons.firstMatch.tap()
        let row = app.buttons["Snowfall"]
        XCTAssertTrue(row.appears())
        XCTAssertEqual(row.value as? String, "Light")
        XCTAssertEqual(christmas.value as? String, original)
        row.tap()
        XCTAssertTrue(settle.appears())
        XCTAssertEqual(settle.value as? String, saved)
        XCTAssertTrue(options["Light"].isSelected)
        settle.flipSwitch()
        options["Medium"].tap()
    }

    func testAutomaticHolidayThemesRemembersTheChristmasOptOut() {
        configure(["-xenon.appearance.previewDate": "2026-12-24T12:00:00Z"],
                  usingSavedValuesFor: ["-xenon.appearance.christmas"])
        openSettings()
        openSettingsPage("Browser Theme")
        let automatic = app.switches["Automatic Holiday Themes"].firstMatch
        let christmas = app.switches["Christmas"].firstMatch
        assertArrivesInPlace(automatic, on: "Browser Theme")
        automatic.setSwitch(on: true)
        christmas.setSwitch(on: false)
        XCTAssertEqual(automatic.value as? String, "1")
        automatic.flipSwitch()
        XCTAssertFalse(christmas.isEnabled)
        automatic.flipSwitch()
        XCTAssertTrue(christmas.isEnabled)
        XCTAssertEqual(christmas.value as? String, "0")
        christmas.setSwitch(on: true)
    }

    @MainActor func testLockedBrowserThemeOpensSupportWithoutSelectingIt() {
        configure(["-xenon.appearance.previewDate": "2026-12-27T12:00:00Z"])
        openSettings()
        let theme = app.buttons["Browser Theme"]
        XCTAssertTrue(theme.appears(), "Browser Theme must open a page")
        theme.tap()
        XCTAssertTrue(app.navigationBars["Browser Theme"].appears())
        XCTAssertFalse(app.switches["Automatic Holiday Themes"].firstMatch.exists)
        XCTAssertFalse(app.switches["Christmas"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Snowfall"].exists)
        XCTAssertFalse(app.buttons["T3 Code"].exists, "Undiscovered themes stay hidden")
        tryLockedChoice("Aurora", selected: "Default", on: "Browser Theme")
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

    @MainActor func testLockedAppIconOpensSupportWithoutChangingTheIcon() {
        openSettings()
        app.buttons["App Icon"].tap()
        XCTAssertTrue(app.navigationBars["App Icon"].appears())
        XCTAssertFalse(app.staticTexts["Discoveries"].exists, "An undiscovered icon must not reveal its section")
        tryLockedChoice("Aurora", selected: "Xenon", on: "App Icon")
    }

    @MainActor private func tryLockedChoice(_ title: String, selected: String, on page: String) {
        let choice = app.buttons[title]
        XCTAssertTrue(choice.appears(), "Locked choices must remain visible")
        XCTAssertEqual(choice.value as? String, "Locked")
        // The underlying start page can also have a favorite named Xenon.
        let current = app.buttons.matching(identifier: selected).matching(NSPredicate(format: "isSelected == true"))
        XCTAssertEqual(current.count, 1)
        let before = choice.frame
        choice.tap()
        assertArrivesInPlace(app.staticTexts["Thank you!"], on: "Support Xenon")
        app.buttons["Back to Settings"].tap()
        assertArrivesInPlace(choice, on: page, before: before)
        XCTAssertEqual(current.count, 1)
        XCTAssertFalse(choice.isSelected)
    }

    func testSupportXenonOpensFromSettingsWithoutAnAccount() {
        openSettings()
        let row = app.buttons["Support Xenon"]
        revealSettingsControl(row)
        let before = row.frame
        openSettingsPage("Support Xenon")
        assertArrivesInPlace(app.staticTexts["Thank you!"], on: "Support Xenon")
        XCTAssertTrue(app.buttons["Restore Purchases"].exists)
        app.buttons["Back to Settings"].tap()
        assertArrivesInPlace(row, on: "Settings", before: before)
    }

    func testFeaturesOpensAndReturnsWithoutMoving() {
        openSettings()
        let row = app.buttons["Features"]
        revealSettingsControl(row)
        let before = row.frame
        row.tap()
        assertArrivesInPlace(app.switches["Link Previews"].firstMatch, on: "Features")
        app.navigationBars["Features"].buttons.firstMatch.tap()
        assertArrivesInPlace(row, on: "Settings", before: before)
    }

    func testUnexpectedCloseOpensCrashReportForReview() {
        XCUIDevice.shared.orientation = .portrait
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

    private func submitSampleReport(_ text: String = "A sample report") {
        let message = app.descendants(matching: .any).matching(identifier: "feedback.message").firstMatch
        message.tap()
        message.typeText(text)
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
        if !landscapePad || UIDevice.current.userInterfaceIdiom == .phone { XCUIDevice.shared.orientation = .portrait }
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

    private func openAvailableReportList() -> XCUIElement {
        previewFeedback()
        sendFollowedSample("Sample fix")
        return availableReportRow()
    }

    private func availableReportRow() -> XCUIElement {
        let reports = app.buttons["My Reports"].firstMatch
        XCTAssertTrue(reports.appears())
        reports.tap()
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
        previewFeedback()
        configure(["-xenon.appearance.theme": "Dark", "-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryXL",
                   "-xenon.feedback.reportAlerts": "NO", "-xenon.feedback.backgroundPush": "NO"])
        // Reports refresh only in My Reports here, so both fixes are known before the notice. The one sent first is
        // the first on the page, which saved order would put second.
        sendFollowedSample("Sample fix 2")
        closeWithDone()
        sendFollowedSample("Sample fix")
        _ = availableReportRow()
        app.navigationBars["My Reports"].buttons.firstMatch.tap()
        closeWithDone()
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
        previewFeedback()
        sendFollowedSample()
        closeWithDone()
        sendFollowedSample("Sample fix")
        let fixed = availableReportRow()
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
    }

    /// The preview runs as TestFlight, which can't install an App Store build.
    func testFixForTheOtherChannelReadsAsComing() {
        previewFeedback()
        sendFollowedSample("Sample fix for the App Store")
        let reports = app.buttons["My Reports"].firstMatch
        XCTAssertTrue(reports.appears())
        reports.tap()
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
        previewFeedback()
        configure(["-UIPreferredContentSizeCategoryName": "UICTContentSizeCategoryAccessibilityM"])
        let sample = "Sample fix without a note"
        sendFollowedSample(sample)
        availableReportRow().tap()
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
        previewFeedback()
        sendFollowedSample("Sample fix")
        closeWithDone()
        openSettings()
        openSettingsSearchResult("Always Follow Reports, in Feedback", typing: "always follow")
        availableReportRow().tap()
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
    private func sendFollowedSample(_ text: String = "A sample report") {
        openGeneralFeedback(from: app.buttons["Send Feedback"].firstMatch)
        submitSampleReport(text)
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

    func testReportNotificationChoicesStayIndependent() {
        previewFeedback()
        openSettings()
        openSettingsSearchResult("Work Started, in Feedback › Notifications", typing: "work started")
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

    func testAlwaysFollowHelpFitsBesideOtherInfoButtons() {
        previewFeedback()
        openSettings()
        openSettingsSearchResult("Always Follow Reports, in Feedback", typing: "always follow")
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
        openSettings()
        openSettingsSearchResult("Always Follow Reports, in Feedback", typing: "always follow")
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
        XCTAssertTrue(app.switches["Work Started"].firstMatch.exists)
        captureHighlight("Feedback notifications")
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

    func testAcknowledgementsCreditAComponentWithItsLicence() {
        openSettings()
        openSettingsPage("About")
        openSettingsPage("Acknowledgements")
        // A row reads as the component and what Xenon uses it for.
        openSettingsPage("EasyList and EasyPrivacy, Ad and tracker blocking")
        XCTAssertTrue(app.staticTexts["© The EasyList authors"].appears(within: controlTimeout))
        XCTAssertTrue(app.links["https://easylist.to/"].exists)
        XCTAssertTrue(app.staticTexts["GNU GENERAL PUBLIC LICENSE Version 3, 29 June 2007"].appears(within: controlTimeout))
    }
}
