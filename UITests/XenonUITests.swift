import CoreLocation
import XCTest

final class XenonUITests: BrowserUITests {
    /// Cross the same boundary as two methods without depending on their order.
    func testFreshScenarioReplacesPrivateTabsAndLaunchOverrides() {
        openPrivateTab()
        let first = app
        XCTAssertEqual(first.textFields.firstMatch.label, "Address, Private Browsing")
        closeScenario()
        launchWithWorkProfile()
        let next = app
        let profile = next.buttons["Switch Profile"].firstMatch
        XCTAssertTrue(profile.appears())
        XCTAssertEqual(profile.value as? String, "Default")
        XCTAssertEqual(next.textFields.firstMatch.label, "Address")
        attachScreenshot(named: "Fresh regular scenario")
        #if DEBUG && targetEnvironment(simulator)
        let environment = ProcessInfo.processInfo.environment
        if environment["XENON_COLD"] == nil && environment["XENON_COVERAGE"] == nil {
            XCTAssertTrue(first === next, "An eligible scenario relaunched Xenon")
        } else {
            XCTAssertFalse(first === next, "A retry or recording reused the app")
        }
        #endif
    }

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
        attachScreenshot(named: "Blocked private pop-up")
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
        XCTAssertTrue(settles { back.isEnabled }, "A tapped link can go back")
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
        XCTAssertTrue(settles { !back.isEnabled })

        let script = app.webViews.buttons["Script"]
        script.waitForRest()
        awaitFixtureResponse(for: "/script") {
            script.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(app.webViews.staticTexts["Script window"].appears())
        XCTAssertFalse(back.isEnabled, "A script's window never closes into its opener")
    }

    func testAllowedLocationHoldsAfterAReloadAndARelaunch() throws {
        try answerLocation("Allow", then: "Located")
        // The saved session opens the site in a new web view, as a new tab does.
        try awaitFixtureResponse(for: "/", relaunches: true) { try relaunchUsingSavedValue(for: "-browser.sites.v1") }
        assertLocation("Located")
    }

    func testDeclinedLocationHoldsUntilWebsiteSettingsAllowsIt() throws {
        configure(["-xenon.pill.buttons": "tabs,newPrivateTab,siteSettings"])
        try answerLocation("Don’t Allow", then: "Refused")
        app.buttons["Website Settings"].firstMatch.tap()
        let location = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Location'")).firstMatch
        revealSettingsControl(location)
        location.tap()
        let allow = app.buttons["Allow"].firstMatch
        XCTAssertTrue(allow.appears())
        awaitFixtureResponse(for: "/") { allow.tap() }
        allowXenonToUseLocation()
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Website Settings"].disappears())
        assertLocation("Located")
    }

