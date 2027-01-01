import Combine
import UIKit
import WebKit
import XenonCore

/// The pictures that stand in for a tab's page: the one from the last launch, the page being left, and the tab's preview.
@MainActor
final class TabSnapshotController: TabController {
    /// Whether the first cover has retired. WebKit can still be drawing the document underneath.
    @Published private(set) var hasDrawn = false
    /// The page as it was when the app was last left, which the pane shows from a cold start until the page is back.
    @Published private(set) var launchPicture: UIImage?
    /// How far down that page was scrolled.
    private var launchScroll: Double?
    /// Where the person was reading. WebKit returns a page to its top just before it reports that the page's
    /// process ended, so this is noted a turn late.
    private var readingPlace: (document: Int, top: Double)?
    private var notesPlace = false
    /// The page is loading again after its process ended. It stays covered until it is long enough to open where it was.
    private var waitsForLength = false
    private var coverTimeout: Task<Void, Never>?

    /// A picture of the page being left. It covers the next dark page until Dark Reader has themed it,
    /// so the loading placeholder never shows, and a reload, dark or not, until the page is rebuilt.
    private var heldPage: UIView?
    private var heldPageAddress: URL?
    /// A reload shows the same page again, so it is held until the page is rebuilt and its pictures drawn.
    private var heldPageWaitsForPictures = false
    private var heldForThemeChange = false
    private var heldPageHeight = 0.0
    /// While the picture covers a committed page, the band keeps the colour and pinned bar of the page in it.
    private(set) var heldPageKeepsBand = false
    /// The covered page's last colour report, applied when the picture lifts.
    private var heldPageColours: (top: UIColor?, bottom: [UIColor])?
    private var heldPageDeadline: Task<Void, Never>?
    private var heldPageProbe: Task<Void, Never>?

