import XCTest

/// Xenon Accounts against the simulated service inside the app, whose people are made up.
/// A new profile each time starts without an account, whatever an earlier test left on the device.
final class SyncUITests: BrowserUITests {
    /// Opens the account page of a new profile named Work.
    private func openAccountOfWork() {
        configure(["-browser.syncService.v1": "simulated"])
        launchWithWorkProfile()
        switchProfile(to: "Work")
        openSettings()
        openSettingsPage("Xenon Sync")
    }

    private func switchProfile(to name: String) {
        let control = app.buttons["Switch Profile"].firstMatch
        XCTAssertTrue(control.appears())
        control.tap()
        let choice = app.buttons["Switch to " + name]
        XCTAssertTrue(choice.appears())
        choice.tap()
        XCTAssertTrue(settles { control.value as? String == name })
    }

    private func press(_ name: String, within time: TimeInterval = uiTimeout) {
        let button = app.buttons[name].firstMatch
        XCTAssertTrue(button.appears(within: time), "Missing \(name)")
        // The guide's pages slide in.
        button.waitForRest()
        button.tap()
    }

    /// Answers the guide's sign-in screen as `person`.
    private func signIn(_ method: String, as person: String) {
        press(method)
        let answer = app.alerts.buttons[person]
        XCTAssertTrue(answer.appears())
        answer.tap()
        // A leaving alert still takes the touches meant for the page under it.
        XCTAssertTrue(answer.disappears(), "The sign-in screen did not close")
    }

    /// The tour leads someone new to an account without an email address, and saving the kit is all it takes to finish.
    func testTourMakesAnAccountAndSavingItsKitFinishes() {
        openAccountOfWork()
        press("Set Up Xenon Sync")
        let star = app.buttons["Save a practice bookmark"]
        XCTAssertTrue(star.appears())
        star.tap()
        XCTAssertTrue(settles { star.value as? String == "On both devices" })
        for title in ["Only you can read them", "Three quick steps", "Create your account"] {
            press("Next")
            app.staticTexts[title].waitForFrame { abs($0.midX - self.app.frame.midX) <= 1 }
        }
        let (started, next) = (app.buttons["Create with Passkey"].firstMatch, app.buttons["Continue with Apple"].firstMatch)
        XCTAssertTrue(next.appears())
        XCTAssertEqual(app.buttons["Continue with GitHub"].firstMatch.frame.midY, next.frame.midY, accuracy: 0.5,
                       "The other ways to sign in share one row")
        let places = [started.frame, next.frame]
        press("Create with Passkey")
        let busy = app.buttons["Signing In"].firstMatch
        XCTAssertTrue(app.alerts.buttons["New Person"].appears() && busy.appears(), "The button that was tapped says what it does")
        busy.waitForRest()
        attachScreenshot(named: "Signing in")
        XCTAssertEqual([busy.frame, next.frame], places, "Signing in adds nothing to the page")
        app.alerts.buttons["New Person"].tap()
        XCTAssertTrue(app.staticTexts["Save your recovery kit"].appears(), "The keys are made without another question")
        press("Save to Files")
        let save = app.buttons["Save"].firstMatch
        XCTAssertTrue(save.appears(within: 2 * uiTimeout))
        // The system's page takes no tap until it has settled and read its folder.
        save.waitForRest()
        save.tap()
        // An earlier run may have left its file on this simulator.
        let replace = app.buttons["Replace"].firstMatch
        if replace.appears(within: 2) { replace.tap() }
        XCTAssertTrue(app.staticTexts["You’re all set"].appears(), "Saving the kit leads on, and the saved file proves it")
        press("Done")
        XCTAssertTrue(app.descendants(matching: .any)["Xenon Account"].firstMatch.appears())
        XCTAssertTrue(settles { self.app.buttons["Recovery Kit, Checked"].exists }, "The saved kit counts as checked")
        let disconnect = app.buttons["Disconnect account"]
        revealSettingsControl(disconnect)
        disconnect.tap()
        app.buttons["Disconnect, Keep Bookmarks Here"].tap()
        XCTAssertTrue(app.buttons["Set Up Xenon Sync"].appears())
    }

    /// A pasted kit is checked as soon as it is complete, so nobody has to get past the keyboard to a button.
    func testPastedKitFinishesWithoutLoweringTheKeyboard() {
        openAccountOfWork()
        press("I Already Have an Account")
        press("I’m New Here")
        signIn("Create with Passkey", as: "New Person")
        press("Show the Kit")
        let shown = app.staticTexts["Recovery kit text"]
        XCTAssertTrue(shown.appears())
        let kit = shown.label.trimmingCharacters(in: .newlines)
        press("Copy for a Password Manager")
        let entry = app.descendants(matching: .any)["Recovery kit"].firstMatch
        XCTAssertTrue(entry.appears(), "Copying the kit leads on to checking it")
        entry.tap()
        XCTAssertTrue(app.buttons["Hide keyboard"].appears(), "The keyboard can be lowered at any time")
        entry.typeText(kit)
        XCTAssertTrue(app.staticTexts["You’re all set"].appears())
    }