    /// Answers the site's first location question, then checks that a reload gives the page `result` with no second one.
    private func answerLocation(_ answer: String, then result: String) throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("WebKit keeps the answer itself before iOS 27") }
        XCUIApplication().resetAuthorizationStatus(for: .location)
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 51.4779, longitude: 0))
        addTeardownBlock { @MainActor in XCUIDevice.shared.location = nil }
        let local = try LocalPageFixture(timeout: uiTimeout) { _ in
            ("text/html", Data("""
                <!doctype html><meta name="viewport" content="width=device-width"><title>Map</title>
                <body style="margin:120px auto;text-align:center"><p id="result">Asking</p>
                <button onclick="location.reload()">Reload the map</button><script>
                const result = document.getElementById('result');
                navigator.geolocation.getCurrentPosition(() => result.textContent = 'Located',
                    error => result.textContent = error.code == error.PERMISSION_DENIED ? 'Refused' : error.message);
                </script>
                """.utf8))
        }
        origin = local
        launchOntoRestoredPage(try local.url(), title: "Map")
        let site = app.alerts.buttons[answer].firstMatch
        XCTAssertTrue(site.appears(), "The site's first request needs an answer")
        site.waitForRest()
        site.tap()
        if answer == "Allow" { allowXenonToUseLocation() }
        assertLocation(result)
        let reload = app.webViews.buttons["Reload the map"].firstMatch
        reload.waitForRest()
        awaitFixtureResponse(for: "/") {
            reload.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        assertLocation(result)
    }

    /// iOS asks for Xenon itself once the first site may use the location, unless an earlier test's answer still stands.
    /// The page has no position to show until iOS has an answer.
    private func allowXenonToUseLocation() {
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow While Using App"].firstMatch
        let located = app.webViews.staticTexts["Located"].firstMatch
        XCTAssertTrue(settles { system.exists || located.exists }, "Neither iOS nor the page answered")
        if system.exists { system.tap() }
    }

    private func assertLocation(_ result: String, file: StaticString = #filePath, line: UInt = #line) {
        let answered = app.webViews.staticTexts[result].firstMatch
        XCTAssertTrue(settles { answered.exists || app.alerts.firstMatch.exists }, "The page never heard back",
                      file: file, line: line)
        XCTAssertFalse(app.alerts.firstMatch.exists, "Xenon asked again for a site that has an answer", file: file, line: line)
        XCTAssertTrue(answered.exists, file: file, line: line)
    }

    func testServerSignInAsksAgainAfterAWrongPassword() throws {
        let page = try protectedPage()
        launchOntoRestoredPage(page, title: "Router", commits: false)
        let prompt = try serverSignIn(for: page)
        XCTAssertTrue(prompt.staticTexts["Your password will be sent without encryption."].exists)
        prompt.textFields["User Name"].typeText("reader")
        let password = prompt.secureTextFields["Password"]
        password.tap()
        password.typeText("wrong")
        prompt.buttons["Sign In"].tap()

        XCTAssertTrue(refusal(in: prompt).appears(), "A refused password needs another question")
        XCTAssertEqual(prompt.textFields["User Name"].value as? String, "reader")
        password.tap()
        password.typeText("synthetic")
        prompt.buttons["Sign In"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Router settings"].appears())
        XCTAssertFalse(prompt.exists)
    }

    func testPrivateServerSignInStaysInItsTab() throws {
        let page = try protectedPage()
        openPrivateTab()
        openAddress(page.absoluteString, asks: true)
        let prompt = try serverSignIn(for: page)
        prompt.textFields["User Name"].typeText("reader")
        let password = prompt.secureTextFields["Password"]
        password.tap()
        password.typeText("synthetic")
        prompt.buttons["Sign In"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Router settings"].appears())

        openTab(named: "New Tab")
        openAddress(page.absoluteString, asks: true)
        _ = try serverSignIn(for: page)
    }

    /// Cancel must end the questions even once the server has refused an answer.
    func testCancellingARefusedServerSignInShowsTheServersPage() throws {
        let page = try protectedPage()
        launchOntoRestoredPage(page, title: "Router", commits: false)
        let prompt = try serverSignIn(for: page)
        prompt.textFields["User Name"].typeText("reader")
        prompt.buttons["Sign In"].tap()
        XCTAssertTrue(refusal(in: prompt).appears())
        prompt.buttons["Cancel"].tap()
        XCTAssertTrue(app.webViews.staticTexts["Sign in"].appears(), "Cancel leaves the server's own 401 page")
        XCTAssertFalse(prompt.exists)
    }

    /// A server on the same network answers before the Library sheet has finished closing.
    func testServerSignInAppearsWhenABookmarkClosesTheLibrary() throws {
        let page = try protectedPage(), router = origin
        seedLibrary("-browser.bookmarks.v1", Data("""
            [{"id":"62E01356-D3F5-4CB1-A59B-639339DA3DE5","title":"Router","url":"\(page.absoluteString)","createdAt":720014400}]
            """.utf8))
        // The tab already has a page, so its process is running and the server's question comes back at once.
        _ = try launchOntoReadingFixture()
        let reading = origin
        defer { withExtendedLifetime(reading) {} }
        origin = router
        openPageMenu()
        chooseMenuItem("Library", "Bookmarks")
        let bookmark = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Router, '")).firstMatch
        XCTAssertTrue(bookmark.appears())
        bookmark.waitForRest()
        awaitFixtureResponse(for: page.path, commits: false) { bookmark.tap() }
        let prompt = try serverSignIn(for: page)
        XCTAssertTrue(prompt.buttons["Sign In"].exists)
    }

    /// A page behind HTTP Basic sign-in, as a router's settings are.
    private func protectedPage() throws -> URL {
        let local = try LocalPageFixture(timeout: uiTimeout, credentials: "reader:synthetic") { _ in
            ("text/html", Data("<meta name=viewport content='width=device-width'><title>Router</title><p>Router settings</p>".utf8))
        }
        origin = local
        return try local.url("/settings")
    }

    private func serverSignIn(for page: URL) throws -> XCUIElement {
        let prompt = app.alerts["http://127.0.0.1:\(try XCTUnwrap(page.port))"]
        XCTAssertTrue(prompt.appears(), "The server's sign-in must name its origin")
        return prompt
    }

    private func refusal(in prompt: XCUIElement) -> XCUIElement {
        prompt.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'The user name or password is incorrect.'"))
            .firstMatch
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