    private static let previews: NSCache<NSUUID, UIImage> = {
        let cache = NSCache<NSUUID, UIImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func removeAllPreviews() { previews.removeAllObjects() }

    static func removePreview(for id: UUID) { previews.removeObject(forKey: id as NSUUID) }

    private var previewRequest: (id: UUID, fullSize: Bool)?
    private(set) var previewGeneration = 0

    deinit {
        coverTimeout?.cancel()
        heldPageProbe?.cancel()
        heldPageDeadline?.cancel()
    }

    // MARK: Launch cover

    func restoreScroll(_ top: Double) { launchScroll = top }

    /// A page saved at its top opens there by itself, so it need not wait for a drawn frame.
    func restorePictureScroll(_ top: Double) { launchScroll = top > 0 ? top : nil }

    /// How far down the page is, or will be once a restored page is laid out.
    func scrolledTop(of webView: WKWebView) -> Double {
        launchScroll ?? (webView.scrollView.contentOffset.y + webView.scrollView.contentInset.top)
    }

    /// The person's own scroll replaces a position still owed to the page.
    func noteScroll(in webView: WKWebView) {
        if hasDrawn, launchScroll != nil, webView.scrollView.isDragging { clearLaunchPicture() }
        guard !notesPlace else { return }
        notesPlace = true
        Task { [weak self, weak webView] in
            guard let self else { return }
            notesPlace = false
            guard let tab, let webView, tab.loadedWebView === webView else { return }
            let scroll = webView.scrollView
            // The page loads again unzoomed.
            let zoom = scroll.minimumZoomScale / max(scroll.zoomScale, 0.01)
            readingPlace = (tab.documents, (scroll.contentOffset.y + scroll.contentInset.top) * zoom)
        }
    }

    /// How far down the page was when its process ended. Ask before its document is replaced.
    var lostTop: Double {
        guard let tab else { return 0 }
        return launchScroll ?? (tab.committed && readingPlace?.document == tab.documents ? readingPlace?.top : nil) ?? 0
    }

    /// Covers a page whose process ended until it is back where it was. A page at its top opens there by itself.
    func coverReload(scrolledTo top: Double) {
        guard top > 0 else { return }
        launchScroll = top
        waitsForLength = true
        hasDrawn = false
    }

    func pageGrew(in webView: WKWebView) {
        if waitsForLength, tab?.committed == true, reachesPosition { uncoverFirstPage(in: webView) }
    }

    func clearLaunchPicture() {
        launchScroll = nil
        waitsForLength = false
        if launchPicture != nil { launchPicture = nil }
    }

    func showAtLaunch(_ picture: UIImage, scrolledTo top: Double) {
        guard !hasDrawn, tab?.isPrivate == false, previewsEnabled else { return }
        launchPicture = picture
        restorePictureScroll(top)
    }

    /// Native time advances even when the page's event loop never replies. Do not join the
    /// WebKit operation on cancellation. Both the deadline and the reply belong to one load.
    func startCoverDeadline() {
        guard let tab, !hasDrawn, coverTimeout == nil, !tab.isSceneBackgrounded() else { return }
        coverTimeout = Task { [weak self, clock = tab.clock] in
            do { try await clock.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, let self, let tab = self.tab, !hasDrawn, !tab.isSceneBackgrounded() else { return }
            if tab.committed {
                revealPage(preservingLaunchScroll: waitsForLength && !reachesPosition)
            } else if tab.holdsLoad || tab.loadedWebView?.isLoading == true {
                // Xenon or WebKit is still opening the page. Only an error WebKit reports can fail it.
                revealPage(preservingLaunchScroll: true)
            } else {
                tab.interruptFirstLoad(failure: "The page took too long to open.")
            }
        }
    }

    func cancelCoverDeadline() {
        coverTimeout?.cancel()
        coverTimeout = nil
    }

    private var reachesPosition: Bool {
        guard let launchScroll, let scroll = tab?.loadedWebView?.scrollView else { return true }
        return launchScroll <= lastTop(of: scroll)
    }

    /// How far down a page rests at its end, clear of the controls below it.
    private func lastTop(of scroll: UIScrollView) -> Double {
        scroll.contentInset.top + scroll.contentSize.height + scroll.contentInset.bottom - scroll.bounds.height
    }

    @discardableResult
    private func restorePosition() -> Bool {
        guard let launchScroll, let scroll = tab?.loadedWebView?.scrollView else { return false }
        guard scroll.contentSize.height > scroll.bounds.height else { return false }
        scroll.contentOffset.y = min(launchScroll, lastTop(of: scroll)) - scroll.contentInset.top
        return true
    }

    func revealPage(preservingLaunchScroll: Bool = false) {
        cancelCoverDeadline()
        guard let tab, !hasDrawn else { return }
        if !preservingLaunchScroll, tab.pageError == nil { restorePosition() }
        hasDrawn = true
        if preservingLaunchScroll {
            if launchPicture != nil { launchPicture = nil }
        } else {
            clearLaunchPicture()
        }
        if tab.pageError == nil, tab.loadedWebView?.isLoading == false { capturePagePreview() }
        #if XENON_DEV
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            await self?.recordPostUncoverSnapshot()
        }
        #endif
    }

    /// WebKit can return the new page to the top after the load finishes, on its first drawn frame.
    func pageFinished(in webView: WKWebView) {
        if hasDrawn || waitsForLength, launchScroll != nil { uncoverFirstPage(in: webView) }
        if hasDrawn { capturePagePreview() }
    }

    func uncoverFirstPage(in webView: WKWebView) {
        guard let tab, !hasDrawn || launchScroll != nil else { return }
        // A fresh tab has no previous page to protect. Let WebKit present incremental content
        // from commit, even when a deferred script holds DOMContentLoaded. Only restoration
        // needs to wait for WebKit to lay out the page and reset its scroll position.
        if tab.reconstruction == nil, launchPicture == nil, launchScroll == nil {
            revealPage()
            return
        }
        let document = tab.documents
        let navigation = tab.currentNavigation
        webView.afterDrawnFrame { [weak self, weak webView] _ in
            guard let self, let tab = self.tab, let webView, !hasDrawn || launchScroll != nil, tab.documents == document,
                  tab.currentNavigation === navigation, tab.loadedWebView === webView else { return }
            if waitsForLength, !tab.finished, !reachesPosition { return }
            if !hasDrawn {
                revealPage()
            } else if tab.pageError == nil, restorePosition() || tab.finished {
                // A drawn frame follows WebKit's return to the top for the new page, so this position holds.
                // A page too short for it keeps it owed until the load finishes.
                clearLaunchPicture()
            }
        }
    }

    // MARK: Held page

    // ponytail: the picture is taken when the next page starts loading, so a scroll during that load is not in it.
    func holdPage(of webView: WKWebView, response: URL? = nil) {
        if response == nil { releaseHeldPage() }
        guard heldPage == nil, let tab, tab.hasRenderedDocument, tab.pageError == nil, webView.window != nil,
              let destination = response ?? tab.dialogs.mainFrameDestination ?? webView.url else { return }
        let page = BrowserTab.publicURL(destination)
        guard page == tab.displayedPage || tab.wantsDarkPage(page, in: webView) else { return }
        heldPage = webView.snapshotView(afterScreenUpdates: false)
        heldPageHeight = webView.scrollView.contentSize.height / max(webView.scrollView.zoomScale, 0.01)
        heldPageAddress = tab.displayedPage
    }

    /// Keep the last complete paint while embedded forms acquire their final control colours.
    /// A second toggle or navigation retires this picture before starting another one.
    func holdForThemeChange(in view: WKWebView, enabling: Bool) -> (@MainActor () -> Void)? {
        if heldForThemeChange { releaseHeldPage() }
        guard enabling, tab?.isDarkPage == false, heldPage == nil, !view.isLoading else { return nil }
        holdPage(of: view)
        guard let picture = heldPage, showHeldPage(over: view, live: true) else { return nil }
        return { [weak self, weak picture] in
            guard let self, let picture, heldPage === picture else { return }
            releaseHeldPage()
        }
    }

    /// The picture covers a dark page until it is themed, and a reload of any page until it is rebuilt.
    /// Native time bounds the hold: a page that never finishes theming shows after 300 ms, and a
    /// reloaded page still building or drawing its pictures after 1 s. Returns whether the picture is up.
    func showHeldPage(over webView: WKWebView, live: Bool = false) -> Bool {
        guard let tab, let picture = heldPage else { return false }
        heldForThemeChange = live
        heldPageWaitsForPictures = !live && heldPageAddress == tab.displayedPage
        guard live || tab.lastDarkPreference || heldPageWaitsForPictures, let host = webView.superview else {
            releaseHeldPage()
            return false
        }
        picture.frame = webView.frame
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Touches stop at the picture: a tap must never land on a page the person cannot see yet.
        picture.isUserInteractionEnabled = true
        picture.accessibilityElementsHidden = true
        host.insertSubview(picture, aboveSubview: webView)
        let limit = heldPageWaitsForPictures || live ? 1000 : 300
        heldPageDeadline = Task { [weak self, clock = tab.clock] in
            do { try await clock.sleep(for: .milliseconds(limit)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.releaseHeldPage()
        }
        heldPageKeepsBand = true
        return true
    }

    /// The new page is themed, or with `pictured` rebuilt with its pictures drawn.
    func pageThemed(pictured: Bool) {
        // Only a picture on screen covers a committed document; an earlier report is the outgoing page's.
        guard !heldForThemeChange, let held = heldPage, held.superview != nil, pictured || !heldPageWaitsForPictures else { return }
        guard heldPageKeepsBand else { return releaseHeldPage() }
        // The rebuilt page decides whether it pins a bar under the band, and reports its colour, before it shows.
        guard heldPageProbe == nil else { return }
        heldPageProbe = Task { [weak self, weak held] in
            guard !Task.isCancelled, let held else { return }
            await self?.tab?.readPinnedBars { [weak self] in !Task.isCancelled && self?.heldPage === held }
            if !Task.isCancelled, let self, heldPage === held { releaseHeldPage() }
        }
    }

    /// The height of the page a reload keeps on screen.
    var rebuildingHeight: Double? {
        heldPage?.superview != nil && heldPageWaitsForPictures ? heldPageHeight : nil
    }

    /// An empty page reports before its scripts fill it in; the band shows what it reports once it shows.
    func keepsBand(from top: UIColor?, _ bottom: [UIColor]) -> Bool {
        if heldPageKeepsBand { heldPageColours = (top, bottom) }
        return heldPageKeepsBand
    }

    func releaseHeldPage() {
        if heldPageKeepsBand {
            heldPageKeepsBand = false
            if let heldPageColours {
                tab?.showEdges(top: heldPageColours.top, bottom: heldPageColours.bottom, in: tab?.loadedWebView)
            } else if !heldForThemeChange {
                // A page that never reported its colour shows the plain band, as it would without the picture.
                tab?.showEdges(top: nil, bottom: [], in: tab?.loadedWebView)
            }
            heldPageColours = nil
            tab?.notePinnedTop()
        }
        heldPageProbe?.cancel()
        heldPageDeadline?.cancel()
        heldPageProbe = nil
        heldPageDeadline = nil
        heldPage?.removeFromSuperview()
        heldPage = nil
        heldPageAddress = nil
        heldPageWaitsForPictures = false
        heldForThemeChange = false
    }

    // MARK: Preview

    var previewsEnabled: Bool { tab?.defaults.object(forKey: BrowserTab.previewSettingKey) as? Bool != false }
    var cachedPreview: UIImage? {
        guard let tab, tab.canKeepPage, previewsEnabled else { return nil }
        return Self.previews.object(forKey: tab.id as NSUUID)
    }

    /// Until the new thumbnail arrives, the visible pane is more recent than the load-finish picture.
    var refreshingPreviewPane: BrowserWebView.PageHost? {
        guard previewRequest != nil, cachedPreview != nil, let pane = tab?.loadedWebView?.superview as? BrowserWebView.PageHost,
              pane.window != nil, !pane.isPageCovered else { return nil }
        return pane
    }

    /// Keep a small image of the page as its pane shows it with this tab, in memory only. `shown` gets that
    /// image at full size for the launch picture. Presentation never depends on delivery.
    func capturePagePreview(shown: (@MainActor (UIImage?) -> Void)? = nil) {
        // A launch capture also supplies the thumbnail. A load or teardown must not replace it.
        let fullSize = shown != nil
        if !fullSize, previewRequest?.fullSize == true { return }
        guard let tab, tab.canKeepPage, let webView = tab.displayedWebView else {
            shown?(nil)
            return
        }
        // The page hangs below its pane's status band, which shows the page's colour.
        let band = webView.frame.minY
        let pane = webView.bounds.inset(by: UIEdgeInsets(top: -band, left: 0, bottom: 0, right: 0))
        // A whole page screenshot holds the page taller than its pane for a moment. Keep the last preview.
        guard previewsEnabled, (webView.superview as? BrowserWebView.PageHost)?.isPageCovered != true,
              let rawURL = tab.loadedWebView?.url, BrowserTab.publicURL(rawURL) == tab.url, webView.window != nil,
              shown != nil || !webView.isLoading, pane.width > 1, pane.height > 1 else {
            shown?(nil)
            return
        }
        let expectedURL = BrowserTab.publicURL(rawURL)
        let configuration = WKSnapshotConfiguration()
        configuration.rect = pane
        let scale = max(1, webView.traitCollection.displayScale)
        let small = min(540 / scale, pane.width)
        configuration.snapshotWidth = shown == nil ? NSNumber(value: Double(small)) : nil
        configuration.afterScreenUpdates = false
        let request = UUID()
        previewRequest = (request, fullSize)
        // The picture holds what a scrolled page draws above the web view. Below a bar of the page's own the
        // screen never shows that: the band there is this colour.
        let backdrop = tab.bandColour
        let covered = (webView.superview as? BrowserWebView.PageHost)?.band ?? (tab.pinsItsTop ? band : 0)
        let card = CGSize(width: small, height: small * pane.height / pane.width)
        webView.takeSnapshot(with: configuration) { [weak self, weak webView] snapshot, _ in
            guard let snapshot else {
                if self?.previewRequest?.id == request { self?.previewRequest = nil }
                shown?(nil)
                return
            }
            Task { @MainActor in
                let (image, thumbnail) = await Task.detached(priority: .utility) {
                    let image = snapshot.over(backdrop, band: covered * snapshot.size.width / pane.width)
                    return (image, fullSize ? image.preparingThumbnail(of: card) ?? image : image)
                }.value
                guard let self, self.previewRequest?.id == request else {
                    shown?(nil)
                    return
                }
                self.previewRequest = nil
                guard let tab = self.tab, let webView, tab.displayedWebView === webView,
                      tab.url == expectedURL, tab.canKeepPage, self.previewsEnabled else {
                    shown?(nil)
                    return
                }
                let size = thumbnail.size
                let cost = Int(size.width * size.height * 4 * thumbnail.scale * thumbnail.scale)
                self.objectWillChange.send()
                Self.previews.setObject(thumbnail, forKey: tab.id as NSUUID, cost: cost)
                shown?(image)
            }
        }
    }

    func clearPagePreview() {
        previewGeneration += 1
        previewRequest = nil
        objectWillChange.send()
        if let tab { Self.removePreview(for: tab.id) }
    }

    /// Captures a PNG snapshot of the current regular tab for feedback attachment.
    /// Private tabs and start pages return `nil`.
    func captureFeedbackSnapshot() async -> Data? {
        guard let tab, !tab.isPrivate, tab.canKeepPage, let url = tab.url, let webView = tab.displayedWebView else { return nil }
        let document = tab.documents
        let generation = previewGeneration
        let pair = AsyncStream<UIImage>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let deadline = Task { [clock = tab.clock] in
            try? await clock.sleep(for: .seconds(3))
            pair.continuation.finish()
        }
        defer { deadline.cancel() }
        webView.takeSnapshot(with: nil) { image, _ in
            if let image { pair.continuation.yield(image) }
            pair.continuation.finish()
        }
        for await image in pair.stream {
            let data = await Task.detached { image.pngData() }.value
            guard tab.displayedWebView === webView, tab.documents == document, previewGeneration == generation, tab.url == url, tab.canKeepPage else { return nil }
            return data
        }
        return nil
    }

    #if XENON_DEV || DEBUG
    func recordPostUncoverSnapshot() async {
        guard let tab, !tab.isPrivate, let webView = tab.loadedWebView,
              let host = tab.url?.host?.lowercased(), DomainName.matches(host, in: ["xenonbrowser.com"]),
              webView.url?.host?.lowercased() == host else { return }
        let document = tab.documents
        let dom = await diagDOMSnapshot(of: webView)
        guard tab.loadedWebView === webView, tab.documents == document, webView.url?.host?.lowercased() == host else { return }
        DiagnosticLog.record("tab[\(tab.shortID)] postUncover+500ms isLoading=\(webView.isLoading) win=\(webView.window != nil) frame=\(NSCoder.string(for: webView.frame)) theme=\(DiagnosticLog.colorDesc(webView.themeColor)) under=\(DiagnosticLog.colorDesc(webView.underPageBackgroundColor)) dom=\(dom)")
    }

    private func diagDOMSnapshot(of webView: WKWebView) async -> String {
        await PageScripts.load()
        do {
            let value = try await webView.evaluateJavaScript(PageScripts.app.call("PageDiagnostics"), contentWorld: .defaultClient)
            return (value as? String) ?? "non-string"
        } catch {
            return "JS_ERR"
        }
    }
    #endif
}

extension WKWebView {
    /// WebKit runs no animation frame while it still withholds a new document's first drawing.
    func afterDrawnFrame(_ completion: @escaping @MainActor (Result<Any, any Error>) -> Void) {
        callAsyncJavaScript("return await " + PageScripts.app.call("DrawnFrame"), arguments: [:], in: nil, in: .defaultClient,
                            completionHandler: completion)
    }
}

private extension UIImage {
    /// The image drawn over `colour`, which shows wherever the image is clear and across its top `band`.
    func over(_ colour: UIColor, band: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            colour.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            draw(at: .zero)
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: band))
        }
    }
}
