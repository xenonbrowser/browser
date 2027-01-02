#if DEBUG && targetEnvironment(simulator)
import notify
#endif
import os
import UIKit
import XCTest

// Keep the existing ceilings separate from the longer renderer-stall safety guard.
let uiTimeout: TimeInterval = 5
let controlTimeout: TimeInterval = 3
/// An action that creates a tab's web view (Undo of a closed tab, Reopen Closed Tab, a History row with no tab open)
/// launches the page's WebKit process cold. On GitHub-hosted iPad shards (runs 50264160497 and 50313299816) the page
/// had not started its load 6.7–9.1 s after the tap began in any failed attempt, one History pass started at 8.2 s,
/// and earlier hosted runs measured 8–11 s for that launch. A submitted address waits for that process to ask Xenon to
/// allow it: on hosted iPads 2.5–5.8 s after Xenon's load while Xenon was idle (XEN-318, run 50451844598). Saving a
/// Reading List page offline reads it in a new web view, whose page process launches cold too: a hosted iPad spent
/// the whole 5 s on a save that takes 1.2 s locally (XEN-340, run 50481641848). The regression job sets
/// `TEST_RUNNER_XENON_HOSTED`, which xcodebuild passes on as `XENON_HOSTED`, to give these WebKit stages a finite
/// ceiling of their own. Local runs keep the interaction deadline.
let pageStartTimeout: TimeInterval = ProcessInfo.processInfo.environment["XENON_HOSTED"] == nil ? uiTimeout : 15
/// Give the editor time to open before a drag. EdgeToolbarHostedTests covers the
/// half-second decision with timestamped contacts, independent of simulator load.
let toolbarHold: TimeInterval = 1.5
/// A view drawn by a system process that iOS launches when Xenon presents it. UIKit shows nothing until that process
/// answers: in run 51371798845 Xenon asked for Quick Look 0.1 s after the tap, and the process ran its first code 4.4 s
/// after it was launched.
enum SystemView: String {
    case quickLook = "com.apple.quicklook.UIExtension"
    case fontPicker = "com.apple.UIKit.FontPickerUIService"
    case colorPicker = "com.apple.UIKit.ColorPickerUIService"

    /// Xenon has the shared ceiling to ask for the view. Only a process that `action` launched gets the cold-launch
    /// ceiling: one already running says nothing about this request, so the view itself must show under the shared one.
    func shows(_ element: XCUIElement, after action: () -> Void,
               file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let process = XCUIApplication(bundleIdentifier: rawValue)
        func isRunning() -> Bool { ![.unknown, .notRunning].contains(process.state) }
        let startsCold = !isRunning()
        action()
        guard settles({ element.exists || startsCold && isRunning() }) else {
            XCTFail("Xenon did not ask iOS for \(rawValue)", file: file, line: line)
            return false
        }
        // iOS never shows a color picker whose process took too long to start: 3.9 s was too long in run 52015814393.
        // The process keeps running, so the next request shows the picker at once.
        if self == .colorPicker, startsCold, !element.appears() {
            action()
            return element.appears()
        }
        return element.appears(within: pageStartTimeout)
    }
}

/// XCTest's existence and predicate waits look again only after a whole second, so a page or switch that settles a
/// few tenths after the action costs a full second at each step: about 5 s of each walkthrough test in hosted and local
/// runs of SettingsUITests. Look every quarter second under the same ceiling. One look reads the app's tree in about
/// 0.1 s on a loaded runner, so the app still spends most of each interval drawing.
func settles(within ceiling: TimeInterval = uiTimeout, _ met: () throws -> Bool) rethrows -> Bool {
    let deadline = Date.now.addingTimeInterval(ceiling)
    while try !met() {
        guard Date.now < deadline else { return false }
        RunLoop.current.run(until: .now.addingTimeInterval(0.25))
    }
    return true
}

extension XCUIElement {
    /// Check at once, and wait under the shared ceiling only while the control is still arriving.
    func appears(within ceiling: TimeInterval = uiTimeout) -> Bool {
        settles(within: ceiling) { exists }
    }

    /// XCTest's `waitForNonExistence` also looks again only after a whole second: a submenu row or keyboard that
    /// leaves in a few tenths cost a second at every page setup (XEN-336). Look every quarter second instead.
    func disappears(within ceiling: TimeInterval = uiTimeout) -> Bool {
        settles(within: ceiling) { !exists }
    }

    /// Accessibility can expose an animated element with its transition frame.
    func waitForFrame(_ matches: @escaping (CGRect) -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(settles { self.exists && matches(self.frame) },
                      "Layout did not settle for \(self)", file: file, line: line)
    }

    /// XCTest can report the app idle while a control still slides after a keyboard or overlay leaves, then tap
    /// where it was. Read only the frame, a quarter second apart: XCTest's predicate wait read it again only after a
    /// whole second, which every press on the toolbar handle paid before the editor opened. One read says nothing about
    /// movement, and on a loaded iPad one took longer than the ceiling (XEN-966), so the ceiling starts at the second.
    func waitForRest(file: StaticString = #filePath, line: UInt = #line) {
        var previous = frame
        RunLoop.current.run(until: .now.addingTimeInterval(0.25))
        XCTAssertTrue(settles {
            let frame = self.frame
            defer { previous = frame }
            return frame == previous
        }, "\(self) kept moving", file: file, line: line)
    }

    /// The first tap after a fold. iOS still draws the turn once the window has its new size and its controls rest
    /// there, and XCTest then finds no hit point and taps nothing.
    func tapAfterFold(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(settles { self.exists && self.isHittable }, "\(self) could not be tapped after the fold", file: file, line: line)
        tap()
    }

