import XCTest

final class XenonUITests: BrowserUITests {
    func testAutomaticPopUpWaitsForOpenInPrivateTab() throws {
        // Stack hides every card but the front one from accessibility.
        // Keep the banner through the layout reads and Open tap, regardless of runner speed.
        configure(["-xenon.tabs.layout": "Tiles", "-xenon.address.folded": "Top", "-xenon.address.open": "Top",
                   "-xenon.website.popUpBanners.seconds": "-1"])
        let local = try LocalPageFixture(timeout: uiTimeout) { path in
            let html = path == "/" ? """
                <!doctype html><meta name="viewport" content="width=device-width">
                <title>Checkout</title><p style="margin:120px">Checkout</p>
                <script>setTimeout(() => window.open('/receipt'), 0)</script>
                """ : "<title>Receipt</title><p>Order receipt</p>"
            return ("text/html", Data(html.utf8))
        }
        origin = local
        openPrivateTab()
        openAddress(try local.url().absoluteString)
        let notice = app.staticTexts["Pop-up blocked"].firstMatch
        guard notice.appears() else { return XCTFail("Automatic window has no Pop-up blocked notice") }
        XCTAssertEqual(local.submissions("/receipt"), [])
        notice.waitForRest()
        let gap = app.buttons["Dismiss pop-up"].frame.minY - app.buttons["Xenon menu"].firstMatch.frame.maxY
        XCTAssertTrue((0...8).contains(gap), "Notice should sit against the top address bar, gap was \(gap)")
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = "Blocked private pop-up"
        picture.lifetime = .keepAlways
        add(picture)
        awaitFixtureResponse(for: "/receipt", createsPage: true) { app.buttons["Open"].firstMatch.tap() }
        XCTAssertTrue(app.webViews.staticTexts["Order receipt"].appears())
        XCTAssertFalse(notice.exists)
        app.buttons["Tabs"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Private tab, Checkout"].firstMatch.appears())
        XCTAssertTrue(app.buttons["Private tab, Receipt"].firstMatch.appears())
    }

    func testTappedLinksAndSignInWindowsOpenWithoutAPrompt() throws {
        let local = try LocalPageFixture(timeout: uiTimeout) { path in
            let html = switch path {
            case "/": #"<a href="/account" target="_blank">Account</a>"#
            case "/account": #"<button onclick="window.open('/authorize')">Sign in</button>"#
            default: "<p>Authorize access</p>"
            }
            let page = #"<meta name="viewport" content="width=device-width"><body style="margin:120px auto;text-align:center">"#
            return ("text/html", Data((page + html).utf8))
        }
        origin = local
        openTab(named: "New Tab")
        openAddress(try local.url().absoluteString)
        let account = app.webViews.links["Account"]
        XCTAssertTrue(account.appears())
        awaitFixtureResponse(for: "/account") { account.tap() }
        let signIn = app.webViews.buttons["Sign in"]
        XCTAssertTrue(signIn.appears())
        // XCTest can return (-1, -1) for a visible web button in a new window.
        signIn.waitForRest()
        awaitFixtureResponse(for: "/authorize") {
            signIn.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(app.webViews.staticTexts["Authorize access"].appears())
    }

    func testBackClosesATabALinkOpenedButNotAScriptWindow() throws {
        let local = try LocalPageFixture(timeout: uiTimeout) { path in
            let html = switch path {
            case "/": #"<title>Results</title><a href="/landing" target="_blank">Result</a><p><button onclick="window.open('/script')">Script</button>"#
            case "/landing": #"<title>Landing</title><a href="/next">Next</a>"#
            case "/next": "<title>Next</title><p>Next page</p>"
            default: "<title>Script</title><p>Script window</p>"
            }
            let page = #"<meta name="viewport" content="width=device-width"><body style="margin:120px auto;text-align:center">"#
            return ("text/html", Data((page + html).utf8))
        }
        origin = local
        openTab(named: "New Tab")
        openAddress(try local.url().absoluteString)
        let back = app.buttons["Back"].firstMatch
        XCTAssertTrue(back.appears())
        XCTAssertFalse(back.isEnabled, "A typed address in a fresh tab has nothing to go back to")
        let tabs = app.buttons["Tabs"].firstMatch
        let open = tabs.value as? String
        let result = app.webViews.links["Result"]
        XCTAssertTrue(result.appears())
        awaitFixtureResponse(for: "/landing") { result.tap() }
        let next = app.webViews.links["Next"]
        XCTAssertTrue(next.appears())
        XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: true, timeout: uiTimeout), "A tapped link can go back")
        // XCTest can return (-1, -1) for a visible web element in a new window.
        next.waitForRest()
        awaitFixtureResponse(for: "/next") { next.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        XCTAssertTrue(app.webViews.staticTexts["Next page"].appears())
        back.tap()
        XCTAssertTrue(next.appears(), "Back follows the new tab's own history first")
        back.tap()
        XCTAssertTrue(result.appears(), "Back closes the new tab into the results")
        XCTAssertEqual(local.count("/"), 1, "The results page is not reloaded")
        XCTAssertEqual(tabs.value as? String, open, "Only the linked tab closed")
        XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: false, timeout: uiTimeout))

        let script = app.webViews.buttons["Script"]
        script.waitForRest()
        awaitFixtureResponse(for: "/script") {
            script.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(app.webViews.staticTexts["Script window"].appears())
        XCTAssertFalse(back.isEnabled, "A script's window never closes into its opener")
    }

