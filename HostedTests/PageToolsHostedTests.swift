import AVFoundation
import Combine
import MediaPlayer
import UniformTypeIdentifiers
import UIKit
import WebKit
import XCTest
@testable import Xenon
import XenonCore

final class PageToolsHostedTests: HostedView {
    private let portrait = HostedVariant(size: HostedSize.padPortrait)

    func testDarkPageExplainsTheSitesThemeWithoutSavingAChoice() async throws {
        let site = try LocalPageFixture { _ in
            ("text/html", Data("""
                <!doctype html><meta name=color-scheme content=dark>
                <style id="theme">:root { color-scheme: normal }</style><body>Night sky</body>
                """.utf8))
        }
        let host = try await toolbarBrowser("tabs,handle,darkPage")
        try await host.load(site)
        let window = try host.mount(.browser, variant: portrait)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let original = try XCTUnwrap(tab.currentNavigation)
        let button = try await settledElement("Dark Page", in: window)
        XCTAssertTrue(HostedAccessibility.activate(button))
        try await awaitCondition("Dark Page action on a dark site") { tab.isDarkPage || tab.darkPageNotice != nil }
        XCTAssertNil(host.browser.privacy.site(for: try site.url()).darkPage, "The explanation must not save a choice")
        XCTAssertFalse(tab.isDarkPage)
        XCTAssertEqual(button.accessibilityValue, "This page is already dark")
        try await awaitElement("This page is already dark", in: window)
        try await awaitElement("This website uses its own dark theme. Xenon leaves it unchanged to preserve its original colors.", in: window)
        XCTAssertTrue(tab.currentNavigation === original)
        try await press("Dismiss Dark Page explanation", in: window)
        try await awaitNoElement("This page is already dark", in: window)

        // A rule edit can change the cascade without mutating the DOM.
        let web = try XCTUnwrap(tab.loadedWebView)
        _ = try await web.evaluateJavaScript("document.getElementById('theme').sheet.cssRules[0].style.colorScheme = 'light'")
        try await press("Dark Page", in: window)
        try await awaitCondition("Dark Page action after a stylesheet edit") { tab.isDarkPage || tab.darkPageNotice != nil }
        XCTAssertEqual(host.browser.privacy.site(for: try site.url()).darkPage, true, "The now-light site must be eligible")
    }

    private func page(_ fixture: LocalPageFixture, path: String = "/", privateTab: Bool = false,
                      buttons: String = "tabs,handle,share", more: String = "",
                      prepare: (UserDefaults) -> Void = { _ in }) async throws -> (UIWindow, WKWebView) {
        let host = try await toolbarBrowser(buttons, more: more, prepare: prepare)
        if privateTab { host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false }
        try await host.load(fixture, path: path)
        let window = try host.mount(.browser, variant: portrait)
        let web = try XCTUnwrap(host.browser.tabManager.selectedTab?.loadedWebView)
        try await awaitCondition("Page mounted") { web.window === window && !web.bounds.isEmpty }
        return (window, web)
    }

    private func formResult(privateTab: Bool = false) async throws -> (HostedBrowser, UIWindow, BrowserTab, LocalPageFixture) {
        let site = try LocalPageFixture { _ in
            ("text/html", Data("<form method='post' action='/sent'><input name='q' value='cats'></form>".utf8))
        }
        let host = try await toolbarBrowser(privateTab ? "tabs,handle,share" : "tabs,handle,reload",
                                            more: privateTab ? "reload" : "")
        if privateTab { host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false }
        try await host.load(site)
        let window = try host.mount(.browser, variant: portrait)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let web = try XCTUnwrap(tab.loadedWebView)
        guard await completedNavigation(of: tab, action: {
            web.evaluateJavaScript("document.forms[0].submit()", completionHandler: nil)
        }) else { throw CancellationError() }
        XCTAssertEqual(site.submissions("/sent"), ["POST q=cats"])
        return (host, window, tab, site)
    }

    func testReloadWaitsForConsentBeforeSendingAnotherPost() async throws {
        let (host, window, tab, site) = try await formResult()
        let original = try XCTUnwrap(tab.currentNavigation)
        try await press("Reload", in: window)
        try await awaitCondition("Reload decision or repeated submission") {
            self.accessible("Send Again", in: window) != nil || site.count("/sent") > 1
        }
        XCTAssertEqual(site.count("/sent"), 1, "Reload sent the form before consent")
        guard site.count("/sent") == 1 else { return }
        try await awaitElement("Send this form again?", in: window)
        try await press("Cancel", in: window)
        try await awaitNoElement("Send Again", in: window)
        XCTAssertTrue(tab.currentNavigation === original)
        host.browser.tabManager.perform(.reload, in: tab)
        let send = try await settledElement("Send Again", in: window)
        XCTAssertEqual(site.count("/sent"), 1)
        guard await completedNavigation(of: tab, action: {
            XCTAssertTrue(HostedAccessibility.activate(send))
        }) else { return }
        XCTAssertEqual(site.submissions("/sent"), ["POST q=cats", "POST q=cats"])
        try await awaitNoElement("Send Again", in: window)
    }

    func testPrivateFormDefersSettingsUntilTheNextLoad() async throws {
        let (host, window, tab, site) = try await formResult(privateTab: true)
        let original = try XCTUnwrap(tab.currentNavigation)
        let privacy = host.browser.privacy
        privacy.toggleShields(for: tab)
        await privacy.prepareContentRules()
        XCTAssertTrue(tab.currentNavigation === original, "Shields must not reload a submitted form")
        guard tab.currentNavigation === original else { return }
        let notice = "Changes apply the next time this page loads."
        try await awaitElement(notice, in: window)
        try await press("Dismiss settings notice", in: window)
        try await awaitNoElement(notice, in: window)
        tab.toggleDesktopSite()
        try await awaitElement(notice, in: window)
        XCTAssertTrue(tab.currentNavigation === original)
        XCTAssertNil(accessible("Send Again", in: window))
        try choose("Reload", from: await menu("More Toolbar Buttons", in: window))
        try await press("Cancel", in: window)
        try await awaitNoElement("Send Again", in: window)
        let web = try XCTUnwrap(tab.loadedWebView)
        let refresh = try XCTUnwrap(web.scrollView.refreshControl)
        refresh.sendActions(for: .valueChanged)
        try await awaitElement("Send Again", in: window)
        let next = try site.url("/next")
        await completedNavigation(of: tab) { tab.load(next) }
        try await awaitNoElement("Send Again", in: window)
        XCTAssertEqual(site.count("/sent"), 1)
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
        XCTAssertTrue(host.browser.profile.history.isEmpty)
    }