    /// Taps a control in a web page once WebKit has drawn that page. A page reaches the accessibility tree at its
    /// commit, up to a second before WebKit draws it on a hosted iPad, and WebKit drops a touch until then: the link
    /// opened nothing and the field took no focus. The tap goes to the center, since XCTest can return (-1, -1) for a
    /// visible web control in a new window.
    func tapInPage(file: StaticString = #filePath, line: UInt = #line) {
        waitUntilDrawn(file: file, line: line)
        waitForRest(file: file, line: line)
        coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    /// Swipes up on this web page once WebKit has drawn `content`, for the reason at `tapInPage`: a swipe on a page
    /// still blank scrolled nothing, so the toolbars never tucked away (run 51478877487).
    func swipeUp(onceDrawn content: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        content.waitUntilDrawn(file: file, line: line)
        swipeUp()
    }

    /// Xenon reports the drawing, since the display cannot show it: the page being left stays on screen until then, and
    /// its Next button stood exactly where the new page listed Password (XEN-966). A page Xenon has let WebKit show
    /// can already list its controls, so wait from there.
    private func waitUntilDrawn(file: StaticString, line: UInt) {
        let undrawn = XCUIApplication().webViews
            .matching(NSPredicate(format: "identifier IN {'Page.allowed', 'Page.committed'}")).firstMatch
        XCTAssertTrue(settles { self.exists && !undrawn.exists }, "WebKit never drew \(self)", file: file, line: line)
    }

    /// Answers an alert with this button. An alert reaches the accessibility tree while it still opens, and XCTest
    /// then takes it for an interruption and answers it with its other button. After one of iOS's own prompts, use a
    /// key rather than a tap on a page: iOS sent touches to the prompt almost a second after it had gone, until the
    /// display next changed.
    func answerAlert(file: StaticString = #filePath, line: UInt = #line) {
        waitForRest(file: file, line: line)
        tap()
        XCTAssertTrue(disappears(), "The alert stayed after \(self)", file: file, line: line)
    }

    /// Turns a paging scroll view to its next page by dragging across this element's row, or just above `control`
    /// when a drag across the middle would move something else.
    func dragPageLeft(above control: XCUIElement? = nil) { drag(by: -1, across: true, above: control) }

    /// Turns a paging scroll view to its previous page by dragging across this element's row, or just above `control`.
    func dragPageRight(above control: XCUIElement? = nil) { drag(by: 1, across: true, above: control) }

    /// Swipes left from this element for a custom pan that acts on where the touch began, such as a practice
    /// address or a tab in a stack.
    func dragLeft() { drag(by: -1, across: false) }

    /// XCTest's 0.2 s swipe reaches a loaded simulator as two moves, the last delivered with the lift, so a pager or a
    /// custom pan never follows the finger. A drag without a velocity slows down before it lifts, so a pager turns only
    /// if it passed the middle, and a loaded simulator that starts the pan late leaves it short (XEN-390). This real
    /// drag lasts about half a second and still ends in motion.
    private func drag(by direction: CGFloat, across: Bool, above control: XCUIElement? = nil) {
        var center = coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        if let control { center = center.withOffset(CGVector(dx: 0, dy: control.frame.minY - 12 - frame.midY)) }
        let reach: CGFloat = 334
        let start = across ? center.withOffset(CGVector(dx: -direction * reach / 2, dy: 0)) : center
        start.press(forDuration: 0, thenDragTo: start.withOffset(CGVector(dx: direction * reach, dy: 0)),
                    withVelocity: XCUIGestureVelocity(600), thenHoldForDuration: 0)
    }

    /// Turns a native switch row over with one touch and waits for the opposite value.
    /// A tap in the middle can land on the draggable thumb and leave the switch as it was, so press the open end of
    /// the track instead. Holding 0.2 s clears a parent ScrollView's 0.15 s delaysContentTouches timer on loaded
    /// runners where a 0.05 s synthetic tap inside nested scroll views can be dropped. Call it on the row even when
    /// the row is itself exposed as a switch.
    func flipSwitch(file: StaticString = #filePath, line: UInt = #line) {
        let isOn = value as? String == "1"
        switches.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: isOn ? 0.25 : 0.75, dy: 0.5))
            .press(forDuration: 0.2)
        XCTAssertTrue(settles { self.value as? String == (isOn ? "0" : "1") },
                      "\(self) stayed \(isOn ? "on" : "off") after one tap", file: file, line: line)
    }

    /// Leaves a switch row on or off, flipping it only when a saved value left it the other way.
    func setSwitch(on: Bool, file: StaticString = #filePath, line: UInt = #line) {
        if (value as? String == "1") != on { flipSwitch(file: file, line: line) }
    }
}

extension CGRect {
    /// Accessibility frames carry subpixel noise from the window's scale, so a control back in its place matches
    /// its earlier frame within a point, never exactly.
    func matches(_ other: CGRect, within tolerance: CGFloat = 1) -> Bool {
        abs(minX - other.minX) <= tolerance && abs(minY - other.minY) <= tolerance
            && abs(width - other.width) <= tolerance && abs(height - other.height) <= tolerance
    }
}

#if DEBUG && targetEnvironment(simulator)
/// The runner owns the only listener. A launch-specific Darwin notification tells the app to fetch
/// the next argument domain. A unique receipt prevents a previous reset satisfying this wait.
@MainActor
private final class ScenarioChannel {
    let app: XCUIApplication
    private let fixture: LocalPageFixture
    private let endpoint: URL
    private let payload = OSAllocatedUnfairLock<Data?>(initialState: nil)

    init(_ app: XCUIApplication) throws {
        self.app = app
        let path = "/" + UUID().uuidString
        fixture = try LocalPageFixture { [payload] route in
            if route == path, let data = payload.withLock({ $0 }) { return ("application/octet-stream", data) }
            return ("text/plain", Data())
        }
        endpoint = try fixture.url(path)
        app.launchEnvironment["XENON_SCENARIOS"] = endpoint.absoluteString
        app.launchEnvironment["XENON_SCENARIO_ID"] = endpoint.lastPathComponent
    }

    func reset(_ arguments: [String: String]) throws {
        let receipt = UUID().uuidString
        let response = fixture.nextResponse(for: endpoint.path + "/" + receipt)
        let data = try JSONEncoder().encode([receipt: arguments])
        payload.withLock { $0 = data }
        defer { payload.withLock { $0 = nil } }
        try XCTContext.runActivity(named: "Reset Xenon in process") { _ in
            guard notify_post(endpoint.lastPathComponent) == NOTIFY_STATUS_OK,
                  XCTWaiter.wait(for: [response], timeout: pageStartTimeout) == .completed
            else { throw URLError(.timedOut) }
        }
        // A real restart must reconnect the downloads of the most recent successful reset.
        app.launchEnvironment["XENON_SCENARIO_ID"] = receipt
    }
}
#endif

/// Each XCTest instance owns its launch configuration and its loopback server.
/// Configure the scenario before the first access to app (including through an action).
@MainActor
class BrowserUITests: XCTestCase {
    static let fixtureScroll = 320
    /// The buttons of a toolbar nobody edited.
    static let standardButtons = "backForward,handle,share,tabs"
    static let fixtureBarHeight = LocalPageFixture.fixtureBarHeight
    private static var tracedCommits = 0
    var origin: LocalPageFixture?
    private var running: XCUIApplication?
    private var seededPageFixture = false
    private var namesToolbarButtons = false
    private var hinge: NSObject?
    private var arguments = [
        // NSArgumentDomain reads <5b5d> and <7b7d> as Data containing an empty JSON array and object.
        "-browser.profiles.v1": "<7b7d>", "-browser.websiteProfiles.v1": "<7b7d>", "-browser.focusProfile.v1": "",
        "-browser.session.v1": "<5b5d>", "-browser.history.v1": "<5b5d>",
        "-browser.bookmarks.v1": "<5b5d>", "-browser.readingList.v1": "<5b5d>",
        "-browser.unrecordedSites.v1": "<5b5d>", "-xenon.unrecordedSites.lock": "NO",
        "-xenon.privacy.lockHistory": "NO", "-xenon.privacy.excludeAdultSites": "NO",
        "-browser.sites.v1": "<7b7d>", "-browser.shieldExceptions.v1": "<5b5d>", "-browser.preferences.v1": "<7b7d>",
        "-xenon.toolbars.hide": "When scrolling down", "-xenon.toolbars.hide.open": "When scrolling down",
        "-xenon.haptics.strength": "Standard", "-xenon.reader.theme": "auto",
        "-xenon.toolbars.hidden": "Edge Tab", "-xenon.toolbars.width": "22", "-xenon.toolbars.height": "52",
        "-xenon.browserLayout": "Xenon", "-xenon.browserLayout.open": "Xenon",
        "-xenon.site.darkPages": "Off", "-xenon.private.darkPages": "",
        // Keep seasonal snowfall out of unrelated launches, including during Christmas week.
        "-xenon.appearance.christmas": "NO",
        "-xenon.tabs.layout": "Stack", "-xenon.search.suggestions": "NO",
        // Every contextual button shows. The test that edits the choice opts out and leaves its edit behind.
        "-xenon.toolbars.hiddenContextualButtons": "",
        // More is empty. The tests that keep a button in it opt out and leave their edit behind.
        "-xenon.pill.overflow": "",
        // The standard buttons show. The test that edits the toolbar opts out and leaves its edit behind.
        "-xenon.pill.buttons": BrowserUITests.standardButtons,
        "-xenon.address.fillIn": "YES",
        "-xenon.filters.checked": String(Date.distantFuture.timeIntervalSince1970),
        "-xenon.filters.linkRulesChecked": String(Date.distantFuture.timeIntervalSince1970),
        // The test bundle shares the app's marketing version. Ordinary launches have
        // neither an upgrade nor a deferred sheet left by an interrupted preview.
        "-xenon.version": Bundle(for: BrowserUITests.self).object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0",
        "-xenon.highlights.pending": "()", "-xenon.feedback.activeSession": "disabled",
        "-xenon.walkthrough.seen": "YES", "-xenon.notes.owed": "NO", "-xenon.desktop.offerRetired": "YES",
        // Each web view reports when Xenon reached each stage of its navigation, for `trace(_:from:)`.
        "-xenon.navigationTrace": "YES"
    ]