    func testRevealedPasswordInRegularTab() throws {
        try signIn(reveal: true, privateTab: false, darkPages: "Off", shields: "standard")
    }

    func testRevealedPasswordInPrivateTab() throws {
        try signIn(reveal: true, privateTab: true, darkPages: "On", shields: "aggressive")
    }

    func testPasswordOnNextPageInRegularTab() throws {
        try signIn(reveal: false, privateTab: false, darkPages: "On", shields: "aggressive")
    }

    func testPasswordOnNextPageInPrivateTab() throws {
        try signIn(reveal: false, privateTab: true, darkPages: "Off", shields: "standard")
    }

    func testRevealedPasswordMatchingSystemAppearance() throws {
        try signIn(reveal: true, privateTab: false, darkPages: "Match System", shields: "aggressive")
    }

    func testPasswordOnNextPageMatchingSystemAppearance() throws {
        try signIn(reveal: false, privateTab: true, darkPages: "Match System", shields: "standard")
    }

    private func signIn(reveal: Bool, privateTab: Bool, darkPages: String, shields: String) throws {
        configure(["-xenon.site.darkPages": darkPages, "-xenon.private.darkPages": "NO",
                   "-xenon.private.block": "YES", "-xenon.privacy.cookiePopups": "YES"])
        seedLibrary("-browser.preferences.v1", Data(#"{"privacy":{"shieldLevel":"\#(shields)"}}"#.utf8))
        let local = try LocalPageFixture.signIn(timeout: uiTimeout)
        origin = local
        openTab(named: privateTab ? "New Private Tab" : "New Tab")
        openAddress(try local.url(reveal ? "/reveal" : "/login").absoluteString)

        let page = app.webViews.firstMatch
        let email = page.textFields["Email"]
        XCTAssertTrue(email.appears())
        email.tap()
        app.typeText("reader@example.test")
        let next = page.buttons["Next"]
        XCTAssertTrue(next.appears())
        next.tap()

        let password = page.secureTextFields["Password"]
        XCTAssertTrue(password.appears())
        if !reveal {
            XCTAssertEqual(local.submissions("/login/password"), ["POST username=reader%40example.test&emailAtEntry=email-username&email=email-username"])
            // A new document needs a user gesture. An in-page reveal must keep focus without another tap.
            password.tap()
        }
        app.typeText("sample123")
        let submit = page.buttons["Sign in"]
        XCTAssertTrue(submit.appears())
        submit.tap()
        XCTAssertTrue(page.staticTexts["Signed in"].appears())
        let entry = reveal ? "&emailAtEntry=email-username" : ""
        XCTAssertEqual(local.submissions("/session"), [
            "POST username=reader%40example.test&password=sample123" + entry + "&email=email-username" +
            "&secretAtEntry=password-current-password&secret=password-current-password"
        ])
    }

    @MainActor
    func testTabsCanCloseAPageWhileItsRendererIsWaiting() throws {
        let requested = expectation(description: "Page JavaScript is waiting on the response")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let local = try LocalPageFixture { path in
            if path == "/wait" {
                requested.fulfill()
                if release.wait(timeout: .now() + 30) != .success { XCTFail("The tab waited for its renderer") }
                return ("text/plain", Data())
            }
            let html = """
            <title>Paused</title><script>
            const xhr = new XMLHttpRequest(); xhr.open('GET', '/wait', false); xhr.send();
            </script>
            """
            return ("text/html", Data(html.utf8))
        }
        origin = local
        openPrivateTab()
        // The page's synchronous request holds its renderer as soon as it commits, and XCTest cannot read a web view
        // whose renderer is held, so the request for /wait, not the web view, shows that the page committed.
        openAddress(try local.url().absoluteString, commits: false)
        wait(for: [requested], timeout: 15)
        app.buttons["Tabs"].firstMatch.tap()
        let close = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Close private tab,'")).firstMatch
        XCTAssertTrue(close.appears(within: 15), "A withheld snapshot must not block Tabs")
        close.tap()
        XCTAssertTrue(close.disappears(within: 15))
    }

    func testReturnOpensTheCompletedLocalService() throws {
        let url = try readingFixture(title: "Local service")
        let host = "127.0.0.1:\(try XCTUnwrap(url.port))"
        // The service's earlier visit, as History keeps it, completes its host. Opening the page first cost 16 s on
        // hosted iPhones (XEN-333).
        seedLibrary("-browser.history.v1", Data("""
        [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Local service","url":"\(url.absoluteString)","lastVisitedAt":720014400,"visitCount":1}]
        """.utf8))
        openTab(named: "New Tab")
        let address = app.textFields.firstMatch
        address.typeText(String(host.dropLast()))
        XCTAssertTrue(app.buttons[host + ", " + host].appears())
        // A matching suggestion may appear before the field publishes its completed suffix.
        // Probe for XEN-508. Never merge this comment.
        waitForAddress(address, toEqual: host)
        XCTAssertTrue(app.buttons.matching(identifier: "OpenAddress.ready").firstMatch.appears(),
                      "The tab's page process or page scripts were not ready")
        awaitFixtureResponse(for: "/", submitsAddress: true) { address.typeText("\n") }
        XCTAssertTrue(app.webViews.staticTexts["Long article"].appears())
    }

    func testTypingAnAddressSuggestsASiteToOpen() {
        // A private tab asks no search engine, so the site comes from the list Xenon ships.
        openPrivateTab()
        app.textFields.firstMatch.typeText("wikip")
        XCTAssertTrue(app.buttons["Wikipedia, wikipedia.org"].appears())
    }
}