    func testCopyLinkStaysOnDeviceOnlyInPrivateTabs() async throws {
        let site = try article()
        for isPrivate in [false, true] {
            let (window, web) = try await page(site, privateTab: isPrivate, buttons: "tabs,handle,copyLink")
            let url = try XCTUnwrap(web.url)
            let button = try await settledElement("Copy Link", in: window)
            // UIKit does not expose localOnly after a write. Intercept just the synchronous activation
            // so no test link reaches the system clipboard.
            let board = type(of: UIPasteboard.general)
            let setter = try XCTUnwrap(class_getInstanceMethod(board, #selector(setter: UIPasteboard.url)))
            let writer = try XCTUnwrap(class_getInstanceMethod(board, #selector(UIPasteboard.setItems(_:options:))))
            var copied: URL?
            var localOnly = false
            let setURL: @convention(block) (UIPasteboard, NSURL?) -> Void = { _, value in copied = value as URL? }
            let setItems: @convention(block) (UIPasteboard, NSArray, NSDictionary) -> Void = { _, items, options in
                copied = (items.firstObject as? NSDictionary)?[UTType.url.identifier] as? URL
                localOnly = options[UIPasteboard.OptionsKey.localOnly.rawValue] as? Bool == true
            }
            let urlIMP = imp_implementationWithBlock(setURL)
            let itemsIMP = imp_implementationWithBlock(setItems)
            let originalURL = method_setImplementation(setter, urlIMP)
            let originalItems = method_setImplementation(writer, itemsIMP)
            defer {
                method_setImplementation(setter, originalURL)
                method_setImplementation(writer, originalItems)
                imp_removeBlock(urlIMP)
                imp_removeBlock(itemsIMP)
            }
            XCTAssertTrue(HostedAccessibility.activate(button))
            XCTAssertEqual(copied, url)
            XCTAssertEqual(localOnly, isPrivate)
        }
    }

    func testProgressTicksLeaveTheToolbarAndWebViewAlone() async throws {
        let host = try await toolbarBrowser("tabs,handle,reload")
        try await host.load(article())
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let window = try host.mount(.browser, variant: portrait)
        try await awaitElement("Reload", in: window)
        tab.isLoading = true
        try await awaitElement("Stop loading", in: window)
        try await awaitElement("Loading page", in: window)
        let root = try XCTUnwrap(window.rootViewController?.view)
        func flush() {
            root.setNeedsLayout()
            root.layoutIfNeeded()
        }
        // Drive the same view graph synchronously so other page events cannot enter the sample.
        tab.title = "Before"
        flush()
        let chrome = tab.chromeEvaluations
        let web = tab.webViewUpdates
        for tick in 1...20 {
            tab.estimatedProgress = Double(tick) / 20
            flush()
        }
        XCTAssertEqual(tab.chromeEvaluations - chrome, 0)
        XCTAssertEqual(tab.webViewUpdates - web, 0)
        tab.title = "After"
        flush()
        XCTAssertGreaterThan(tab.chromeEvaluations, chrome)
        XCTAssertGreaterThan(tab.webViewUpdates, web)
    }

    func testAPageStillWaitingToOpenAtTheLaunchDeadlineShowsThatItIsLoading() async throws {
        let clock = CoverClock(expected: nil)
        let host = try await HostedBrowser(in: self, clock: clock)
        let site = try LocalPageFixture { _ in ("text/html", Data("<title>Opened</title><p>Opened</p>".utf8)) }
        let tab = host.browser.tabManager.newTab(url: try site.url("/opened"))
        // Holds the page as a link from another app is held, until the answer below.
        tab.incomingLink = tab.url
        let window = try host.mount(.browser, variant: portrait)
        try await awaitCondition("The launch deadline started") { clock.deadlines.contains(.seconds(3)) }
        clock.advance()
        try await awaitCondition("The launch cover ended") { tab.snapshots.hasDrawn }
        XCTAssertNil(tab.pageError)
        try await awaitElement("Loading page", in: window)
        await completedNavigation(of: tab) { tab.keepIncomingLink() }
        try await awaitNoElement("Loading page", in: window)
        XCTAssertEqual(site.count("/opened"), 1)
    }

    /// WebKit draws white where it has no page, which glares in a dark browser.
    func testATabLeftEmptyInDarkModeStaysDark() async throws {
        let host = try await HostedBrowser(in: self)
        let site = try LocalPageFixture(noContent: "/empty") { _ in ("text/html", Data()) }
        let tab = host.browser.tabManager.newTab(url: try site.url("/empty"))
        let window = try host.mount(.browser, variant: .init(style: .dark))
        try await awaitCondition("The empty reply ended the load") {
            site.count("/empty") == 1 && tab.snapshots.hasDrawn && tab.loadedWebView?.isLoading == false
        }
        XCTAssertNil(tab.pageError)
        // WebKit paints its empty page a few frames after the load ends.
        _ = try await XCTUnwrap(tab.loadedWebView).takeSnapshot(configuration: nil)
        let page = try await windowPixels(window, at: [CGPoint(x: window.bounds.midX, y: window.bounds.midY)])[0]
        XCTAssertLessThan(max(page.red, page.green, page.blue), 60)
    }

    func testShareCleansTheAddressOnlyWhenPressed() async throws {
        let host = try await toolbarBrowser("tabs,handle,share")
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        _ = tab.displayWebView()
        tab.url = try XCTUnwrap(URL(string: "https://example.org/article"))
        let observer = tab.standIn
        let window = try host.mount(.browser, variant: portrait)
        try await awaitElement("Share", in: window)
        XCTAssertEqual(observer.linksCleaned, 0)
        try await press("Share", in: window)
        try await dismissShareSheet(in: window)
        XCTAssertEqual(observer.linksCleaned, 1)
    }

    func testPrivateShareSheetDisappearsOnLock() async throws {
        let host = try await toolbarBrowser("tabs,handle,share")
        await host.browser.privacy.setPrivateLock(true)
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        try await host.load(article())
        let window = try host.mount(.browser, variant: portrait)
        try await press("Share", in: window)
        let sheet = try await presentedController(UIActivityViewController.self, in: window)
        defer { sheet.dismiss(animated: false) }
        XCTAssertFalse(sheet.view.isHidden)

        host.browser.noteBackgrounding()
        XCTAssertTrue(host.browser.privacy.isLocked(tab))
        XCTAssertTrue(sheet.view.isHidden || sheet.view.window == nil, "Private share sheet visible at backgrounding")
        host.browser.returnToForeground()
        try await commitDisplay(of: window)
        XCTAssertNil(sheet.presentingViewController, "Share sheet still presented over the private lock")
        try await awaitElement("Private Browsing Is Locked", in: window)
    }

    func testConnectionSharesThePageWhenThePageMenuHidesShare() async throws {
        let host = try await toolbarBrowser("tabs") { $0.set("share", forKey: "xenon.menu.hidden") }
        await host.browser.privacy.setPrivateLock(true)
        let other = host.browser.tabManager.newTab(isPrivate: true, select: false)
        try await host.load(article())
        let window = try host.mount(.browser, variant: portrait)
        let actions = try await menu("Xenon menu", in: window)
        XCTAssertFalse(actions.contains { $0.title == "Share" })
        try await press("Connection is not secure", in: window)
        try choose("Share", from: await menu("Page Tools", in: window))
        let sheet = try await presentedController(UIActivityViewController.self, in: window)
        host.browser.noteBackgrounding()
        host.browser.returnToForeground()
        XCTAssertTrue(host.browser.privacy.isLocked(other))
        XCTAssertIdentical(sheet.view.window, window, "Locking another tab dismissed the regular share")
        XCTAssertFalse(sheet.view.isHidden)
        try await dismissShareSheet(in: window)
        try await awaitNoElement("Page Tools", in: window)
    }

    private func screenshot(in window: UIWindow) async throws {
        try choose("Full Page Screenshot", from: await menu("Xenon menu", in: window, submenu: "More Page Tools"))
    }

    func testScreenshotOfAPanelPageExplainsTheVisibleAreaBeforeSharing() async throws {
        // The fixture freezes the panel height on load. Give it the final browser viewport first.
        let host = try await toolbarBrowser()
        let window = try host.mount(.browser, variant: portrait)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let fixture = try LocalPageFixture.panel(fixed: true)
        defer { withExtendedLifetime(fixture) {} }
        await host.browser.privacy.prepareContentRules()
        let url = try fixture.url()
        await completedNavigation(of: tab) { tab.load(url) }
        let web = try XCTUnwrap(tab.loadedWebView)
        try await awaitCondition("WebKit installed the panel in the browser") {
            web.window === window && self.panelScroller(in: web.scrollView) != nil
        }
        try await settledElement("Xenon menu", in: window)
        try await screenshot(in: window)
        try await answer("Share", in: window) { XCTAssertEqual($0.title, "Only the visible area was captured") }
        try await dismissShareSheet(in: window)
    }

    func testScreenshotOfAPanelPageSharesItAndKeepsThePlaceInThePanel() async throws {
        let (window, web) = try await page(.panel(fixed: false))
        let offset = "document.querySelector('main').scrollTop"
        _ = try await web.evaluateJavaScript("\(offset) = 600")
        let before = try await web.evaluateJavaScript(offset) as? Int
        XCTAssertEqual(before, 600)
        try await screenshot(in: window)
        try await dismissShareSheet(in: window)
        let after = try await web.evaluateJavaScript(offset) as? Int
        XCTAssertEqual(after, before)
    }

    func testToolbarScreenshotWaitsForAPageAndOpensTheShareSheet() async throws {
        let host = try await toolbarBrowser("tabs,newPrivateTab,fullPageScreenshot,printPage,exportPDF,markup,listen")
        let window = try host.mount(.browser, variant: portrait)
        func checkTools(disabled: Bool) async throws {
            for name in ["Full Page Screenshot", "Print", "Export PDF", "Markup", "Listen to Page"] {
                try await control(name, in: window, matching: { $0.accessibilityTraits.contains(.notEnabled) == disabled })
            }
        }
        try await checkTools(disabled: true)
        host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false
        try await host.load(article(), path: "/reader-auto")
        try await checkTools(disabled: false)
        try await press("Full Page Screenshot", in: window)
        try await dismissShareSheet(in: window)
    }

    private func listen(in window: UIWindow) async throws {
        try choose("Listen to Page", from: await menu("Xenon menu", in: window, submenu: "More Page Tools"))
    }

    // Hold speech until the test delivers the delegate event, independent of installed voices.
    private final class HeldSpeech: AVSpeechSynthesizer {
        private(set) var utterance: AVSpeechUtterance?
        private(set) var speechPaused = false

        override func speak(_ utterance: AVSpeechUtterance) { self.utterance = utterance }
        override func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
            guard utterance != nil, !speechPaused else { return false }
            speechPaused = true
            return true
        }
        override func continueSpeaking() -> Bool {
            guard speechPaused else { return false }
            speechPaused = false
            return true
        }
        override func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
            speechPaused = false
            defer { utterance = nil }
            return utterance != nil
        }
    }

    private func postAudioEvent(_ name: Notification.Name, _ info: [String: UInt]) async {
        await Task.detached {
            XCTAssertFalse(Thread.isMainThread)
            NotificationCenter.default.post(name: name, object: AVAudioSession.sharedInstance(), userInfo: info)
        }.value
        // Drain the delivery enqueued by the notification before inspecting playback.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func postInterruption(_ type: AVAudioSession.InterruptionType,
                                  options: AVAudioSession.InterruptionOptions = []) async {
        await postAudioEvent(AVAudioSession.interruptionNotification, [
            AVAudioSessionInterruptionTypeKey: type.rawValue,
            AVAudioSessionInterruptionOptionKey: options.rawValue
        ])
    }

    private func postRouteChange(_ reason: AVAudioSession.RouteChangeReason) async {
        await postAudioEvent(AVAudioSession.routeChangeNotification, [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
    }

    private func playArticle(_ speech: SpokenArticle, in fixture: HostedBrowser? = nil) async throws {
        let host: HostedBrowser
        if let fixture { host = fixture } else { host = try await toolbarBrowser() }
        // Resume checks the source tab's live window, which the scene owns during playback.
        addTeardownBlock { @MainActor in withExtendedLifetime(host) {} }
        host.defaults.set(AVSpeechSynthesisVoice.systemVoice, forKey: AVSpeechSynthesisVoice.readingVoiceKey)
        try await host.load(article(), path: "/reader-auto")
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        await speech.play(tab)
        XCTAssertEqual(speech.tabID, tab.id)
    }

    private func frenchArticle() async throws -> (HostedBrowser, BrowserTab) {
        let paragraph = "Le chemin suit la rivière depuis le pont, passe devant le vieux moulin et monte vers les collines. "
        let fixture = try LocalPageFixture { _ in
            ("text/html; charset=utf-8", Data("""
                <title>Au fil de la rivière</title><article>\(String(repeating: "<p>\(paragraph)</p>", count: 6))</article>
                """.utf8))
        }
        let host = try await toolbarBrowser { $0.set(true, forKey: "xenon.listen.voiceTipConsidered") }
        try await host.load(fixture)
        return (host, try XCTUnwrap(host.browser.tabManager.selectedTab))
    }

    func testListenReadsAnArticleWithAVoiceForItsLanguage() async throws {
        let (host, tab) = try await frenchArticle()
        defer { withExtendedLifetime(host) {} }
        let voice = HeldSpeech()
        let speech = SpokenArticle(makeVoice: { voice })
        defer { speech.stop() }
        await speech.play(tab)
        let utterance = try XCTUnwrap(voice.utterance)
        XCTAssertEqual(utterance.voice?.language.prefix(2), "fr")
    }

    func testListenReadsATranslatedReaderInTheLanguageItShows() async throws {
        simulateTranslation()
        let (host, tab) = try await frenchArticle()
        let window = try host.mount(.browser, variant: portrait)
        tab.reader.toggleReader()
        try await awaitElement("Reader Appearance", in: window)
        try await awaitCondition("Reader ready") { !tab.reader.changingReader }
        tab.translator.toggleTranslation()
        try await awaitCondition("Reader translated") { tab.translator.isTranslated }
        let voice = HeldSpeech()
        let speech = SpokenArticle(makeVoice: { voice })
        defer { speech.stop() }
        await speech.play(tab)
        let utterance = try XCTUnwrap(voice.utterance)
        XCTAssertTrue(utterance.speechString.contains("Traduit : Le chemin"), utterance.speechString)
        // The simulated translation keeps the French words, so only the language translated into can choose English.
        XCTAssertEqual(utterance.voice?.language.prefix(2), "en")
    }

    private func observePausesOnMain(_ speech: SpokenArticle) -> AnyCancellable {
        speech.$paused.dropFirst().sink { @Sendable _ in
            XCTAssertTrue(Thread.isMainThread, "Listening state changed off main")
        }
    }

    func testProfileLockStopsTheReadingBeforeTheLockViewAppears() async throws {
        let host = try await HostedBrowser(in: self, authenticateOwner: { _ in true })
        let current = host.profiles.identity(nil)
        var protected = current
        protected.locked = true
        let saved = await host.profiles.save(protected, replacing: current, in: "single")
        XCTAssertTrue(saved)
        let speech = SpokenArticle.shared
        defer { speech.stop() }
        try await playArticle(speech, in: host)
        let center = MPNowPlayingInfoCenter.default()
        XCTAssertNotNil(center.nowPlayingInfo)
        let other = await host.profiles.select(nil, in: "other")
        XCTAssertNotNil(other)
        XCTAssertFalse(host.profiles.isLocked("other"))
        host.profiles.background("other")
        XCTAssertTrue(host.profiles.isLocked("other"))
        XCTAssertNotNil(speech.tabID, "Another window must not interrupt this reading")
        host.profiles.background("single")
        XCTAssertTrue(host.profiles.isLocked("single"))
        XCTAssertNil(speech.tabID, "The profile locked but the article is still playing")
        XCTAssertNil(center.nowPlayingInfo)
        XCTAssertFalse(MPRemoteCommandCenter.shared().playCommand.isEnabled)
        XCTAssertFalse(MPRemoteCommandCenter.shared().togglePlayPauseCommand.isEnabled)
    }

    func testAQueuedPlayCannotResumeALockedPage() async throws {
        let host = try await HostedBrowser(in: self)
        await host.browser.privacy.setPrivateLock(true)
        host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false
        let voice = HeldSpeech()
        let speech = SpokenArticle(makeVoice: { voice })
        defer { speech.stop() }
        try await playArticle(speech, in: host)
        speech.pause()
        XCTAssertTrue(voice.speechPaused)
        host.browser.privacy.relock()
        speech.resume()
        XCTAssertNil(voice.utterance, "Play resumed a private reading after relock")
        XCTAssertNil(MPNowPlayingInfoCenter.default().nowPlayingInfo)
    }

    func testBackgroundInterruptionPausesAndResumesSpeechOnMain() async throws {
        let speech = SpokenArticle(makeVoice: { HeldSpeech() })
        defer { speech.stop() }
        try await playArticle(speech)
        let changes = observePausesOnMain(speech)
        defer { changes.cancel() }
        await postInterruption(.began)
        try await awaitCondition("Interrupted article paused") { speech.paused }
        await postInterruption(.ended, options: .shouldResume)
        try await awaitCondition("Interrupted article resumed") { !speech.paused && speech.tabID != nil }
    }

    func testHeadphoneDisconnectPausesInPlaceUntilPlay() async throws {
        let voice = HeldSpeech()
        let speech = SpokenArticle(makeVoice: { voice })
        defer { speech.stop() }
        try await playArticle(speech)
        let utterance = try XCTUnwrap(voice.utterance)
        let changes = observePausesOnMain(speech)
        defer { changes.cancel() }
        let center = MPNowPlayingInfoCenter.default()
        await postRouteChange(.categoryChange)
        XCTAssertFalse(speech.paused)
        await postRouteChange(.oldDeviceUnavailable)
        XCTAssertTrue(speech.paused, "Article kept playing after headphones disconnected")
        XCTAssertTrue(voice.speechPaused)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        await postRouteChange(.newDeviceAvailable)
        XCTAssertTrue(speech.paused)
        speech.resume()
        XCTAssertFalse(voice.speechPaused)
        XCTAssertTrue(voice.utterance === utterance)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
    }

    func testHeadphoneDisconnectCancelsInterruptionResume() async throws {
        let speech = SpokenArticle(makeVoice: { HeldSpeech() })
        defer { speech.stop() }
        try await playArticle(speech)
        await postInterruption(.began)
        XCTAssertTrue(speech.paused)
        await postRouteChange(.oldDeviceUnavailable)
        await postInterruption(.ended, options: .shouldResume)
        XCTAssertTrue(speech.paused, "Interruption resumed speech on the speaker")
    }

    func testRemoteCommandsBelongOnlyToTheActiveArticle() async throws {
        let center = MPRemoteCommandCenter.shared()
        let commands = [center.playCommand, center.pauseCommand, center.stopCommand]
        let speech = SpokenArticle(makeVoice: { HeldSpeech() })
        defer { speech.stop() }
        try await playArticle(speech)
        XCTAssertTrue(commands.allSatisfy(\.isEnabled))
        speech.pause()
        XCTAssertTrue(speech.paused)
        XCTAssertTrue(commands.allSatisfy(\.isEnabled))
        speech.stop()
        XCTAssertFalse(commands.contains(where: \.isEnabled), "Stopped speech still owns media commands")
    }

    private func preview(_ speech: SpokenArticle) throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        speech.preview(nil, haptics: BrowserHaptics(defaults: fixture.defaults))
        XCTAssertTrue(speech.previewing)
    }

    func testInterruptionStopsTheFirstVoicePreview() async throws {
        let voice = HeldSpeech()
        let speech = SpokenArticle(makeVoice: { voice })
        defer { speech.stop() }
        try preview(speech)
        XCTAssertNotNil(voice.utterance)
        await postInterruption(.began)
        XCTAssertFalse(speech.previewing, "First preview ignored the interruption")
        XCTAssertNil(voice.utterance)
    }

    func testHeadphoneDisconnectStopsVoicePreview() async throws {
        let voice = HeldSpeech()
        let speech = SpokenArticle(makeVoice: { voice })
        defer { speech.stop() }
        try preview(speech)
        await postRouteChange(.newDeviceAvailable)
        XCTAssertNotNil(voice.utterance)
        await postRouteChange(.oldDeviceUnavailable)
        XCTAssertFalse(speech.previewing)
        XCTAssertNil(voice.utterance)
    }

    func testSpeechCancellationClearsTheCurrentPreview() async throws {
        let voice = HeldSpeech()
        let speech = SpokenArticle(makeVoice: { voice })
        defer { speech.stop() }
        try preview(speech)
        let utterance = try XCTUnwrap(voice.utterance)
        try XCTUnwrap(voice.delegate?.speechSynthesizer?(voice, didCancel: utterance),
                      "Speech cancellation was not handled")
        try await awaitCondition("Cancelled preview stopped") { !speech.previewing }
        XCTAssertNil(voice.utterance)
    }

    func testReaderAndListeningShareTheSideToolbar() async throws {
        let (window, web) = try await page(article(), path: "/reader-auto", privateTab: true, more: "reader") {
            $0.set(true, forKey: "xenon.listen.voiceTipConsidered")
        }
        defer { SpokenArticle.shared.stop() }
        try choose("Show Reader", from: await menu("Xenon menu", in: window))
        try await control("Hide Reader", in: window, matching: { self.isHittable($0, in: window) })
        let tab = try XCTUnwrap(web.uiDelegate as? BrowserTab)
        let reader = try XCTUnwrap(tab.reader.webView)
        let content = try await reader.evaluateJavaScript("document.body.innerText") as? String
        XCTAssertTrue(try XCTUnwrap(content).contains("3 min read"))
        // Listen must use the displayed article even if the original page has changed.
        _ = try await web.evaluateJavaScript("document.body.replaceChildren()")
        try await listen(in: window)
        for name in ["Pause Listening", "Reader Appearance"] {
            try await control(name, in: window, matching: { self.isHittable($0, in: window) })
        }
        try await press("Stop Listening", in: window)
        try await press("Reader Appearance", in: window)
        try await awaitElement("Sepia", in: window)
        try await control("Increase text size", in: window, matching: { self.isHittable($0, in: window) })
    }

    func testFindOnPageSearchesTheDisplayedReader() async throws {
        let (window, web) = try await page(article(), path: "/reader-auto")
        let tab = try XCTUnwrap(web.uiDelegate as? BrowserTab)
        try choose("Show Reader", from: await menu("Xenon menu", in: window))
        try await awaitElement("Reader Appearance", in: window)
        let reader = try XCTUnwrap(tab.reader.webView)
        defer { reader.findInteraction?.dismissFindNavigator() }
        tab.findOnPage()
        try await awaitCondition("Find opened on the Reader article") {
            reader.findInteraction?.isFindNavigatorVisible == true
        }
        XCTAssertFalse(web.findInteraction?.isFindNavigatorVisible == true)
    }

    func testListenRetryClearsTheUnavailableNoticeOnTheSamePage() async throws {
        let fixture = try LocalPageFixture { _ in
            ("text/html", Data("""
                <main><button onclick="this.replaceWith(document.querySelector('template').content)">Show article</button>
                <template>\(LocalPageFixture.readerArticle)</template></main>
                """.utf8))
        }
        let (window, web) = try await page(fixture) {
            $0.set(true, forKey: "xenon.listen.voiceTipConsidered")
            $0.set(-1, forKey: "xenon.notifications.reader.seconds")
        }
        defer { SpokenArticle.shared.stop() }
        try await listen(in: window)
        let notice = "Dismiss Reader notice"
        try await awaitElement(notice, in: window)
        _ = try await web.evaluateJavaScript("document.querySelector('button').click()")
        XCTAssertNotNil(accessible(notice, in: window))
        try await listen(in: window)
        try await awaitElement("Stop Listening", in: window)
        try await awaitNoElement(notice, in: window)
        try await press("Stop Listening", in: window)
    }

    // The side toolbar appears before the page's top edge starts sliding up to the status band, and
    // that slide moves the page with it. Scroll once the edge rests there, then let the document
    // report the position after the next paint.
    private func scrollArticle(in web: WKWebView) async throws {
        let host = try XCTUnwrap(web.superview as? BrowserWebView.PageHost)
        try await awaitCondition("Page at rest below the status band") {
            !host.sliding && web.scrollView.contentInset.top == web.window?.safeAreaInsets.top
        }
        let offset = try await underHostCeiling("Article scroll position") {
            try await web.callAsyncJavaScript("""
                await new Promise(requestAnimationFrame);
                scrollTo({ top: 320, behavior: 'instant' });
                await new Promise(requestAnimationFrame);
                return Math.round(scrollY);
                """, contentWorld: .page) as? Int
        }
        XCTAssertEqual(try XCTUnwrap(offset), 320)
    }

    func testLeavingReaderRestoresTheOriginalPageScrollPosition() async throws {
        let fixture = try LocalPageFixture { _ in
            ("text/html", Data("""
                <title>Following the river</title>
                <meta name="viewport" content="width=device-width"><main style="height:400vh">
                \(LocalPageFixture.readerArticle)</main>
                <script>
                const original = document.body;
                new MutationObserver(() => {
                  window.observedBody = document.body === original;
                  const heading = document.querySelector('body > header h1');
                  if (heading) heading.replaceWith('Changed by page');
                }).observe(document.documentElement, {childList:true, attributes:true, subtree:true});
                </script>
                """.utf8))
        }
        let (window, web) = try await page(fixture, privateTab: true)
        try await settledElement("Xenon menu", in: window)
        try await scrollArticle(in: web)
        try choose("Show Reader", from: await menu("Xenon menu", in: window))
        try await awaitElement("Reader Appearance", in: window)
        // Force delivery even when Reader made no mutations in the original document.
        _ = try await web.evaluateJavaScript("document.body.dataset.check = 'reading'")
        let unchanged = try await web.evaluateJavaScript("window.observedBody") as? Bool
        XCTAssertEqual(unchanged, true, "The live page observer saw Reader replace the original body")
        let host = try XCTUnwrap(web.superview)
        let hit = host.hitTest(CGPoint(x: host.bounds.midX, y: host.bounds.midY), with: nil)
        let reader = try XCTUnwrap(host.subviews.compactMap { $0 as? WKWebView }.first { hit?.isDescendant(of: $0) == true })
        let intact = try await reader.evaluateJavaScript("!!document.querySelector('body > header h1')") as? Bool
        XCTAssertEqual(intact, true, "The page observer changed the displayed Reader headline")
        XCTAssertFalse(reader.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertTrue(reader.configuration.websiteDataStore === web.configuration.websiteDataStore)
        XCTAssertFalse(reader.configuration.websiteDataStore.isPersistent)
        try await press("Hide Reader", in: window)
        try await awaitNoElement("Hide Reader", in: window)
        try await awaitNoElement("Reader Appearance", in: window)
        try await commitDisplay(of: window)
        let restored = try await web.evaluateJavaScript("scrollY") as? Int
        XCTAssertEqual(restored, 320)
        XCTAssertEqual(fixture.count("/"), 1)
    }

    private func simulateTranslation() {
        let key = "xenon.translation.simulated"
        let previous = UserDefaults.standard.object(forKey: key) as? Bool
        addTeardownBlock { UserDefaults.standard.set(previous, forKey: key) }
        UserDefaults.standard.set(true, forKey: key)
    }

    func testTranslationFailureLeavesThePageAndFormAvailable() async throws {
        simulateTranslation()
        let fixture = try LocalPageFixture { _ in
            ("text/html", Data("<main style='padding:100px'><input aria-label='Fixture note' value='Keep this note'></main>".utf8))
        }
        let (window, web) = try await page(fixture, privateTab: true)
        func checkForm() async throws {
            let value = try await web.evaluateJavaScript("""
                var field = document.querySelector('input'), box = field.getBoundingClientRect();
                document.elementFromPoint(box.x + 5, box.y + 5) === field && field.value
                """)
            XCTAssertEqual(value as? String, "Keep this note")
        }
        try await checkForm()
        let actions = try await menu("Xenon menu", in: window)
        let translate = try XCTUnwrap(actions.first { $0.title.hasPrefix("Translate to ") })
        try choose(translate.title, from: actions)
        try await awaitElement("Couldn’t translate page", in: window)
        try await awaitElement("Retry Translation", in: window)
        try await checkForm()
    }

    func testTranslationDoesNotReadHiddenOrBackgroundPages() async throws {
        let host = try await HostedBrowser(in: self)
        try await host.load(article())
        let tabs = host.browser.tabManager
        let tab = try XCTUnwrap(tabs.selectedTab)
        let web = try XCTUnwrap(tab.loadedWebView)
        // Empty content ends each attempt immediately, even in the polling implementation.
        _ = try await web.evaluateJavaScript("""
            globalThis.reads = 0;
            globalThis.__xenonTranslation = { take() { reads++; return []; }, stop() {} };
            void 0
            """, contentWorld: .defaultClient)
        func attempt() async throws -> Int? {
            if tab.translator.translation.request == nil { tab.translator.toggleTranslation() }
            let request = try XCTUnwrap(tab.translator.translation.request)
            await tab.translator.simulateTranslation(request: request)
            await tab.translator.translationCleanup?.value
            return try await web.evaluateJavaScript("reads", contentWorld: .defaultClient) as? Int
        }
        tabs.newTab()
        let hidden = try await attempt()
        XCTAssertEqual(hidden, 0)
        tabs.select(tab)
        host.browser.noteBackgrounding()
        let background = try await attempt()
        XCTAssertEqual(background, 0)
        host.browser.returnToForeground()
        let active = try await attempt()
        XCTAssertEqual(active, 1)
    }

    func testShowOriginalRestoresATranslatedPageFromTheSideToolbar() async throws {
        simulateTranslation()
        let host = try await toolbarBrowser("tabs,handle,translate,share")
        try await host.load(article())
        let window = try host.mount(.browser, variant: portrait)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let web = try XCTUnwrap(tab.loadedWebView)
        try await press("Translate", in: window)
        try await awaitElement("Dismiss Translation notice", in: window)
        let translated = try await web.evaluateJavaScript("document.querySelector('main').innerText")
        XCTAssertEqual(translated as? String, "Traduit : Long article")
        let added = try await underHostCeiling("New text translated") {
            try await web.callAsyncJavaScript("""
                const text = document.createTextNode('New chapter');
                const translated = new Promise(resolve => {
                  const observer = new MutationObserver(() => {
                    observer.disconnect();
                    resolve(text.data);
                  });
                  observer.observe(text, { characterData: true });
                });
                document.body.append(text);
                return await translated;
                """, contentWorld: .page) as? String
        }
        XCTAssertEqual(added, "Traduit : New chapter")
        try await press("Dismiss Translation notice", in: window)
        try await awaitNoElement("Dismiss Translation notice", in: window)
        try await awaitElement("Show Original", in: window)
        XCTAssertNil(accessible("Translate", in: window))
        try await press("Show Original", in: window)
        try await awaitNoElement("Show Original", in: window)
        try await awaitElement("Translate", in: window)
        await tab.translator.translationCleanup?.value
        let original = try await web.evaluateJavaScript("document.querySelector('main').innerText")
        XCTAssertEqual(original as? String, "Long article")
    }

    func testOfflineCopiesPreserveThePageEncoding() async throws {
        let host = try await HostedBrowser(in: self)
        let browser = host.browser
        let articles = browser.profile.articles
        let cases: [(header: String?, markup: String, bytes: [UInt8], expected: String)] = [
            ("ISO-8859-1", "<meta charset=utf-8>", [0x80, 0xE9], "€é"),
            (nil, "<META CHARSET = 'ISO-8859-1'>", [0x80, 0xE9], "€é"),
            ("windows-1251", "", [0xCC, 0xE8, 0xF0], "Мир"),
            (nil, #"<meta http-equiv="Content-Type" content="text/html; charset=windows-1251">"#, [0xCC, 0xE8, 0xF0], "Мир"),
            ("Shift_JIS", "", [0x93, 0xFA, 0x96, 0x7B], "日本"),
            (nil, "<meta charset=Shift_JIS>", [0x93, 0xFA, 0x96, 0x7B], "日本"),
            ("windows-1251", "\u{FEFF}", Array("café".utf8), "café"),
            ("utf-8", "", [65, 0xFF, 66], "A�B"),
            ("unknown-charset", "", Array("café".utf8), "café"),
            (nil, String(repeating: " ", count: 1024) + "<meta charset=windows-1251>", Array("café".utf8), "café")
        ]
        for (index, sample) in cases.enumerated() {
            let site = try LocalPageFixture { _ in
                let type = "text/html" + (sample.header.map { "; charset=\($0)" } ?? "")
                return (type, Data((sample.markup + "<p>").utf8) + sample.bytes + Data("</p>".utf8))
            }
            let page = Bookmark(title: "Article", url: try site.url())
            browser.profile.readingList = [page]
            await articles.save(page, for: browser)
            withExtendedLifetime(site) {}
            let saved = try XCTUnwrap(browser.profile.readingList.first)
            let text = await articles.text(saved, for: browser)
            XCTAssertEqual(text, sample.expected, "Encoding sample \(index)")
        }
    }

    func testReadingOfflineAfterOriginStops() async throws {
        let host = try await HostedBrowser(in: self)
        host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false
        var origin: LocalPageFixture? = try article()
        let stopped = { [weak origin] in origin == nil }
        let url = try XCTUnwrap(origin).url()
        try await host.load(url)
        let window = try host.mount(.browser)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        try await awaitCondition("The active article has its title and URL") {
            tab.loadedWebView?.window === window && tab.title == "Reading fixture" && tab.url == url
        }
        try choose("Add to Reading List", from: await menu("Xenon menu", in: window, submenu: "Library"))
        let entry = try XCTUnwrap(host.browser.profile.readingList.first { $0.url == url })
        XCTAssertEqual(entry.title, "Reading fixture")
        try choose("Reading List", from: await menu("Xenon menu", in: window, submenu: "Library"))
        let sheet = try await presentedController(UIViewController.self, in: window)
        func item(_ status: String) async throws -> NSObject {
            try await control("Reading fixture", in: sheet.view, prefix: true, matching: {
                $0.accessibilityLabel?.contains(status) == true && !$0.accessibilityFrame.isEmpty
            })
        }
        let online = try await item("Online only")
        let request = try XCTUnwrap(origin).nextResponse(for: "/")
        try choose("Save Offline", from: await contextActions(for: online, in: window))
        await fulfillment(of: [request], timeout: 15)
        let saved = try await item("Available offline")
        origin = nil
        XCTAssertTrue(stopped(), "The offline viewer must have no server to fall back to")
        XCTAssertTrue(HostedAccessibility.activate(saved))
        try await awaitElement("Long article", in: window)
        try await press("Close offline article", in: window)
        try await awaitNoElement("Close offline article", in: window)
        let row = try await item("Available offline")
        try choose("Remove Offline Copy", from: await contextActions(for: row, in: window))
        _ = try await item("Online only")
    }

    func testPromptShowsTheRequestingOriginAndReturnsTheEditedText() async throws {
        let fixture = try LocalPageFixture { _ in
            ("text/html", Data("""
                <meta name="viewport" content="width=device-width">
                <main style="padding:120px"><button onclick="this.textContent=prompt('Name','First') || 'Cancelled'">Ask</button></main>
                """.utf8))
        }
        let (window, web) = try await page(fixture, privateTab: true)
        // The script cannot return until the native prompt answers.
        let returned = expectation(description: "The requesting page received the prompt result")
        web.evaluateJavaScript("document.querySelector('button').click()") { _, error in
            XCTAssertNil(error)
            returned.fulfill()
        }
        let panel = try await presentedController(UIAlertController.self, in: window)
        XCTAssertEqual(panel.title, "http://127.0.0.1:\(try XCTUnwrap(fixture.url().port))")
        XCTAssertEqual(panel.message, "Name")
        let field = try XCTUnwrap(panel.textFields?.first)
        XCTAssertEqual(field.text, "First")
        field.text?.append(" choice")
        field.sendActions(for: .editingChanged)
        try await answer("OK", in: window)
        await fulfillment(of: [returned], timeout: 15)
        let result = try await web.evaluateJavaScript("document.querySelector('button').textContent")
        XCTAssertEqual(result as? String, "First choice")
    }

    /// A sheet whose dismissal ends only when the test says so.
    private final class HeldSheet: UIViewController, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
        private var closing: (any UIViewControllerContextTransitioning)?

        func close(in test: HostedView) async throws {
            dismiss(animated: true)
            try await test.awaitCondition("Sheet started closing") { self.isBeingDismissed && self.closing != nil }
        }

        func finishClosing() {
            view.removeFromSuperview()
            closing?.completeTransition(true)
            closing = nil
        }

        func animationController(forDismissed dismissed: UIViewController) -> (any UIViewControllerAnimatedTransitioning)? { self }
        func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval { 0 }
        func animateTransition(using context: any UIViewControllerContextTransitioning) { closing = context }
    }

    private final class FrameReader: NSObject, WKScriptMessageHandler {
        var frame: WKFrameInfo?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            frame = message.frameInfo
        }
    }

    /// A page under an open sheet, and the calls WebKit makes for its `alert`, `confirm` and `prompt`.
    private struct SheetedPage {
        let browser: BrowserStore
        let window: UIWindow
        let tab: BrowserTab
        let web: WKWebView
        let frame: WKFrameInfo
        let sheet: HeldSheet

        @MainActor func alert(_ reply: @escaping @MainActor (String) -> Void) {
            tab.webView(web, runJavaScriptAlertPanelWithMessage: "Saved", initiatedByFrame: frame) { reply("closed") }
        }
        @MainActor func confirm(_ reply: @escaping @MainActor (Bool) -> Void) {
            tab.webView(web, runJavaScriptConfirmPanelWithMessage: "Delete?", initiatedByFrame: frame, completionHandler: reply)
        }
        @MainActor func prompt(_ reply: @escaping @MainActor (String?) -> Void) {
            tab.webView(web, runJavaScriptTextInputPanelWithPrompt: "Name", defaultText: "First", initiatedByFrame: frame,
                        completionHandler: reply)
        }
    }

    private func sheetedPage(privateTab: Bool = false) async throws -> SheetedPage {
        let host = try await toolbarBrowser("tabs,handle")
        if privateTab {
            await host.browser.privacy.setPrivateLock(true)
            host.browser.tabManager.newTab(isPrivate: true).wantsAddressFocus = false
        }
        try await host.load(article())
        let window = try host.mount(.browser, variant: portrait)
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let web = try XCTUnwrap(tab.loadedWebView)
        let reader = FrameReader()
        web.configuration.userContentController.add(reader, name: "frame")
        defer { web.configuration.userContentController.removeScriptMessageHandler(forName: "frame") }
        _ = try await web.evaluateJavaScript("webkit.messageHandlers.frame.postMessage(0); 0")
        try await awaitCondition("Page mounted") { web.window === window && reader.frame != nil }
        let sheet = HeldSheet()
        sheet.modalPresentationStyle = .custom
        sheet.transitioningDelegate = sheet
        try XCTUnwrap(window.rootViewController).present(sheet, animated: false)
        addTeardownBlock { @MainActor in sheet.finishClosing() }
        try await awaitCondition("Sheet open") { sheet.viewIfLoaded?.window != nil && !sheet.isBeingPresented }
        return try SheetedPage(browser: host.browser, window: window, tab: tab, web: web,
                               frame: XCTUnwrap(reader.frame), sheet: sheet)
    }

    func testPageAlertAppearsOnceAClosingSheetHasGone() async throws {
        let page = try await sheetedPage()
        var replies: [String] = []
        try await page.sheet.close(in: self)
        page.alert { replies.append($0) }
        XCTAssertEqual(replies, [], "The page's alert was dropped")
        page.sheet.finishClosing()
        try await answer("OK", in: page.window) { XCTAssertEqual($0.message, "Saved") }
        XCTAssertEqual(replies, ["closed"])
    }

    func testPageConfirmAppearsOnceAClosingSheetHasGone() async throws {
        let page = try await sheetedPage()
        var replies: [Bool] = []
        try await page.sheet.close(in: self)
        page.confirm { replies.append($0) }
        XCTAssertEqual(replies, [], "The page heard Cancel, which nobody chose")
        page.sheet.finishClosing()
        try await answer("OK", in: page.window) { XCTAssertEqual($0.message, "Delete?") }
        XCTAssertEqual(replies, [true])
    }

    func testPagePromptAppearsOnceAClosingSheetHasGone() async throws {
        let page = try await sheetedPage()
        var replies: [String?] = []
        try await page.sheet.close(in: self)
        page.prompt { replies.append($0) }
        XCTAssertEqual(replies, [], "The page heard Cancel, which nobody chose")
        page.sheet.finishClosing()
        try await answer("OK", in: page.window) { XCTAssertEqual($0.message, "Name") }
        XCTAssertEqual(replies, ["First"])
    }

    func testPageQuestionsUnderAnOpenSheetAreCancelledAtOnce() async throws {
        let page = try await sheetedPage()
        var replies: [String] = []
        page.alert { replies.append($0) }
        page.confirm { replies.append("\($0)") }
        page.prompt { replies.append($0 ?? "none") }
        XCTAssertEqual(replies, ["closed", "false", "none"])
        XCTAssertIdentical(page.window.rootViewController?.presentedViewController, page.sheet)
    }

    /// Asks while the sheet closes, ends the question with `event`, then lets the sheet go.
    private func cancelsWaitingQuestion(privateTab: Bool = false, file: StaticString = #filePath, line: UInt = #line,
                                        by event: (SheetedPage) -> Void) async throws -> SheetedPage {
        let page = try await sheetedPage(privateTab: privateTab)
        var replies: [Bool] = []
        try await page.sheet.close(in: self)
        page.confirm { replies.append($0) }
        XCTAssertEqual(replies, [], "The question never waited", file: file, line: line)
        event(page)
        try await awaitCondition("Cancelled the waiting question", file: file, line: line) { !replies.isEmpty }
        page.sheet.finishClosing()
        try await awaitCondition("Sheet gone", file: file, line: line) { page.sheet.presentingViewController == nil }
        try await commitDisplay(of: page.window)
        XCTAssertNil(page.window.rootViewController?.presentedViewController, "The ended question appeared", file: file, line: line)
        XCTAssertEqual(replies, [false], file: file, line: line)
        return page
    }

    func testClosingATabCancelsItsWaitingQuestion() async throws {
        _ = try await cancelsWaitingQuestion { $0.browser.tabManager.close($0.tab) }
    }

    func testLockingATabCancelsItsWaitingQuestion() async throws {
        let page = try await cancelsWaitingQuestion(privateTab: true) { $0.browser.noteBackgrounding() }
        XCTAssertTrue(page.browser.privacy.isLocked(page.tab))
    }

    func testLeavingAPageCancelsItsWaitingQuestion() async throws {
        _ = try await cancelsWaitingQuestion { $0.tab.reload() }
    }

    func testBackgroundingCancelsAWaitingQuestion() async throws {
        _ = try await cancelsWaitingQuestion { $0.browser.noteBackgrounding() }
    }

    func testSwitchingTabsCancelsTheWaitingQuestion() async throws {
        _ = try await cancelsWaitingQuestion {
            $0.browser.tabManager.newTab(isPrivate: false).wantsAddressFocus = false
        }
    }

    func testBackgroundingKeepsAQuestionAlreadyOnScreen() async throws {
        let page = try await sheetedPage()
        var replies: [Bool] = []
        try await page.sheet.close(in: self)
        page.sheet.finishClosing()
        try await awaitCondition("Sheet gone") { page.sheet.presentingViewController == nil }
        page.confirm { replies.append($0) }
        _ = try await presentedController(UIAlertController.self, in: page.window)
        page.browser.noteBackgrounding()
        XCTAssertEqual(replies, [], "Leaving Xenon answered a question the person can still see")
        try await answer("OK", in: page.window)
        XCTAssertEqual(replies, [true])
    }

    func testInterruptedDownloadOffersRetryAndReplacesTheFailure() async throws {
        let name = "Notes-\(UUID().uuidString).txt", bytes = Data(repeating: 65, count: 16384)
        let file = "/" + name
        let fixture = try LocalPageFixture(truncateFirst: file) { path in
            if path == file { return ("application/octet-stream", bytes) }
            return ("text/html", Data("<main style='padding:100px'><a download href='\(file)'>Get notes</a></main>".utf8))
        }
        let host = try await toolbarBrowser("tabs,newPrivateTab,downloads")
        let tab = host.browser.tabManager.newTab(isPrivate: true)
        tab.wantsAddressFocus = false
        try await host.load(fixture)
        let window = try host.mount(.browser)
        let view = try XCTUnwrap(tab.loadedWebView)
        try await awaitCondition("Private page visible") { view.window === window }
        let sent = fixture.nextResponse(for: file)
        _ = try await view.evaluateJavaScript("document.links[0].click()")
        await fulfillment(of: [sent], timeout: 15)
        try await press("Downloads", in: window)
        let retry = "Retry \(name)"
        try await awaitElement(retry, in: window)
        let regular = host.browser.profile.downloads
        XCTAssertTrue(regular.transfers.isEmpty, "Private failure appeared in regular Downloads")
        XCTAssertNil(accessible("No downloads", in: window))
        let resent = fixture.nextResponse(for: file)
        try await press(retry, in: window)
        try await awaitNoElement(retry, in: window)
        await fulfillment(of: [resent], timeout: 15)
        let size = Int64(bytes.count).formatted(.byteCount(style: .file))
        let row = try await settledElement("\(name), \(size)", in: window)
        XCTAssertNil(accessible(retry, in: window))
        XCTAssertEqual(fixture.count(file), 2)
        let downloads = try XCTUnwrap(tab.downloads)
        let saved = try XCTUnwrap(downloads.files.first { $0.lastPathComponent == name })
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
        await regular.refresh()
        XCTAssertFalse(regular.files.contains(saved), "Private retry published into regular Downloads")
        let frame = row.accessibilityFrame
        try await gesture(in: window, from: CGPoint(x: frame.maxX - 12, y: frame.midY),
                          to: CGPoint(x: frame.midX, y: frame.midY))
        try await press("Delete", in: window)
        try await awaitCondition("Deleted the completed download") {
            !downloads.files.contains(saved) && self.accessible(name + ",", in: window, prefix: true) == nil
        }
    }

    func testClosingLastPrivateTabRemovesOnlyAbandonedPageExports() async throws {
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let tab = tabs.newTab(isPrivate: true)
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "XenonPageExports")
        let data = Data("Private page".utf8)
        let active = try [UTType.pdf, .png].map { try PageDocument(data: data, type: $0) }
        for document in active {
            let folder = document.file.deletingLastPathComponent()
            guard folder.deletingLastPathComponent().path == root.path else {
                return XCTFail("Page exports outside XenonPageExports cannot be swept after a crash")
            }
        }
        // Leave an identical export behind without a live preview, as a terminated process would.
        let orphan = root.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: orphan) }
        try files.copyItem(at: active[0].file.deletingLastPathComponent(), to: orphan)
        tabs.close(tab)
        try await awaitCondition("Abandoned export removed") { !files.fileExists(atPath: orphan.path) }
        for document in active {
            XCTAssertEqual(try Data(contentsOf: document.file), data)
        }
    }

