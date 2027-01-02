import Foundation
import WebKit
import XenonCore

/// The window that holds a tab: what a tab asks of it, and what a tab tells it.
@MainActor
protocol BrowserTabHost: AnyObject {
    /// Whether another profile takes the address in the tab's place.
    func openInProfile(_ url: URL, from tab: BrowserTab, newWindow: Bool) -> Bool
    func openInBackground(_ url: URL, from tab: BrowserTab)
    /// Adds to the browsing totals. The window leaves out private tabs and Unrecorded Sites.
    func count(_ event: BrowsingTotals.Event, in tab: BrowserTab, at page: URL?)
    /// Whether history has the visit now. The window leaves out private tabs, Unrecorded Sites and sign-in callbacks.
    @discardableResult
    func recordNavigation(of tab: BrowserTab, to url: URL, title: String, countsAsVisit: Bool) -> Bool
    /// Renames a visit that `recordNavigation` added, or takes it back, while its page is still loading.
    func retitleVisit(to url: URL, title: String)
    @discardableResult
    func withdrawVisit(of tab: BrowserTab, to url: URL, since date: Date) -> Bool
    /// Keeps the tab's Back and Forward for the next launch, unless one of its pages must not be kept.
    func saveHistory(of tab: BrowserTab)
    /// A link asked for a tab of its own; the question it raised, if any, goes along.
    func openWindow(_ configuration: WKWebViewConfiguration, url: URL, prompt: LinkPrompt?, from tab: BrowserTab) -> WKWebView?
    func closeWindow(of tab: BrowserTab, returningTo openerID: UUID, forDownload: Bool)
    func handLink(_ url: URL, to app: LinkApp?, from tab: BrowserTab) async -> Bool
    func cleanLink(_ url: URL, in tab: BrowserTab) -> URL
    /// Where a followed link goes, from Open Links in Apps.
    func linkVerdict(for url: URL, in tab: BrowserTab) -> LinkVerdict
    /// A site with no known app was taken by one.
    func noteAppFound(for url: URL, from tab: BrowserTab)
    /// The stored choices for a page's site.
    func siteSettings(for page: URL?, in tab: BrowserTab?) -> SiteSettings
    /// The layout the window is in, whether the device folds, and whether All Sites asks for desktop websites in the wide one.
    var layout: ToolbarLayout { get }
    var folds: Bool { get }
    var usesDesktopWhenWide: Bool { get }
    /// Keeps the Dark Page button's choice for a page's site; `nil` follows the Dark Pages setting.
    func rememberDarkPage(_ choice: Bool?, for page: URL?, in tab: BrowserTab)
    /// Keeps the answer to a site's location question.
    func rememberLocation(_ allowed: Bool, for page: URL?, in tab: BrowserTab)
    var isWaitingForToken: Bool { get }
    /// The saved Kagi login token, if there is one.
    var kagiToken: String? { get }
    /// Whether the window's scene is currently in the background.
    var isBackgrounded: Bool { get }
    /// Whether the tab is currently shown in a pane of the window.
    func isDisplayed(_ tab: BrowserTab) -> Bool
    var canShowReports: Bool { get }
    func pageAccess(for tab: BrowserTab) -> BrowserTab.PageAccess
    /// Whether the reader has turned blocking off for the site at an address.
    func isExcepted(_ page: URL, in tab: BrowserTab) -> Bool
    /// Whether Dark Pages may read a stylesheet for the page.
    func allowsStylesheet(_ address: String, in frame: WKFrameInfo?, of view: WKWebView) async throws -> Bool
}

/// A tab whose window is gone is shown nowhere and stays locked, and nothing leaves it.
extension BrowserTab {
    var shareableURL: URL? { url.map(cleanLink) }

    func isPrivateLocked() -> Bool { pageAccess() != .available }
    func pageAccess() -> PageAccess { host?.pageAccess(for: self) ?? .locked }
    func isDisplayedInWindow() -> Bool { host?.isDisplayed(self) == true }
    func isSceneBackgrounded() -> Bool { host?.isBackgrounded == true }
    func siteSettings(_ page: URL?) -> SiteSettings { host?.siteSettings(for: page, in: self) ?? SiteSettings() }
    func count(_ event: BrowsingTotals.Event, at page: URL? = nil) { host?.count(event, in: self, at: page) }
    func cleanLink(_ url: URL) -> URL { host?.cleanLink(url, in: self) ?? url }
    func linkVerdict(_ url: URL) -> LinkVerdict { host?.linkVerdict(for: url, in: self) ?? .stay }
}
