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

    /// Answers the page's sign-in screen as `person`.
    private func signIn(_ row: String, as person: String) {
        let start = app.buttons["Sign in or create account"]
        XCTAssertTrue(start.appears())
        start.tap()
        let method = app.buttons[row]
        XCTAssertTrue(method.appears())
        revealSettingsControl(method)
        method.tap()
        let answer = app.alerts.buttons[person]
        XCTAssertTrue(answer.appears())
        answer.tap()
    }

    /// Someone new needs no email address, has to read their kit back, and can leave again.
    func testNewAccountChecksItsKitAndDisconnects() {
        openAccountOfWork()
        signIn("Create with Passkey", as: "New Person")
        let setUp = app.buttons["Set up account"]
        XCTAssertTrue(setUp.appears())
        setUp.tap()
        let shown = app.staticTexts["Recovery kit text"]
        XCTAssertTrue(shown.appears())
        let kit = shown.label
        app.buttons["Check Saved Kit"].tap()
        let entry = app.textViews["Recovery kit"]
        XCTAssertTrue(entry.appears())
        entry.tap()
        entry.typeText(kit)
        app.navigationBars["Check Saved Kit"].buttons["Check Saved Kit"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["Xenon Account"].firstMatch.appears())
        XCTAssertTrue(settles { self.app.buttons["Recovery Kit, Checked"].exists }, "The kit that was read back counts as checked")
        let disconnect = app.buttons["Disconnect account"]
        revealSettingsControl(disconnect)
        disconnect.tap()
        app.buttons["Disconnect, Keep Bookmarks Here"].tap()
        XCTAssertTrue(app.buttons["Sign in or create account"].appears())
    }

    /// A connected device lets this one in. The account then belongs to this profile alone.
    func testJoinedAccountIsRefusedToAnotherProfile() {
        openAccountOfWork()
        signIn("Continue with Passkey", as: "Alex Rivera")
        let ask = app.buttons["Ask Another Device"].firstMatch
        XCTAssertTrue(ask.appears())
        ask.tap()
        let match = app.buttons["They Match"]
        XCTAssertTrue(match.appears(within: 2 * uiTimeout))
        match.tap()
        let account = app.descendants(matching: .any)["Xenon Account"].firstMatch
        XCTAssertTrue(settles { account.exists && account.label == "Alex Rivera" }, "A joined profile shows the account's own name")
        app.navigationBars["Xenon Sync"].buttons.firstMatch.tap()
        app.buttons["Done"].tap()
        switchProfile(to: "Default")
        openSettings()
        openSettingsPage("Xenon Sync")
        signIn("Continue with Passkey", as: "Alex Rivera")
        let other = app.buttons["Switch to Work"].firstMatch
        XCTAssertTrue(other.appears(), "The refusal offers the profile that has the account")
        other.tap()
        XCTAssertTrue(settles { account.exists && account.label == "Alex Rivera" })
    }
}