    func testPrivateResponseDownloadEndsWithLastPrivateTab() async throws {
        let bytes = Data("Private attachment".utf8)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let fixture = try LocalPageFixture { path in
            if path == "/more.bin" {
                guard release.wait(timeout: .now() + 15) == .success else { return nil }
                return ("application/octet-stream", bytes)
            }
            if path == "/notes.bin" { return ("application/octet-stream", bytes) }
            return ("text/html", Data("<a href='/notes.bin'>Notes</a>".utf8))
        }
        let host = try await HostedBrowser(in: self)
        let tabs = host.browser.tabManager
        let first = tabs.newTab(isPrivate: true)
        try await host.load(fixture)
        let downloads = try XCTUnwrap(first.downloads)
        let view = try XCTUnwrap(first.loadedWebView)
        _ = try await view.evaluateJavaScript("document.links[0].click()")
        try await awaitCondition("Attachment finished") { downloads.completed != nil }
        let file = try XCTUnwrap(downloads.completed)
        let directory = file.deletingLastPathComponent()
        let regular = host.browser.profile.downloads
        await regular.refresh()
        XCTAssertTrue(regular.files.isEmpty, "Private response published into regular Downloads")
        XCTAssertEqual(directory.deletingLastPathComponent().lastPathComponent, "XenonPrivateDownloads")
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // The opener closes before its new window becomes a download. Only the user can end the session.
        downloads.completed = nil
        view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        _ = try await view.evaluateJavaScript("void window.open('/more.bin')")
        try await awaitCondition("Private child requested its attachment") { fixture.count("/more.bin") == 1 }
        let child = try XCTUnwrap(tabs.selectedTab)
        XCTAssertFalse(child === first)
        tabs.close(first)
        release.signal()
        try await awaitCondition("The download finished or the private store retired") {
            downloads.completed != nil || host.browser.profile.privateDownloads == nil
        }
        XCTAssertTrue(host.browser.profile.privateDownloads === downloads, "Automatic close retired all private files")
        let second = try XCTUnwrap(tabs.selectedTab)
        XCTAssertTrue(second.isPrivate)
        XCTAssertNil(second.pageError)
        let extra = try XCTUnwrap(downloads.completed)
        XCTAssertEqual(try Data(contentsOf: extra), bytes)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let remaining = try XCTUnwrap(second.downloads)
        await remaining.refresh()
        XCTAssertEqual(Set(remaining.files), [file, extra])
        tabs.close(second)
        try await awaitCondition("Private records and directory removed") {
            remaining.files.isEmpty && remaining.completed == nil && !FileManager.default.fileExists(atPath: directory.path)
        }
    }