    /// The device turns this way at the first access to `app`, or at once when this test already opened it.
    var orientation = UIDeviceOrientation.landscapeLeft {
        didSet { if running != nil { turnDevice() } }
    }

    /// XCTest waits up to a minute after each turn for the animations of every app in front. The Xenon an earlier test
    /// left can hold one that never reports its end, and then every wait on that process runs out: 60 s of a test that
    /// had not opened Xenon yet (XEN-960). End that process before the turn, unless this test goes on with it.
    private func turnDevice(reusing: Bool = false) {
        // Assigning the orientation the device already has waits just the same. On a Duo it can turn an arriving cover.
        guard XCUIDevice.shared.orientation != orientation else { return }
        if running == nil, !reusing { XCUIApplication().terminate() }
        XCUIDevice.shared.orientation = orientation
        guard running != nil else { return }
        // On a stalled runner XCTest reports Xenon idle in the middle of the turn. `app.frame` and snapshots already
        // give the new layout, while each element's own frame is still tilted with its window (XEN-971).
        let app = app, window = app.windows.firstMatch
        window.waitForFrame { ($0.width > $0.height) == (app.frame.width > app.frame.height) }
        window.waitForRest()
    }

    // Keep setUp and tearDown synchronous. With an async override XCTest cannot stop a failed test in place, so it
    // exits the runner and relaunches it, and on hosted iPads the next test's launch then waited over a minute for
    // testmanagerd to report the app's process ID (XEN-319). XCTest calls both on the main thread.
    nonisolated override func setUpWithError() throws {
        continueAfterFailure = false
    }

    nonisolated override func tearDownWithError() throws {
        // assumeIsolated traps off the main thread, so the test is only used on the main actor.
        nonisolated(unsafe) let test = self
        MainActor.assumeIsolated { test.closeScenario() }
    }

    // The simulator keeps the last orientation. A hosted test retried on it draws a window of a fixed portrait size,
    // which a landscape screen cuts off, and iPadOS does not let the app turn itself back.
    nonisolated override class func tearDown() {
        MainActor.assumeIsolated {
            guard XCUIDevice.shared.orientation != .portrait else { return }
            #if DEBUG && targetEnvironment(simulator)
            // As at `turnDevice`. The next suite can still reuse an app that kept its channel.
            if channel == nil { XCUIApplication().terminate() }
            #endif
            XCUIDevice.shared.orientation = .portrait
        }
        super.tearDown()
    }

    func closeScenario() {
        if let run = testRun, run.failureCount + run.unexpectedExceptionCount > 0 {
            #if DEBUG && targetEnvironment(simulator)
            Self.channel = nil
            Self.failed.insert(name)
            #endif
            // Keep URLs, content and launch arguments out of supplemental diagnostics.
            let state = running.map { String(describing: $0.state) } ?? "not launched"
            let context = XCTAttachment(string: "App \(state), orientation \(XCUIDevice.shared.orientation.rawValue), local fixture \(origin != nil)")
            context.name = "Browser state at failure"
            add(context)
        }
        #if DEBUG && targetEnvironment(simulator)
        // The next test must not go on with an app whose animations XCTest no longer waits for.
        if running?.value(forKey: Self.animationWait) as? Bool == false { Self.channel = nil }
        #endif
        // A failed assertion skips the rest of the test and its `defer`, and the next test needs the Duo closed.
        if let hinge {
            // The next setup would wait for an animation this fold leaves standing, as described at `fold(to:)`.
            running?.terminate()
            // `fold(to:)` waits for a window, and this one has left with its app.
            hinge.setValue(CGFloat.zero, forKey: "angle")
        }
        hinge = nil
        origin = nil
        running = nil
    }

    func configure(_ overrides: [String: String], usingSavedValuesFor keys: [String] = [],
                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(running, "Configure the scenario before opening the app", file: file, line: line)
        XCTAssertFalse(overrides.values.contains { $0.contains(where: \.isNewline) },
                       "XCTest cuts a launch argument at its first line break, and Xenon ignores the rest", file: file, line: line)
        if overrides["-xenon.pill.buttons"] != nil { namesToolbarButtons = true }
        for key in keys { arguments.removeValue(forKey: key) }
        arguments.merge(overrides) { _, value in value }
    }

    /// Opens a Settings page, or My Reports, as the launch ends. Pass `tabs: false` when an empty tab overview behind it
    /// is only setup: closing the last tab by hand takes 9 s of a hosted iPad's 30 s budget (XEN-973), and
    /// TabOverviewHostedTests owns it.
    func launchSettings(_ route: String, tabs: Bool = true, reports: [String] = []) {
        configure(["-xenon.test.initialSettingsRoute": route])
        if !tabs { configure(["-xenon.test.noTabs": "YES"]) }
        if !reports.isEmpty {
            seedLibrary("-xenon.test.reports", Data(reports.joined(separator: "\n").utf8))
        }
    }