    /// Someone who changes their mind takes the new account back from where they are.
    func testClosingTheGuideCanDeleteTheNewAccount() {
        openAccountOfWork()
        press("Set Up Xenon Sync")
        press("Close")
        press("I Already Have an Account")
        press("I’m New Here")
        signIn("Create with Passkey", as: "New Person")
        XCTAssertTrue(app.staticTexts["Save your recovery kit"].appears())
        press("Close")
        app.alerts.buttons["Delete Account"].tap()
        XCTAssertTrue(app.buttons["Set Up Xenon Sync"].appears(), "The page is back where it started")
    }

    /// An email code can't erase an account, so starting over asks for a passkey first.
    func testStartingOverAfterAnEmailCodeAsksForAPasskey() {
        openAccountOfWork()
        press("I Already Have an Account")
        let address = app.textFields["Email address"].firstMatch
        XCTAssertTrue(address.appears())
        address.tap()
        address.typeText("alex@example.test\n")
        let code = app.textFields["Email code"].firstMatch
        XCTAssertTrue(code.appears())
        code.tap()
        code.typeText("123456\n")
        press("I Have Neither")
        press("Erase Account Data, Keep Bookmarks Here")
        signIn("Continue with Passkey", as: "Decline")
        XCTAssertTrue(app.staticTexts["Unlock your bookmarks"].exists, "Nothing is erased without it")
    }

    /// The guide's side-by-side pages, which hold the page's own scroll view.
    private func pager(showing text: String) -> XCUIElement {
        app.scrollViews.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// The artwork gives way before anyone has to scroll the text under it. Every page gets the same room, or a swipe
    /// that crosses from one to the next would move both under the finger. On a Duo this holds folded and unfolded.
    func testTourPagesFitWithoutScrolling() {
        let hinge = simulatorHinge()
        XCUIDevice.shared.orientation = .portrait
        openAccountOfWork()
        press("Set Up Xenon Sync")
        for unfolded in hinge == nil ? [false] : [false, true] {
            if unfolded {
                let folded = windowFrame.width
                hinge?.setValue(CGFloat.pi, forKey: "angle")
                app.windows.firstMatch.waitForFrame { $0.width > folded }
            }
            let footer = app.buttons["I Already Have an Account"].firstMatch
            // Next stays put while the pages are laid out again.
            XCTAssertTrue(settles { app.buttons["Next"].firstMatch.isHittable && footer.exists }, "The display did not finish unfolding")
            footer.waitForRest()
            var room = CGRect.null
            for last in ["You can set up your account now.", "Tide Times", "Add your other devices"] {
                let end = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", last)).firstMatch
                XCTAssertTrue(end.appears(), "Missing \(last)")
                end.waitForRest()
                attachScreenshot(named: last + (unfolded ? ", unfolded" : ""))
                XCTAssertLessThanOrEqual(end.frame.maxY, footer.frame.minY,
                                         "\(last) is cut off\(unfolded ? " on the unfolded display" : "")")
                let pages = pager(showing: last).frame
                if !room.isNull { XCTAssertEqual(pages.maxY, room.maxY, accuracy: 0.5, "\(last) moves as it is swiped in") }
                room = pages
                press("Next")
            }
            for other in ["I Already Have an Account", "I’m New Here"] {
                let end = app.buttons["Use Your Own Server"].firstMatch
                XCTAssertTrue(app.buttons[other].firstMatch.appears() && end.appears(), "Missing the ways to sign in")
                end.waitForRest()
                attachScreenshot(named: "Account, " + other + (unfolded ? ", unfolded" : ""))
                XCTAssertLessThanOrEqual(end.frame.maxY, app.buttons["Back"].firstMatch.frame.minY,
                                         "The ways to sign in are cut off\(unfolded ? " on the unfolded display" : "")")
                XCTAssertEqual(pager(showing: "Use Your Own Server").frame.maxY, room.maxY, accuracy: 0.5,
                               "The ways to sign in move as they are swiped in")
                press(other)
            }
            for _ in 0..<3 { press("Back") }
        }
    }

    /// A connected device lets this one in. The account then belongs to this profile alone.
    func testJoinedAccountIsRefusedToAnotherProfile() {
        openAccountOfWork()
        press("I Already Have an Account")
        signIn("Continue with Passkey", as: "Alex Rivera")
        press("Use Another Device")
        press("They Match", within: 2 * uiTimeout)
        press("Done")
        let account = app.descendants(matching: .any)["Xenon Account"].firstMatch
        XCTAssertTrue(settles { account.exists && account.label == "Alex Rivera" }, "A joined profile shows the account's own name")
        app.navigationBars["Xenon Sync"].buttons.firstMatch.tap()
        app.buttons["Done"].tap()
        switchProfile(to: "Default")
        openSettings()
        openSettingsPage("Xenon Sync")
        press("I Already Have an Account")
        signIn("Continue with Passkey", as: "Alex Rivera")
        press("Switch to Work")
        XCTAssertTrue(settles { account.exists && account.label == "Alex Rivera" })
    }
}
