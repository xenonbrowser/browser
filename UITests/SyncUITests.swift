#if XENON_FEATURE_SYNC
import XCTest

/// Xenon Accounts against the simulated service inside the app, whose people are made up.
/// A new profile each time starts without an account, whatever an earlier test left on the device.
/// `SyncHostedTests` covers signing in, the recovery kit and leaving the account.
final class SyncUITests: BrowserUITests {
    private func press(_ name: String) {
        let button = app.buttons[name].firstMatch
        XCTAssertTrue(button.appears(), "Missing \(name)")
        // The guide's pages slide in.
        button.waitForRest()
        button.tap()
    }

    /// The artwork gives way before anyone has to scroll the text under it. Every page gets the same room, or a swipe
    /// that crosses from one to the next would move both under the finger. On a Duo this holds folded, on the way
    /// through the tour, and unfolded, on the way back.
    func testTourPagesFitWithoutScrolling() {
        let hinge = simulatorHinge()
        orientation = .portrait
        configure(["-browser.syncService.v1": "simulated"])
        launchWithWorkProfile(inFront: true)
        launchSettings("sync")
        XCTAssertTrue(app.staticTexts["Work"].firstMatch.appears(), "The page is not about the new profile")
        press("Set Up Xenon Sync")
        var display = "", room = CGRect.null
        /// Checks that the page's last text or control ends above `footer`, in the same room as the page before it.
        func fits(_ last: XCUIElement, above footer: XCUIElement, inPageWith text: String, named name: String) {
            attachScreenshot(named: name + display)
            XCTAssertLessThanOrEqual(last.frame.maxY, footer.frame.minY, "\(name) is cut off\(display)")
            // The guide's side-by-side pages hold each page's own scroll view.
            let pages = app.scrollViews.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.frame
            if !room.isNull { XCTAssertEqual(pages.maxY, room.maxY, accuracy: 0.5, "\(name) moves as it is swiped in\(display)") }
            room = pages
        }
        func checkLesson(endingWith text: String) {
            let last = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
            XCTAssertTrue(last.appears(), "Missing \(text)")
            last.waitForRest()
            fits(last, above: app.buttons["I Already Have an Account"].firstMatch, inPageWith: text, named: text)
        }
        func checkAccount(offering other: String) {
            let last = app.buttons["Use Your Own Server"].firstMatch
            XCTAssertTrue(app.buttons[other].firstMatch.appears() && last.appears(), "Missing the ways to sign in")
            last.waitForRest()
            // A tap can still land after the page behind this one drops its copy, so check before pressing.
            XCTAssertTrue(windowFrame.contains(app.buttons[other].firstMatch.frame), "A page off screen still offers \(other)")
            fits(last, above: app.buttons["Back"].firstMatch, inPageWith: "Use Your Own Server", named: "Account, " + other)
        }
        let lessons = ["You can set up your account now.", "Tide Times", "Add your other devices"]
        for lesson in lessons {
            checkLesson(endingWith: lesson)
            press("Next")
        }
        checkAccount(offering: "I Already Have an Account")
        press("I Already Have an Account")
        checkAccount(offering: "I’m New Here")
        guard hinge != nil else { return }

        fold(to: .pi)
        let back = app.buttons["Back"].firstMatch
        // Back stays put while the pages are laid out again.
        XCTAssertTrue(settles { back.isHittable }, "The display did not finish unfolding")
        (display, room) = (", unfolded", .null)
        checkAccount(offering: "I’m New Here")
        press("I’m New Here")
        checkAccount(offering: "I Already Have an Account")
        for lesson in lessons.reversed() {
            press("Back")
            checkLesson(endingWith: lesson)
        }
    }
}
#endif