    func testKeyboardCommandsWaitForAnOpenedDownloadToClose() async throws {
        let host = try await toolbarBrowser()
        try await host.load(article())
        let tab = try XCTUnwrap(host.browser.tabManager.selectedTab)
        let file = host.fixture.directory.appending(path: "Trip.ics")
        try Data("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nEND:VCALENDAR\r\n".utf8).write(to: file)
        let (window, keyboard) = try host.mountWithKeyboard(variant: portrait)
        try await awaitCondition("Commands on the page") { keyboard.browser != nil && keyboard.tab === tab }
        host.browser.profile.downloads.completed = file
        try await press(XCTUnwrap(AddableFile(file: file)?.action).title, in: window)
        let root = try XCTUnwrap(window.rootViewController)
        try await waitForPageOutput(in: root)
        XCTAssertNil(keyboard.browser, "A command reached the page behind the opened download")
        root.dismiss(animated: false)
        try await awaitCondition("Commands after the download closed") { keyboard.browser != nil && keyboard.tab === tab }
    }

    func testSecondPaneBookmarkKeepsTheFirstFormAndScroll() async throws {
        let fixture = try LocalPageFixture { path in
            let html = path == "/saved" ? "<main>Saved destination</main>" : """
                <meta name="viewport" content="width=device-width">
                <main style="height:400vh"><input aria-label="Note" value="Initial"></main>
                """
            return ("text/html", Data(html.utf8))
        }
        let saved = try fixture.url("/saved")
        let host = try await toolbarBrowser("tabs,bookmarks,newPrivateTab")
        let tabs = host.browser.tabManager
        let primary = tabs.newTab(isPrivate: true)
        primary.wantsAddressFocus = false
        try await host.load(fixture)
        let first = try XCTUnwrap(primary.loadedWebView)
        let companion = tabs.newTab(isPrivate: true, select: false)
        tabs.openInSplitView(companion)
        host.browser.library.toggleBookmark("Saved section", saved)
        let window = try host.mount(.browser, variant: .init(size: HostedSize.padLandscape))
        let second = try await loadArticle(article(title: "Companion"), in: companion)
        let mid = window.bounds.midX
        let button = try await settledElement("Bookmarks", in: window) { $0.accessibilityFrame.midX > mid }
        _ = try await first.evaluateJavaScript("document.querySelector('input').value = 'Edited'")
        try await scrollArticle(in: first)
        let state = "[document.querySelector('input').value, String(Math.round(scrollY))]"
        let before = try await first.evaluateJavaScript(state) as? [String]
        XCTAssertEqual(before, ["Edited", "320"])
        XCTAssertTrue(HostedAccessibility.activate(button))
        let row = try await control("Saved section,", in: window, prefix: true)
        await completedNavigation(of: companion) { XCTAssertTrue(HostedAccessibility.activate(row)) }
        let destination = try await second.evaluateJavaScript("document.body.innerText")
        XCTAssertEqual(destination as? String, "Saved destination")
        XCTAssertEqual(second.url, saved)
        XCTAssertGreaterThan(second.convert(second.bounds, to: window).midX, mid)
        XCTAssertLessThan(first.convert(first.bounds, to: window).midX, mid)
        XCTAssertTrue(first.window === window && second.window === window)
        let after = try await first.evaluateJavaScript(state) as? [String]
        XCTAssertEqual(after, before)
    }
}