    /// Adds a new profile named Work. Pass `inFront` when switching to it is only setup: the first window then opens in
    /// it, as it does after someone closes a window of that profile.
    func launchWithWorkProfile(inFront: Bool = false) {
        orientation = .portrait
        // The standard buttons every launch gets have no Profiles.
        configure(["-xenon.pill.bottom": "NO", "-xenon.pill.overflow": "",
                   "-xenon.pill.buttons": "backForward,handle,share,profiles,tabs"])
        let id = UUID().uuidString
        // A device with one window, and one with several.
        let assignments = inFront ? #""single":"\#(id)","last":"\#(id)""# : ""
        seedLibrary("-browser.profiles.v1", Data("""
            {"ids":["\(id)"],"assignments":{\(assignments)},"removing":[],
             "identities":[{"id":"\(id)","name":"Work","symbol":"briefcase","locked":false}]}
            """.utf8))
        // A profile compiles every filter list the first time it opens, which takes every core while its page loads.
        do {
            let catalog = URL(filePath: #filePath).appending(path: "../../scripts/third-party.json").standardized
            let sources = try JSONDecoder().decode(FilterCatalog.self, from: Data(contentsOf: catalog)).filters
            let off = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, false) })
            let preferences = try PropertyListSerialization.data(
                fromPropertyList: [id: ["xenon.filters.choices": off]], format: .xml, options: 0)
            configure(["-xenon.profilePreferences": String(decoding: preferences, as: UTF8.self).filter { !$0.isNewline }])
        } catch {
            XCTFail("Could not turn off the Work profile's filter lists: \(error)")
        }
    }

    private struct FilterCatalog: Decodable {
        struct Source: Decodable { let id: String }
        let filters: [Source]
    }

    func seedLibrary(_ key: String, _ data: Data) {
        configure([key: "<" + data.map { String(format: "%02x", $0) }.joined() + ">"])
    }

    /// Launches onto `url` as the tab a saved session left in front, and waits for its response. Pass `afterBlankTab`
    /// to restore an empty tab before it, so a tab journey starts with two tabs instead of making one through the
    /// page menu and the address. Pass `commits: false` for a page that waits for an answer before it can commit.
    /// Configure the rest of the scenario first.
    func launchOntoRestoredPage(_ url: URL, title: String, afterBlankTab: Bool = false, commits: Bool = true) {
        // A synthetic page used to set up another interaction can load in a fresh browser.
        // A multi-tab restore, or a test of launch itself, needs a real process start.
        seededPageFixture = !afterBlankTab
        let blank = afterBlankTab ? #"{"title":"New Tab"},"# : ""
        seedLibrary("-browser.session.v1", Data("""
            [\(blank){"title":"\(title)","url":"\(url.absoluteString)","selected":true}]
            """.utf8))
        awaitFixtureResponse(for: url.path.isEmpty ? "/" : url.path, relaunches: true, commits: commits) { _ = app }
    }

    /// Launches onto a page laid out like a mail client: one screen tall, with its messages in a scrolling panel.
    func launchOntoPanelPage() throws {
        let local = try LocalPageFixture.panel(fixed: false)
        origin = local
        launchOntoRestoredPage(try local.url("/"), title: "Inbox")
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Message 1"].appears(), "The panel did not draw")
    }

    #if DEBUG && targetEnvironment(simulator)
    private static var channel: ScenarioChannel?
    private static var failed = Set<String>()

    private func matches(_ selector: Selector) -> Bool {
        // XCTest reports the Swift name. Objective-C selectors for throwing methods also
        // carry an NSError out parameter, e.g. testRestoreAndReturnError:.
        let method = NSStringFromSelector(selector).replacingOccurrences(of: "AndReturnError:", with: "")
        return name.contains(method)
    }

    // Keep the original frame clock for the interactive return from Support.
    private var measuresMotion: Bool {
        arguments["-xenon.fastMotion"] == "NO" || matches(#selector(SettingsUITests.testSwipingBackFromSupportReturnsToLockedTheme))
    }

    private var warmCandidate: Bool {
        let environment = ProcessInfo.processInfo.environment
        // UIKit, SupportStore and the feedback service read these once for the process.
        guard environment["XENON_COLD"] == nil, environment["XENON_COVERAGE"] == nil,
              !Self.failed.contains(name), !measuresMotion,
              // BrowserTab caches this launch default. Never reuse a process across trace modes.
              arguments["-xenon.navigationTrace"] == "YES",
              arguments["-UIPreferredContentSizeCategoryName"] == nil,
              arguments["-xenon.appearance.t3Unlocked"] == nil,
              arguments["-xenon.feedback.preview"] == nil,
              arguments["-xenon.feedback.activeSession"] == "disabled",
              arguments["-xenon.walkthrough.seen"] == "YES", arguments["-xenon.notes.owed"] == "NO",
              arguments["-xenon.version"] != "0.0.0",
              seededPageFixture || arguments["-browser.session.v1"] == "<5b5d>"
        else { return false }
        // These also need the first half of a restart or upgrade to run from a real launch.
        return ![
            #selector(SettingsUITests.testSavedSettingsSurviveColdRelaunch),
            #selector(EdgeToolbarUITests.testExistingTesterCanDismissTheTipAndGiveGeneralFeedbackAfterRelaunch),
            #selector(XenonUITests.testAllowedLocationHoldsAfterAReloadAndARelaunch)
        ].contains { matches($0) }
    }
    #endif

    var app: XCUIApplication {
        if let running { return running }
        #if DEBUG && targetEnvironment(simulator)
        if warmCandidate, let channel = Self.channel, channel.app.state == .runningForeground {
            turnDevice(reusing: true)
            do { try channel.reset(arguments) }
            catch { XCTFail("Could not reset Xenon for the next scenario: \(error)") }
            running = channel.app
            return channel.app
        }
        #endif
        turnDevice()
        let application = XCUIApplication()
        launch(application)
        return application
    }

    private func launch(_ application: XCUIApplication) {
        // NSArgumentDomain takes a value that starts with a dash for the next key and drops the setting, so a negative
        // number goes in as a property list.
        application.launchArguments = arguments.sorted { $0.key < $1.key }
            .flatMap { [$0.key, $0.value.hasPrefix("-") ? "<integer>\($0.value)</integer>" : $0.value] }
        #if DEBUG && targetEnvironment(simulator)
        Self.channel = nil
        application.launchEnvironment.removeValue(forKey: "XENON_SCENARIOS")
        if running == nil, warmCandidate {
            do { Self.channel = try ScenarioChannel(application) }
            catch { XCTFail("Could not start the scenario fixture: \(error)") }
        }
        if !measuresMotion { application.launchArguments += ["-xenon.fastMotion", "YES"] }
        #endif
        // Each launch records the app code it ran under this test's name for the coverage map (XEN-491). Each binary
        // keeps its own file (%m), or one overwrites the other's counters. Continuous mode (%c) keeps the counters on
        // disk, because XCTest ends the app before it could write them on exit.
        if let profiles = ProcessInfo.processInfo.environment["XENON_COVERAGE"] {
            let test = name.filter { !"-[]".contains($0) }.replacingOccurrences(of: " ", with: ".")
            application.launchEnvironment["LLVM_PROFILE_FILE"] = "\(profiles)/\(test).%p.%m%c.profraw"
        }
        // XCTest logs the whole accessibility tree for each query it evaluates in the app, and Xcode mirrors the
        // app's log to a terminal the test run drains. On a loaded runner every query then waited on that terminal
        // with the app's main thread held, long enough to hold back the keyboard a check was waiting for.
        // The unified log keeps every message.
        application.launchEnvironment["OS_ACTIVITY_DT_MODE"] = "NO"
        application.launch()
        // XCTest can report the app idle while SpringBoard's launch zoom is still drawing it at a smaller scale,
        // and a first tap then lands where a control was mid-zoom. Setting the orientation the device already
        // has waits for SpringBoard to go idle, so every later query reads the presented layout.
        XCUIDevice.shared.orientation = XCUIDevice.shared.orientation
        running = application
    }

    func relaunchUsingSavedValue(for key: String, overriding overrides: [String: String] = [:]) throws {
        _ = try XCTUnwrap(arguments.removeValue(forKey: key))
        arguments.merge(overrides) { _, value in value }
        try relaunch()
    }

    /// Keep the same proxy so elements queried before the restart still refer to this application.
    func relaunch() throws {
        let application = try XCTUnwrap(running)
        // An initial route is a one-shot fixture. A restart must exercise ordinary restoration.
        arguments.removeValue(forKey: "-xenon.test.initialSettingsRoute")
        arguments.removeValue(forKey: "-xenon.test.noTabs")
        arguments.removeValue(forKey: "-xenon.test.reports")
        application.terminate()
        launch(application)
    }

    private func ready(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(element.appears(),
                      "Missing \(element)", file: file, line: line)
        return element
    }

    // XCTest reports the application in layout points, but visible descendants in
    // display coordinates. A scaled iPad window can have margins on either axis.
    var windowFrame: CGRect { app.windows.firstMatch.frame }

    /// Keeps a picture of the whole display with the test's results.
    func attachScreenshot(named name: String? = nil, lifetime: XCTAttachment.Lifetime = .keepAlways) {
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = name
        picture.lifetime = lifetime
        add(picture)
    }

    // An app-only capture can be black on a landscape phone. Read the display itself.
    func displayedColor(in region: (CGImage) -> CGRect) -> (red: Int, green: Int, blue: Int)? {
        guard let image = XCUIScreen.main.screenshot().image.cgImage,
              let sample = image.cropping(to: region(image)) else { return nil }
        return try? pixels { context in
            context.interpolationQuality = .high
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }.first
    }

    private var isDuo: Bool {
        ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4"
    }

    private func requireDuo() throws {
        try XCTSkipUnless(isDuo, "Requires the Duo simulator")
    }

    /// The hinge of an iPhone Duo simulator, or nil on any other device. `scripts/test-selection.mjs` finds the tests that
    /// reach this and runs them on a Duo too. A Duo whose hinge cannot move fails the test, so none passes unfolded.
    /// The Duo closes again after the test.
    func simulatorHinge(file: StaticString = #filePath, line: UInt = #line) -> NSObject? {
        guard isDuo else { return nil }
        // XCTest has a hinge API from Xcode 27.3. CI builds this test with 27.2 and runs it on the Duo with 27.3.
        let device = XCUIDevice.shared
        hinge = device.responds(to: NSSelectorFromString("hinge")) ? device.value(forKey: "hinge") as? NSObject : nil
        XCTAssertNotNil(hinge, "This run cannot fold its iPhone Duo. Run it with Xcode 27.3 or later.", file: file, line: line)
        return hinge
    }

    /// Folds the Duo flat at zero and opens it at pi. Call `simulatorHinge()` first.
    ///
    /// A fold takes away the display that timed the system's own animations, such as PencilKit's pens. They then stand
    /// still, and XCTest waited a minute for them before each later touch (run 52015814393). So a test waits for the
    /// element it needs, as it must after any fold.
    ///
    /// Returns once a running app fills the display this leaves on and XCTest measures it there. After the app has its new
    /// layout, XCTest can still read each element at a third of its size and position, so neither a narrower window nor
    /// two equal frames show that the handoff ended.
    ///
    /// Before the first launch the device turns first, so the new scene starts on the display this leaves on.
    func fold(to angle: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        guard let hinge else { return }
        if running == nil { turnDevice() }
        hinge.setValue(angle, forKey: "angle")
        skipAnimationWait()
        guard running != nil else { return }
        // The short side of the cover, or of the inner display, however the Duo is turned.
        let display = angle == .zero ? "cover" : "inner display", expected: CGFloat = angle == .zero ? 466 : 669
        func fills(_ size: CGSize) -> Bool { abs(min(size.width, size.height) - expected) < 1 }
        XCTAssertTrue(settles { largestWindow().map { fills($0.size) } == true },
                      "Xenon's window did not reach the Duo's \(display)", file: file, line: line)
        XCTAssertTrue(settles { fills(windowFrame.size) },
                      "XCTest did not measure Xenon on the Duo's \(display)", file: file, line: line)
    }

    /// Editing can put an auxiliary window first. Read the largest window from one snapshot, since the order can change
    /// between the count and a frame query.
    private func largestWindow() -> CGRect? {
        (try? app.snapshot())?.children.filter { $0.elementType == .window }.map(\.frame)
            .max { $0.width * $0.height < $1.width * $1.height }
    }

    private static let animationWait = "idleAnimationWaitEnabled"

    /// XCTest counts the animations an app starts and ends, and waits a minute after each later touch, key or turn for
    /// one whose end UIKit never reports. Call this before an action that can leave one standing, such as a fold or a
    /// keyboard dismissal (run 52485282428), and wait for each result that follows it. XCTest still waits for the app
    /// to go idle.
    func skipAnimationWait() {
        running?.setValue(false, forKey: Self.animationWait)
    }

    enum DuoPosture { case closed, book, laptop, open }

    /// Set the hinge before the first launch so the new scene starts on the requested display.
    /// closeScenario restores the cover even when XCTest stops at a failed assertion.
    /// This returns while iOS still draws the turn, so make the next tap `tapAfterFold()`.
    func setDuoPosture(_ posture: DuoPosture) throws {
        if hinge == nil {
            try requireDuo()
            _ = try XCTUnwrap(simulatorHinge())
        }
        // Upright on the cover becomes landscape on the inside.
        orientation = posture == .laptop ? .landscapeLeft : .portrait
        fold(to: posture == .closed ? 0 : posture == .open ? .pi : .pi / 2)
        var frame = CGRect.zero
        XCTAssertTrue(settles {
            guard let largest = largestWindow() else { return false }
            frame = largest
            switch posture {
            case .closed: return frame.width < 500 && frame.height > frame.width
            case .book, .open: return frame.width > frame.height && frame.height > 600
            case .laptop: return frame.height > frame.width && frame.width > 600
            }
        }, "Duo did not reach \(posture), largest window \(frame)")
    }

    /// Skips a test of the Duo's cover layout on every other display, and holds the Duo upright by default. `scripts/test-selection.mjs`
    /// finds the tests to run only on a Duo by a skip reason that starts with "Requires the Duo".
    ///
    /// A test that starts on a page launches it from `open`, so it launches upright. Turning Xenon after its launch
    /// costs the turn, and the toolbars are still sliding into place when the next tap lands (XEN-851).
    func requireDuoCover(orientation: UIDeviceOrientation = .portrait, opening open: () throws -> Void = {}) throws {
        try requireDuo()
        self.orientation = orientation
        try open()
        // A half turn keeps the same dimensions, but XCTest can return while the window is still off its origin.
        let expected = orientation.isLandscape ? CGSize(width: 678, height: 466) : CGSize(width: 466, height: 678)
        app.windows.firstMatch.waitForFrame { $0 == CGRect(origin: .zero, size: expected) }
    }

    var windowScale: CGFloat { windowFrame.width / app.frame.width }

    func assertVHMatchesWindow(in page: XCUIElement, zoom: Int, file: StaticString = #filePath,
                                       line: UInt = #line) {
        let measured = page.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'VH '")).firstMatch
        let expected = app.frame.height
        let suffix = " at \(zoom)%"
        // The page measures again after the zoom settles. Look every quarter second, not XCTest's whole second.
        let matched = settles {
            guard measured.exists, measured.label.hasSuffix(suffix) else { return false }
            let raw = measured.label.dropFirst("VH ".count).dropLast(suffix.count)
            guard let vh = Double(raw) else { return false }
            return abs(vh - expected) <= 2
        }
        XCTAssertTrue(matched, "100vh never matched the window's \(expected) points at \(zoom)%", file: file, line: line)
    }

    /// Loads the scrollable fixture in a new private tab and returns its web view.
    func openReadingFixture(path: String = "") throws -> XCUIElement {
        let url = try readingFixture()
        openPrivateTab()
        // A new tab starts with its address focused.
        openAddress(url.absoluteString + path)
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["Long article"].appears())
        return page
    }

    /// Launches onto the scrollable fixture as a regular tab the saved session restores, and returns its web view.
    /// Opening a tab through the page menu and typing its address cost 13 to 16 s of a hosted iPad's 30 s budget
    /// (XEN-400). Use `openReadingFixture` when the page must be private.
    func launchOntoReadingFixture(path: String = "") throws -> XCUIElement {
        launchOntoRestoredPage(try readingFixture().appendingPathComponent(path), title: "Reading fixture")
        let page = app.webViews.firstMatch
        XCTAssertTrue(page.staticTexts["Long article"].appears(), "The article did not draw")
        return page
    }

    /// Taps the toolbar's New Private Tab: the page menu and its Tab Actions submenu cost 5 to 8 s of each hosted
    /// iPad test (XEN-335). Both run the same action on the same pane. A test that names no toolbar buttons gets this
    /// one after the standard four. A test of the toolbars' own layout names its buttons and takes the menu.
    func openPrivateTab() {
        let buttons = "-xenon.pill.buttons"
        if running == nil, !namesToolbarButtons {
            configure([buttons: Self.standardButtons + ",newPrivateTab"])
        }
        guard arguments[buttons]?.split(separator: ",").contains("newPrivateTab") == true else {
            return openTab(named: "New Private Tab")
        }
        ready(app.buttons["New Private Tab"].firstMatch).tap()
        waitForAddressKeyboard()
    }

    /// Opens Reader from the toolbar's Reader button, which the test places, and returns Reader Appearance at rest. The
    /// page menu runs the same action but costs 4 to 5 s of a hosted iPad's 30 s budget (XEN-424).
    /// `testReaderExplainsWhenThePageHasNoArticle` owns that route.
    func openReader() -> XCUIElement {
        let reader = ready(app.buttons["Reader"].firstMatch)
        reader.waitForRest()
        reader.tap()
        let appearance = app.buttons["Reader Appearance"].firstMatch
        XCTAssertTrue(appearance.appears(), "Reader did not open")
        appearance.waitForRest()
        return appearance
    }

    /// A keyboard user's iPad tells the system which shortcuts Xenon handles as Xenon opens. Once an earlier test has
    /// typed on the on-screen keyboard, the simulator opens Xenon without a hardware keyboard, and XCTest attaches one
    /// only with the next key it sends. Until UIKit then registers Xenon's commands, up to a second later, SpringBoard
    /// takes each shortcut it also claims, such as Shift-Command-] (its Command-}) and Command-F, and the key never
    /// reaches Xenon. Find on Page is one of those, so its bar opening proves the registration is in place.
    func awaitKeyboardCommands() {
        let find = app.searchFields["find.searchField"]
        XCTAssertTrue(settles {
            app.typeKey("f", modifierFlags: .command)
            return find.exists
        }, "Xenon never received its keyboard commands")
        app.buttons["find.doneButton"].tap()
        XCTAssertTrue(find.disappears())
    }

    /// Navigate by destination as the sheet height and the visible personalization options vary.
    func openSettingsPage(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let page = app.buttons[name]
        revealSettingsControl(page)
        XCTAssertTrue(page.isHittable, "Settings must offer \(name)", file: file, line: line)
        page.tap()
    }

    /// Scrolls Settings until `control` can be tapped, or only until it is in the list when the test is `reading` its
    /// value. A row partly below the edge already reads, and the extra drag and hit test cost 4 s on a hosted iPad.
    func revealSettingsControl(_ control: XCUIElement, reading: Bool = false,
                               file: StaticString = #filePath, line: UInt = #line) {
        expandSheet(file: file, line: line)
        // Even a slow fling can skip an entire section on a landscape phone.
        let list = app.collectionViews.firstMatch
        for _ in 0..<12 {
            guard !control.exists || !(reading || control.isHittable) else { return }
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.82))
            // Each drag moves the list less than its height, so the control cannot pass the top between two looks,
            // and the farther reach needs fewer drags, each a second or more.
            let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
    }

    /// A drag on a half-height sheet moves the sheet itself. Its accessibility value can lag
    /// the expansion, so wait for the grabber to move up and settle before scrolling the list.
    func expandSheet(file: StaticString = #filePath, line: UInt = #line) {
        let grabber = app.buttons["Sheet Grabber"]
        guard grabber.exists, grabber.value as? String == "Half screen" else { return }
        grabber.waitForRest(file: file, line: line)
        let halfTop = grabber.frame.minY
        grabber.tap()
        grabber.waitForFrame({ $0.minY < halfTop }, file: file, line: line)
        grabber.waitForRest(file: file, line: line)
    }

    // The overview presents its own popover. Only its submenus use the native collection.
    func chooseTabOption(_ name: String) {
        ready(app.buttons["Tab options"]).tap()
        ready(app.buttons[name]).tap()
    }

    /// Taps a page menu button, the pane's own by default, and waits for the menu itself.
    func openPageMenu(_ button: XCUIElement? = nil, file: StaticString = #filePath, line: UInt = #line) {
        tapOpeningMenu(ready(button ?? app.buttons["Xenon menu"], file: file, line: line), named: "The page menu",
                       file: file, line: line)
    }

    /// Opens Connection for the insecure fixture page and picks a tool from its Page Tools.
    func chooseConnectionTool(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        ready(app.buttons["Connection is not secure"].firstMatch, file: file, line: line).tap()
        tapOpeningMenu(ready(app.buttons["Page Tools"], file: file, line: line), named: "Page Tools", file: file, line: line)
        chooseMenuItem(name, file: file, line: line)
    }

    /// Taps `control` and waits for the menu it opens. A lost tap then fails here, naming the menu, with what was on
    /// screen instead, and not later as some missing item.
    @discardableResult
    private func tapOpeningMenu(_ control: XCUIElement, named name: String, replacing row: XCUIElement? = nil,
                                file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let tapped = control.frame
        // The page menu is a list of its own, and any one row may be clipped off a short screen and absent. A submenu
        // takes its parent's place in that list: the `row` that opened it leaves, or stays only as the submenu's
        // header (iPhone), outside any cell.
        let presented: () -> Bool
        if let row {
            presented = { row.disappears() }
        } else {
            let menu = app.collectionViews.element(boundBy: app.collectionViews.count)
            presented = { menu.appears() }
        }
        control.tap()
        guard !presented() else { return true }
        // Frames and counts only: URLs and page content stay out of diagnostics.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let state = XCTAttachment(string: """
            Tapped at \(tapped), now \(control.exists ? "\(control.frame), hittable \(control.isHittable)" : "gone")
            Collection views \(app.collectionViews.count), sheets \(app.sheets.count), alerts \(app.alerts.count), \
            keyboards \(app.keyboards.count), SpringBoard alerts \(springboard.alerts.count)
            """)
        state.name = "\(name) after one tap"
        add(state)
        XCTFail("\(name) never presented after one tap", file: file, line: line)
        return false
    }

    func openSettings() {
        openPageMenu()
        chooseMenuItem("Settings")
        XCTAssertTrue(app.buttons["Done"].appears(within: controlTimeout))
    }

    /// Taps a page menu item, opening the submenus named before it on the way.
    func chooseMenuItem(_ path: String..., file: StaticString = #filePath, line: UInt = #line) {
        for (index, name) in path.enumerated() {
            // A toolbar button behind the menu can have the same label.
            let menu = app.collectionViews.containing(.button, identifier: name).firstMatch
            let item = ready(menu.buttons[name], file: file, line: line)
            // A menu item can exist before the presentation finishes. Only scroll a clipped row, and stop at the first
            // check that finds it tappable: each check reads the app's whole tree, seconds apiece on a loaded runner.
            var hittable = item.isHittable
            for _ in 0..<6 {
                guard !hittable, menu.exists else { break }
                let visible = menu.frame.intersection(app.frame)
                let row = item.frame
                // On a landscape phone the menu can clip a row whose midpoint is still on screen.
                guard !visible.isEmpty, !row.isEmpty, row.maxY > visible.maxY else { break }
                menu.swipeUp(velocity: .slow)
                hittable = item.isHittable
            }
            guard hittable || settles({ item.isHittable }) else {
                return XCTFail("Menu item never became tappable: \(name)", file: file, line: line)
            }
            // An item can report tappable before its menu takes touches. Prove a submenu opened before looking for
            // the next item, so a lost tap fails as itself.
            guard index < path.count - 1 else { return item.tap() }
            let row = menu.cells.containing(.button, identifier: name).firstMatch
            guard tapOpeningMenu(item, named: "The \(name) submenu", replacing: row, file: file, line: line) else {
                return
            }
        }
    }

    func openTab(named title: String) {
        openPageMenu()
        chooseMenuItem("Tab Actions", title)
        waitForAddressKeyboard()
    }

    /// Pass `commits: false` for an address whose page fails instead of committing, or whose script holds its renderer
    /// once it commits: XCTest cannot read that page's web view. Pass `asks: true` for a page whose server asks for a
    /// sign-in first: it cannot commit yet, and the prompt keeps the keyboard up.
    func openAddress(_ address: String, commits: Bool = true, asks: Bool = false) {
        ready(app.textFields.firstMatch).typeText(address)
        // Use the resolved row for fixture setup. The completion test submits Return itself.
        let open = app.buttons[address + ", Open Address"]
        XCTAssertTrue(open.appears(), "The field holds \(app.textFields.firstMatch.value ?? "nothing") after typing \(address)")
        // A slow machine can still be launching WebKit's page process or reading the page's scripts for a new tab,
        // and Xenon holds an address until its blocking rules arrive. Time the request from when the tab can send
        // it, so a failure says whether the tab or the page stalled.
        XCTAssertTrue(app.buttons.matching(identifier: "OpenAddress.ready")[address + ", Open Address"].appears(),
                      "The tab's page process, page scripts or blocking rules were not ready")
        guard let path = URL(string: address)?.path else { return XCTFail("Missing path") }
        awaitFixtureResponse(for: path.isEmpty ? "/" : path, submitsAddress: true,
                             commits: commits && !asks) { open.tap() }
        guard !asks else { return }
        // The page can answer while the address field and the controls are still moving.
        waitForKeyboardDismissal()
    }

    /// Performs `action` and waits for the local fixture to serve `route`, then for WebKit to commit the page. Check
    /// the rendered document only after this, so each stage of a navigation (the request reaching the fixture, Xenon
    /// allowing the response, WebKit committing the document, then the page drawing) has its own ceiling and a
    /// failure says which stage stalled. Pass `createsPage` when the action creates the tab's web view (Undo of a
    /// closed tab, Reopen Closed Tab, a History row with no tab open, a blocked pop-up reopened beside its opener), or
    /// `relaunches` when `action` launches or restarts the app to restore one: WebKit then launches the page's process
    /// at the action, so WebKit starting the page's load is a stage of its own, under the cold-launch ceiling, before
    /// the request is timed. Xenon allows such a navigation before the process can start it: on hosted iPads 3.6–5 s
    /// before (XEN-284), so only WebKit's start ends the stage: a start Xenon reports after the action, so a page
    /// already open beside the new one cannot end it, or the request arriving, which follows the start even when no
    /// web view on screen reports it (a restored page under the tester tip reported none). Pass `submitsAddress` when
    /// `action` submits an address: WebKit's page process asks Xenon to allow it, on hosted iPads 2.5–5.8 s after the
    /// load while Xenon is idle (XEN-321), then Xenon readies the page's scripts before it allows the request, so
    /// WebKit's ask and Xenon's allowance are stages of their own, the ask under the page-process ceiling. Pass
    /// `commits: false` for a response that does not commit a page (a failed load or a background fetch).
    func awaitFixtureResponse(for route: String, createsPage: Bool = false, relaunches: Bool = false,
                              submitsAddress: Bool = false, commits: Bool = true, after action: () throws -> Void,
                              file: StaticString = #filePath, line: UInt = #line) rethrows {
        guard let origin else { return XCTFail("Missing local origin", file: file, line: line) }
        let before = origin.traffic(route)
        let requested = { origin.traffic(route).requests > before.requests }
        let sent = origin.nextResponse(for: route)
        let mark = origin.mark("action for \(route)")
        let acted = ProcessInfo.processInfo.systemUptime
        try action()
        origin.mark("action returned")
        if submitsAddress {
            // A failed load can leave the page before a query sees it, so the request arriving also counts.
            // Check every quarter second under each ceiling so a request arriving in the final second is seen.
            for (stage, ceiling, failure) in [("Page.asked", pageStartTimeout, "WebKit did not ask Xenon to allow"),
                                              ("Page.requested", uiTimeout, "Xenon did not allow")] {
                let reached = page(reaching: stage)
                guard settles(within: ceiling, { requested() || reached.exists }) else {
                    origin.mark("gave up")
                    return XCTFail("\(failure) the navigation. Fixture saw \(trace(origin, from: mark))",
                                   file: file, line: line)
                }
            }
        }
        // A created page's process starts the load only after the address stages, so time it last.
        if createsPage || relaunches, !settles(within: pageStartTimeout, {
            requested() || navigationEvents().contains { $0.event == "started" && $0.at >= acted }
        }) {
            origin.mark("gave up")
            return XCTFail("WebKit did not start the page's load. Fixture saw \(trace(origin, from: mark))",
                           file: file, line: line)
        }
        let result = XCTWaiter.wait(for: [sent], timeout: uiTimeout)
        guard result != .completed else {
            return commits ? awaitCommit(origin, from: mark, file: file, line: line) : ()
        }
        origin.mark("gave up")
        let after = origin.traffic(route)
        // Xenon marks the page once it lets WebKit send the request and again once WebKit starts it, so a missing
        // request names who held it.
        let holder = app.webViews.matching(identifier: "Page.started").firstMatch.exists
            ? "after WebKit started the load"
            : app.webViews.matching(identifier: "Page.requested").firstMatch.exists
            ? "after Xenon allowed the navigation, before WebKit started it"
            : "while Xenon had not allowed the navigation"
        let stage = app.state != .runningForeground ? "the app left the foreground, state \(app.state.rawValue)"
            : after.responses > before.responses ? "the response finished late"
            : after.requests > before.requests ? "the request arrived but its response did not finish"
            : after.unfinished > before.unfinished ? "a connection opened without a complete request " + holder
            : "no request reached the fixture " + holder
        XCTFail("Fixture response \(result.rawValue) for \(route): \(stage). Fixture saw \(trace(origin, from: mark))",
                file: file, line: line)
    }

    /// A web view whose navigation reached `stage` or a later one, in the order BrowserTab marks them.
    func page(reaching stage: String) -> XCUIElement {
        let stages = ["Page.ready", "Page.asked", "Page.requested", "Page.started", "Page.allowed", "Page.committed",
                      "Page.drawn"]
        return app.webViews.matching(NSPredicate(format: "identifier IN %@", Array(stages.drop { $0 != stage })))
            .firstMatch
    }

    /// The fixture's timeline from `mark` with the stages Xenon reports on its web views on the same uptime clock,
    /// so a stalled navigation shows whether WebKit or Xenon held it between the fixture's own events.
    func trace(_ origin: LocalPageFixture, from mark: Int) -> String {
        for (uptime, event) in navigationEvents() { origin.note("Xenon " + event, atUptime: uptime) }
        return origin.trace(from: mark)
    }

    /// The navigation stages each web view on screen reports, at the host uptime Xenon saw each one. One snapshot
    /// reads every web view at the same instant: polled while an action swaps a tab's views, an element bound by
    /// index failed the test when its view left between the count and the read.
    private func navigationEvents() -> [(at: TimeInterval, event: String)] {
        func webViews(in node: XCUIElementSnapshot) -> [XCUIElementSnapshot] {
            (node.elementType == .webView ? [node] : []) + node.children.flatMap(webViews)
        }
        guard let screen = try? app.snapshot() else { return [] }
        return webViews(in: screen).flatMap { view in
            ((view.value as? String)?.split(separator: ";") ?? []).compactMap { entry in
                let parts = entry.split(separator: " ", maxSplits: 1)
                guard parts.count == 2, let uptime = TimeInterval(parts[0]) else { return nil }
                return (uptime, String(parts[1]))
            }
        }
    }

    /// On hosted iPads a page the fixture had answered stayed at 10% progress with no document, so its text never
    /// appeared. Name the stage it stopped at: Xenon prepares the page's scripts before it allows the response.
    private func awaitCommit(_ origin: LocalPageFixture, from mark: Int, file: StaticString, line: UInt) {
        guard !page(reaching: "Page.committed").appears() else {
            origin.mark("committed")
            // The first pages after a simulator boots commit slowest (XEN-315), and a passing test reports no stages,
            // so the result bundle keeps the timeline of the first ten commits each test process waits for here,
            // under the commit stage (XEN-317). Navigations that tests follow without this wait are not counted.
            if Self.tracedCommits < 10 {
                Self.tracedCommits += 1
                XCTContext.runActivity(named: "Committed. Fixture saw \(trace(origin, from: mark))") { _ in }
            }
            return
        }
        origin.mark("gave up")
        XCTFail((app.webViews.matching(identifier: "Page.allowed").firstMatch.exists
                 ? "WebKit did not commit the page Xenon allowed" : "Xenon did not allow the page's response")
                + ". Fixture saw \(trace(origin, from: mark))", file: file, line: line)
    }

    func waitForAddress(_ address: XCUIElement, toEqual value: String) {
        XCTAssertTrue(settles { address.value as? String == value }, "The address never read as expected")
    }

    func waitForAddressKeyboard() {
        XCTAssertTrue(app.keyboards.firstMatch.appears())
    }

    /// Ends address editing with the field's Cancel. Cancel arrives with the rising keyboard, and on a loaded runner
    /// XCTest resolved it while it still slid in, then tapped beside where it settled (XEN-290). Tap it at rest, and
    /// check that editing ended before the keyboard, so a missed tap and a keyboard that stays each say which it was.
    /// The toolbars slide back once the keyboard is gone, so pass the control the test reaches for next.
    func endAddressEditing(resting control: XCUIElement? = nil,
                           file: StaticString = #filePath, line: UInt = #line) {
        let cancel = app.buttons["Cancel"].firstMatch
        // The keyboard can be up before the field has drawn Cancel (XEN-851).
        XCTAssertTrue(cancel.appears(), "Address editing never offered Cancel", file: file, line: line)
        cancel.waitForRest(file: file, line: line)
        cancel.tap()
        XCTAssertTrue(cancel.disappears(), "Cancel did not end address editing",
                      file: file, line: line)
        waitForKeyboardDismissal(resting: control, file: file, line: line)
    }

    /// On iPadOS 27, hiding the keyboard can minimize it offscreen while leaving a zero-height Keyboard element
    /// in the accessibility tree, so accept a keyboard that is gone, empty, or outside the window.
    /// On iPad a form sheet rises with the keyboard and drops back only as it leaves, carrying every control in it.
    /// Pass the control the test reaches for next to wait until it rests too: an editor's field leaves at once, while
    /// the keyboard and the sheet are still moving, and a tap resolved then lands where the control was (XEN-398).
    func waitForKeyboardDismissal(resting control: XCUIElement? = nil,
                                  file: StaticString = #filePath, line: UInt = #line) {
        defer { control?.waitForRest(file: file, line: line) }
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists, !keyboard.disappears(), keyboard.exists else { return }
        let frame = keyboard.frame
        XCTAssertTrue(frame.isEmpty || !frame.intersects(windowFrame),
                      "Keyboard remained on screen at \(frame)", file: file, line: line)
    }

    /// `pending` is a picture on `/saved` that never answers, so that page keeps loading.
    func readingFixture(title: String = "Reading fixture", pending: URL? = nil) throws -> URL {
        // A real, scrollable document exercises WebKit's pan gesture and viewport.
        let html = """
        <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(title)</title><main style="height:400vh;padding-top:20vh">
        <p>Long article</p><p id="height"></p><p id="screen"></p><p id="vhHeight"></p><i id="vh" style="position:absolute;height:100vh"></i></main>
        <script>function measure(){document.getElementById('height').textContent='Viewport '+Math.round(visualViewport.height)
        document.getElementById('screen').textContent='Screen '+Math.round(document.getElementById('vh').offsetHeight-innerHeight)+' at '+Math.round(visualViewport.scale*100)+'%'
        document.getElementById('vhHeight').textContent='VH '+Math.round(document.getElementById('vh').offsetHeight*visualViewport.scale)+' at '+Math.round(visualViewport.scale*100)+'%'}
        if(location.pathname=='/saved'){
          const main=document.querySelector('main');
          main.insertAdjacentHTML('afterbegin','<p>Saved destination</p>\(pending.map { "<img src=\"\($0)\">" } ?? "")');
        }
        \(LocalPageFixture.siteBars)
        if(location.pathname=='/reader-scroll'){
          const main=document.querySelector('main');
          main.insertAdjacentHTML('afterbegin','<article><p>A long paragraph that gives Reader the prose it needs to identify and display the article.</p></article>');
        }
        if(location.pathname=='/safe-area'){
          document.querySelector('meta[name=viewport]').content+=',viewport-fit=cover';
          document.body.style.paddingTop='env(safe-area-inset-top)';
          document.querySelector('main').style.paddingTop='calc(\(Self.fixtureScroll)px + 200px)';
        }
        if(location.pathname=='/reader-scroll'||location.pathname=='/safe-area'||location.pathname=='/pinned'){
          const position=document.createElement('p');
          position.style='position:fixed;top:70px;right:16px';
          document.body.append(position);
          const markPosition=()=>position.textContent='Scroll position '+Math.round(scrollY);
          addEventListener('scroll',markPosition);
          if(location.pathname=='/pinned')markPosition();
          else addEventListener('load',()=>requestAnimationFrame(()=>{
            scrollTo({top:\(Self.fixtureScroll),behavior:'instant'});
            markPosition();
          }),{once:true});
        }
        measure();visualViewport.addEventListener('resize',measure);new ResizeObserver(measure).observe(document.getElementById('vh'))</script>
        """
        let primary = html.replacingOccurrences(of: "<title>\(title)</title>", with: "<title>Primary fixture</title>")
            .replacingOccurrences(of: "Long article", with: "Primary page</p><p><input value='Keep this note'>")
        let origin = try LocalPageFixture(timeout: uiTimeout) { path in
            if path == "/reader-auto" {
                let article = html.replacingOccurrences(of: "<p>Long article</p>", with: LocalPageFixture.readerArticle + "<p>Long article</p>")
                return ("text/html", Data(article.utf8))
            }
            return ("text/html", Data((path == "/primary" ? primary : html).utf8))
        }
        self.origin = origin
        return try origin.url()
    }
}
