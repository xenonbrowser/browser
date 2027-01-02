#if !SWIFT_PACKAGE && os(iOS)
import Foundation
import WebKit
@testable import Xenon
import XenonCore

/// Answers for a tab in its window's place. Whatever a test leaves alone goes on to the window. A tab that never had one
/// is shown and unlocked.
@MainActor
final class StandInHost: BrowserTabHost {
    private(set) weak var window: (any BrowserTabHost)?
    private let isAlone: Bool
    /// What the tab has asked to be counted, before its window decides.
    private(set) var tallies: [BrowsingTotals.Tally: Int] = [:]
    private(set) var failures: [PageErrorKind] = []
    /// Hears of a page once it has finished, and whether it counted as a visit then or when it appeared.
    var onNavigation: ((BrowserTab, URL, String, Bool) -> Void)?
    private var countedOnAppearing = false
    var linkVerdict: ((URL) -> LinkVerdict)?
    var handLink: ((URL, LinkApp?) async -> Bool)?
    var isExcepted: ((URL) -> Bool)?
    var isSceneBackgrounded: (() -> Bool)?
    var stylesheetPolicy: ((String, WKFrameInfo?, WKWebView) async throws -> Bool)?

    fileprivate init(for window: (any BrowserTabHost)?) {
        self.window = window
        isAlone = window == nil
    }

    func openInProfile(_ url: URL, from tab: BrowserTab, newWindow: Bool) -> Bool {
        window?.openInProfile(url, from: tab, newWindow: newWindow) == true
    }
    func openInBackground(_ url: URL, from tab: BrowserTab) { window?.openInBackground(url, from: tab) }
    func count(_ event: BrowsingTotals.Event, in tab: BrowserTab, at page: URL?) {
        if case .tally(let tally, let amount) = event { tallies[tally, default: 0] += amount }
        if case .pageFailed(let kind, _) = event { failures.append(kind) }
        window?.count(event, in: tab, at: page)
    }
    func recordNavigation(of tab: BrowserTab, to url: URL, title: String, countsAsVisit: Bool) -> Bool {
        defer {
            if tab.finished { onNavigation?(tab, url, title, countsAsVisit || countedOnAppearing) }
            countedOnAppearing = !tab.finished && countsAsVisit
        }
        return window?.recordNavigation(of: tab, to: url, title: title, countsAsVisit: countsAsVisit) == true
    }
    func retitleVisit(to url: URL, title: String) { window?.retitleVisit(to: url, title: title) }
    func withdrawVisit(of tab: BrowserTab, to url: URL, since date: Date) -> Bool {
        window?.withdrawVisit(of: tab, to: url, since: date) == true
    }
    func saveHistory(of tab: BrowserTab) { window?.saveHistory(of: tab) }
    func openWindow(_ configuration: WKWebViewConfiguration, url: URL, prompt: LinkPrompt?, from tab: BrowserTab) -> WKWebView? {
        window?.openWindow(configuration, url: url, prompt: prompt, from: tab)
    }
    func closeWindow(of tab: BrowserTab, returningTo openerID: UUID, forDownload: Bool) {
        window?.closeWindow(of: tab, returningTo: openerID, forDownload: forDownload)
    }
    func handLink(_ url: URL, to app: LinkApp?, from tab: BrowserTab) async -> Bool {
        if let handLink { return await handLink(url, app) }
        return await window?.handLink(url, to: app, from: tab) == true
    }
    private(set) var linksCleaned = 0
    func cleanLink(_ url: URL, in tab: BrowserTab) -> URL {
        linksCleaned += 1
        return window?.cleanLink(url, in: tab) ?? url
    }
    func linkVerdict(for url: URL, in tab: BrowserTab) -> LinkVerdict {
        linkVerdict?(url) ?? window?.linkVerdict(for: url, in: tab) ?? .stay
    }
    func noteAppFound(for url: URL, from tab: BrowserTab) { window?.noteAppFound(for: url, from: tab) }
    private(set) var siteSettingsReads = 0
    func siteSettings(for page: URL?, in tab: BrowserTab?) -> SiteSettings {
        siteSettingsReads += 1
        return window?.siteSettings(for: page, in: tab) ?? SiteSettings()
    }
    var layout: ToolbarLayout { window?.layout ?? .compact }
    var folds: Bool { window?.folds == true }
    var usesDesktopWhenWide: Bool { window?.usesDesktopWhenWide == true }
    func rememberDarkPage(_ choice: Bool?, for page: URL?, in tab: BrowserTab) { window?.rememberDarkPage(choice, for: page, in: tab) }
    func rememberLocation(_ allowed: Bool, for page: URL?, in tab: BrowserTab) { window?.rememberLocation(allowed, for: page, in: tab) }
    var isWaitingForToken: Bool { window?.isWaitingForToken == true }
    var kagiToken: String? { window?.kagiToken }
    var isBackgrounded: Bool { isSceneBackgrounded?() ?? window?.isBackgrounded ?? false }
    func isDisplayed(_ tab: BrowserTab) -> Bool { isAlone || window?.isDisplayed(tab) == true }
    var canShowReports: Bool { window?.canShowReports == true }
    func pageAccess(for tab: BrowserTab) -> BrowserTab.PageAccess {
        isAlone ? .available : window?.pageAccess(for: tab) ?? .locked
    }
    func isExcepted(_ page: URL, in tab: BrowserTab) -> Bool { isExcepted?(page) ?? window?.isExcepted(page, in: tab) ?? false }
    func allowsStylesheet(_ address: String, in frame: WKFrameInfo?, of view: WKWebView) async throws -> Bool {
        if let stylesheetPolicy { return try await stylesheetPolicy(address, frame, view) }
        return try await DarkPages.allowsStylesheet(address, in: frame, of: view)
    }
}

extension BrowserTab {
    private static var standInKey: UInt8 = 0

    /// Stands between the tab and its window from here on. The tab holds its host weakly, so this keeps it alive.
    var standIn: StandInHost {
        if let host = host as? StandInHost { return host }
        let standIn = StandInHost(for: host)
        objc_setAssociatedObject(self, &Self.standInKey, standIn, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        host = standIn
        return standIn
    }

    /// For a tab made without a window.
    func hosted() -> BrowserTab {
        _ = standIn
        return self
    }
}
#endif
