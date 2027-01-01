import Combine
import ImageIO
import os
import QuickLook
import UIKit
import UniformTypeIdentifiers
import WebKit

extension UIPasteboard {
    func copyLink(_ link: URL?, isPrivate: Bool) {
        guard let link else { return }
        guard isPrivate else { url = link; return }
        setPrivateItem([UTType.url.identifier: link])
    }

    func copyText(_ text: String, isPrivate: Bool, privateLifetime: TimeInterval? = nil) {
        guard isPrivate else { string = text; return }
        setPrivateItem([UTType.plainText.identifier: text], lifetime: privateLifetime)
    }

    private func setPrivateItem(_ item: [String: Any], lifetime: TimeInterval? = nil) {
        var options: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
        if let lifetime { options[.expirationDate] = Date().addingTimeInterval(lifetime) }
        setItems([item], options: options)
    }
}

extension BrowserTab {
    private var outputView: WKWebView? {
        guard isDisplayedInWindow(), !isPrivateLocked(), pageError == nil,
              let view = displayedWebView, view.window != nil else { return nil }
        return view
    }

    func shareWebPage() {
        guard let view = outputView, continuationURL != nil, let url = shareableURL,
              let root = view.window?.rootViewController else { return }
        pageShare.show(shareSheet(for: [url, view], in: view), from: root)
    }

    /// A failed or still loading page can share its address without a rendered document.
    func shareAddress() {
        guard !isPrivateLocked(), let url = shareableURL, let view = loadedWebView,
              let root = view.window?.rootViewController else { return }
        pageShare.show(shareSheet(for: [url], in: view), from: root)
    }

    private func shareSheet(for items: [Any], in view: WKWebView) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        return sheet
    }

    /// Prints the page on screen, or `copy` in its place. Returns whether the panel opened. `closed` runs once it is gone.
    @discardableResult
    func printPage(_ copy: WKWebView? = nil, closed: @escaping () -> Void = {}) -> Bool {
        guard let view = outputView, UIPrintInteractionController.isPrintingAvailable else { return false }
        let printer = UIPrintInteractionController.shared
        let formatter = (copy ?? view).viewPrintFormatter()
        activePrintFormatter = formatter
        printer.printFormatter = formatter
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = isPrivate ? "Page" : title
        printer.printInfo = info
        let opened = printer.present(from: view.bounds, in: view, animated: true) { controller, _, _ in
            if controller.printFormatter === formatter { controller.printFormatter = nil }
            closed()
        }
        // UIKit refuses while an earlier panel is still leaving.
        if !opened, printer.printFormatter === formatter { printer.printFormatter = nil }
        return opened
    }

    func dismissPageOutput() {
        screenshotID = nil
        pageShare.cancel()
        presentedDocument?.cancel()
        presentedDocument = nil
        if let formatter = activePrintFormatter, UIPrintInteractionController.shared.printFormatter === formatter {
            UIPrintInteractionController.shared.dismiss(animated: false)
            UIPrintInteractionController.shared.printFormatter = nil
        }
        activePrintFormatter = nil
    }

    /// An error page is Xenon's own, so there is no website to print or export.
    var canOutputPage: Bool { url != nil && pageError == nil && !isPrivateLocked() }

    var canCaptureScreenshot: Bool { canOutputPage && committed && canKeepPage }

    func cancelScreenshot() {
        screenshotID = nil
        if presentedDocument?.file.pathExtension == "png" {
            presentedDocument?.cancel()
            presentedDocument = nil
        }
    }

    func shareScreenshot(haptics: BrowserHaptics) async {
        guard screenshotID == nil, presentedDocument == nil, canCaptureScreenshot,
              let view = outputView, let root = view.window?.rootViewController else { return }
        let request = UUID()
        screenshotID = request
        defer { if screenshotID == request { screenshotID = nil } }
        func current() -> Bool {
            screenshotID == request && !Task.isCancelled && !isSceneBackgrounded() &&
                outputView === view && view.window?.rootViewController === root &&
                presentedDocument == nil && root.presentedViewController == nil
        }
        func fail(_ message: String) {
            guard current() else { return }
            let alert = UIAlertController(title: "Couldn’t take screenshot", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            root.present(alert, animated: true)
        }

        do {
            let (document, visibleAreaOnly) = try await captureWholePage(in: view, current: current) {
                try PageDocument(data: $0, type: .png)
            }
            guard current() else { return }
            presentedDocument = document
            guard visibleAreaOnly else { return share(document, in: view, from: root, haptics: haptics) }
            // The document owns the notice too, so a private lock or navigation dismisses both.
            let notice = UIAlertController(title: "Only the visible area was captured",
                                           message: "This page scrolls inside a panel, so a full page screenshot can’t include the rest.",
                                           preferredStyle: .alert)
            notice.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
                self?.finishSharing(document)
            })
            let share = UIAlertAction(title: "Share", style: .default) { [weak self, weak view, weak root] _ in
                guard let self, presentedDocument === document else { return }
                guard let view, let root, outputView === view, root.presentedViewController == nil else {
                    return finishSharing(document)
                }
                self.share(document, in: view, from: root, haptics: haptics)
            }
            notice.addAction(share)
            notice.preferredAction = share
            document.show(notice, from: root)
        } catch is CancellationError {
            return
        } catch CocoaError.fileReadTooLarge {
            fail("This page is too large for a full page screenshot.")
        } catch {
            fail("The whole page couldn’t be captured. Try again or export a PDF.")
        }
    }

    private func share(_ document: PageDocument, in view: WKWebView, from root: UIViewController, haptics: BrowserHaptics) {
        let sheet = shareSheet(for: [document.file], in: view)
        sheet.completionWithItemsHandler = { [weak self, weak document] _, _, _, _ in
            guard let document else { return }
            self?.finishSharing(document)
        }
        document.show(sheet, from: root)
        haptics.play(.tap)
    }

    private func finishSharing(_ document: PageDocument) {
        guard presentedDocument === document else { return }
        presentedDocument = nil
        document.finishSharing()
    }

    /// `visibleAreaOnly` marks a page whose panel would not open up, so the image stops at the visible area.
    typealias WholePageCapture = (png: Data, visibleAreaOnly: Bool)

    /// Feedback already owns the presented sheet. Deliver the same pixels without
    /// presenting an activity controller or writing an extra file.
    func captureWholePageForFeedback() async -> WholePageCapture? {
        guard !isPrivate, canCaptureScreenshot, screenshotID == nil, presentedDocument == nil,
              let view = outputView else { return nil }
        let request = UUID()
        screenshotID = request
        defer { if screenshotID == request { screenshotID = nil } }
        return try? await captureWholePage(in: view, current: { [self] in
            screenshotID == request && !Task.isCancelled && !isSceneBackgrounded() &&
                outputView === view && canCaptureScreenshot
        }, output: { $0 })
    }

    private func captureWholePage<Output: Sendable>(in view: WKWebView, current: @escaping @MainActor () -> Bool,
                                                   output: @Sendable (Data) throws -> Output) async throws -> (Output, Bool) {
        func drawDocument(drawn: () async -> Void = {}) async throws -> Output {
            // WebKit draws in document coordinates, so the page's scroll position and zoom stay out of it.
            let size = view.documentSize
            guard PageDocument.canDraw(size) else { throw CocoaError(.fileReadTooLarge) }
            let config = WKPDFConfiguration()
            config.rect = CGRect(origin: .zero, size: size)
            let pdf = try await view.pdf(configuration: config)
            await drawn()
            guard current() else { throw CancellationError() }
            let result = try await PageDocument.screenshot(pdf: pdf, size: size, current: current, output: output)
            guard current() else { throw CancellationError() }
            return result
        }

        // A capture that was cancelled may still be putting the page back.
        await screenshotRestore?.value
        let host = view.superview as? BrowserWebView.PageHost
        guard current(), host?.isPageCovered != true else { throw CancellationError() }
        // The page can move while it draws, so this is the place to put it back to.
        let scroll = view.scrollView
        let (zoom, offset) = (scroll.zoomScale, scroll.contentOffset)
        // WebKit reports sizes from the page's own process. Just after a load, a rotation or a resize they still
        // describe the layout before it, or none. A snapshot returns once the page has drawn at its current size.
        let drawn = WKSnapshotConfiguration.layoutProbe
        _ = try await view.takeSnapshot(configuration: drawn)
        guard current() else { throw CancellationError() }
        /// A snapshot acknowledges the new viewport even if an inner scroller disappeared
        /// without reporting a size. Coalesce late layout and zoom changes, bounded independently
        /// of the page process so cancellation can uncover a stalled page.
        func waitForPanelLayout(_ views: [UIScrollView]) async {
            let (events, signal) = AsyncStream<Void>.makeStream()
            let changed = PassthroughSubject<Void, Never>()
            var observations = Set<AnyCancellable>()
            for scroller in views {
                scroller.publisher(for: \.bounds, options: [.new]).removeDuplicates()
                    .sink { _ in changed.send() }.store(in: &observations)
                scroller.publisher(for: \.contentSize, options: [.new]).removeDuplicates()
                    .sink { _ in changed.send() }.store(in: &observations)
            }
            changed.debounce(for: .milliseconds(350), scheduler: RunLoop.main)
                .sink { signal.finish() }.store(in: &observations)
            view.takeSnapshot(with: drawn) { _, _ in changed.send() }
            let deadline = Task {
                try await Task.sleep(for: .seconds(2))
                signal.finish()
            }
            defer {
                deadline.cancel()
                observations.removeAll()
            }
            for await _ in events {}
        }

        let panels = view.scrollingPanels
        guard !panels.isEmpty, let host else {
            return (try await drawDocument(), !panels.isEmpty)
        }
        // A page that scrolls inside a panel fits its screen, so give it a screen tall enough for all of the panel.
        let document = documents
        let places = panels.map { (frame: view.frame(ofPanel: $0), offset: $0.contentOffset) }
        // Ends once WebKit has drawn the page, or at once when the capture is cancelled, however long WebKit takes.
        let (drawing, end) = AsyncStream<Void>.makeStream()
        screenshotDrawn = end
        let restored = Task {
            for await _ in drawing {}
            defer {
                host.uncoverPage()
                screenshotRestore = nil
                screenshotDrawn = nil
            }
            host.restorePageHeight()
            // WebKit can replace every inner scroll view. Wait for the new frame before
            // finding them once. A held renderer must never trap the cover on screen.
            await waitForPanelLayout([scroll])
            guard documents == document else { return }
            let found = view.panelsHidingContent
            let restored = places.compactMap { place -> (UIScrollView, CGPoint)? in
                let panel = found.first {
                    let frame = view.frame(ofPanel: $0)
                    return frame.insetBy(dx: -1, dy: -1).contains(place.frame) &&
                        place.frame.insetBy(dx: -1, dy: -1).contains(frame)
                }
                return panel.map { ($0, place.offset) }
            }
            @MainActor func restorePosition() {
                guard documents == document else { return }
                if scroll.zoomScale != zoom { scroll.setZoomScale(zoom, animated: true) }
                if scroll.contentOffset != offset { scroll.contentOffset = offset }
                for (panel, position) in restored where panel.contentOffset != position {
                    panel.contentOffset = position
                }
            }
            restorePosition()
            await waitForPanelLayout([scroll] + restored.map { $0.0 })
            restorePosition()
        }
        screenshotRestore = restored
        func restore() async {
            end.finish()
            await restored.value
        }
        return try await withTaskCancellationHandler {
            do {
                if try await fit(panels, in: view, host: host, current: current, settle: waitForPanelLayout) {
                    return (try await drawDocument(drawn: restore), false)
                }
                await restore()
            } catch {
                await restore()
                throw error
            }
            guard current() else { throw CancellationError() }
            return (try await drawDocument(), true)
        } onCancel: {
            end.finish()
        }
    }

    /// Lengthens the page until the panels show what they held when the capture began. A feed may load more
    /// as it grows, so stop after three rounds. False for a panel whose size ignores the screen's.
    private func fit(_ panels: [UIScrollView], in view: WKWebView, host: BrowserWebView.PageHost,
                     current: () -> Bool, settle: ([UIScrollView]) async -> Void) async throws -> Bool {
        let loaded = panels.map(\.contentSize.height)
        let heights = panels.map(\.bounds.height)
        let document = view.documentSize
        // The page lays out for its unzoomed width, whatever it is pinched to now.
        let scale = view.scrollView.minimumZoomScale
        var extra = zip(loaded, heights).map { $0 - $1 }.max() ?? 0
        guard PageDocument.canDraw(CGSize(width: document.width, height: document.height + extra)) else {
            throw CocoaError(.fileReadTooLarge)
        }
        // A panel with nothing left to scroll loses its scroll view.
        func isOpen(_ panel: UIScrollView) -> Bool { panel.window == nil || !panel.hidesContent }
        for _ in 0..<3 {
            guard host.lengthenPage(by: extra * scale) else { return false }
            await settle([view.scrollView] + panels)
            guard current() else { throw CancellationError() }
            guard let short = panels.indices.filter({ !isOpen(panels[$0]) }).max(by: {
                panels[$0].contentSize.height - panels[$0].bounds.height < panels[$1].contentSize.height - panels[$1].bounds.height
            }) else { return true }
            // A panel can take only a share of the screen, so scale by what this round gained.
            let gained = panels[short].bounds.height - heights[short]
            guard gained > 1 else { break }
            extra *= (panels[short].contentSize.height - heights[short]) / gained
            guard PageDocument.canDraw(CGSize(width: document.width, height: document.height + extra)) else { break }
        }
        return zip(panels, loaded).allSatisfy { isOpen($0) || $0.bounds.height + UIScrollView.panelSlack >= $1 }
    }

    func present(_ document: PageDocument, markup: Bool) {
        // Reserve the tab before presenting. UIKit may attach its controller on a later turn.
        guard presentedDocument == nil, let root = outputView?.window?.rootViewController,
              root.presentedViewController == nil else { return }
        presentedDocument = document
        if markup {
            let preview = QLPreviewController()
            preview.dataSource = document
            preview.delegate = document
            document.show(preview, from: root)
        } else {
            document.export(from: root)
        }
    }

    func exportPDF(markup: Bool) async {
        guard let view = outputView, let root = view.window?.rootViewController else { return }
        let page = url
        let config = WKPDFConfiguration()
        config.rect = CGRect(origin: .zero, size: view.documentSize)
        do {
            let data = try await view.pdf(configuration: config)
            guard outputView === view, url == page else { return }
            let document = try await Task.detached { try PageDocument(data: data) }.value
            guard outputView === view, url == page else { return }
            present(document, markup: markup)
        } catch {
            guard outputView === view else { return }
            let alert = UIAlertController(title: "Couldn’t create PDF", message: error.localizedDescription, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            root.present(alert, animated: true)
        }
    }
}

extension WKSnapshotConfiguration {
    /// Wait for WebKit to draw the current viewport without copying the whole page.
    static var layoutProbe: WKSnapshotConfiguration {
        let probe = WKSnapshotConfiguration()
        probe.rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        return probe
    }
}

private extension WKWebView {
    var documentSize: CGSize {
        CGSize(width: ceil(scrollView.contentSize.width / scrollView.zoomScale),
               height: ceil(scrollView.contentSize.height / scrollView.zoomScale))
    }

    /// The scrolling containers and frames that hold the content of a page only one screen tall, or none when they
    /// cover less than half of it. WebKit gives each its own scroll view, so frames from other sites count.
    var scrollingPanels: [UIScrollView] {
        let document = CGRect(origin: .zero, size: documentSize)
        guard document.height * scrollView.minimumZoomScale <= bounds.height + 1 else { return [] }
        let found = panelsHidingContent
        let covered = found.reduce(0) { area, panel in
            let visible = frame(ofPanel: panel).intersection(document)
            return area + visible.width * visible.height
        }
        return covered >= document.width * document.height / 2 ? found : []
    }

    var panelsHidingContent: [UIScrollView] {
        var pending = scrollView.subviews
        var found: [UIScrollView] = []
        while let child = pending.popLast() {
            guard !child.isHidden else { continue }
            if let panel = child as? UIScrollView, panel.hidesContent { found.append(panel) }
            else { pending.append(contentsOf: child.subviews) }
        }
        return found
    }

    /// Where the panel is in the document, whatever the page is pinched to.
    func frame(ofPanel panel: UIScrollView) -> CGRect {
        let unzoomed = CGAffineTransform(scaleX: 1 / scrollView.zoomScale, y: 1 / scrollView.zoomScale)
        return panel.convert(panel.bounds, to: scrollView).applying(unzoomed)
    }
}

private extension UIScrollView {
    /// Rounding or a clipped line leaves a few points to scroll in panels that look complete.
    static let panelSlack: CGFloat = 44
    var hidesContent: Bool { contentSize.height > bounds.height + Self.panelSlack }
}

/// A tab can lock while UIKit is still presenting its share sheet or document.
@MainActor
final class PagePresentation {
    private weak var controller: UIViewController?

    @discardableResult
    func show(_ controller: UIViewController, from root: UIViewController) -> Bool {
        guard root.presentedViewController == nil else { return false }
        self.controller = controller
        root.present(controller, animated: true) { [weak self] in
            // UIKit ignores a dismissal until the controller has opened.
            if self?.controller !== controller { controller.presentingViewController?.dismiss(animated: false) }
        }
        return true
    }

    func cancel() {
        // Quick Look can show a snapshot alongside its view. Hide both immediately.
        controller?.viewIfLoaded?.isHidden = true
        controller?.presentationController?.containerView?.isHidden = true
        controller?.presentingViewController?.dismiss(animated: false)
        controller = nil
    }
}

/// Only an explicit save or share survives dismissal.
final class PageDocument: NSObject, QLPreviewControllerDataSource, @MainActor QLPreviewControllerDelegate,
                                  UIDocumentPickerDelegate, @unchecked Sendable {
    private nonisolated static let root = FileManager.default.temporaryDirectory.appending(path: "XenonPageExports")
    private nonisolated static let active = OSAllocatedUnfairLock(initialState: Set<String>())

    nonisolated static func sweepAbandonedExports() {
        Task.detached(priority: .utility) {
            let files = FileManager.default
            guard let folders = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
            // List first, then check ownership. A concurrent writer registers before creating its folder.
            let live = active.withLock { $0 }
            for folder in folders where folder.hasDirectoryPath && !live.contains(folder.lastPathComponent) {
                try? files.removeItem(at: folder)
            }
        }
    }

    let file: URL
    @MainActor private var retained: PageDocument?
    @MainActor private weak var presenter: UIViewController?
    /// Quick Look reports a saved edit from its file queue, before it dismisses on the main thread.
    private let edited = OSAllocatedUnfairLock(initialState: false)
    @MainActor private lazy var presentation = PagePresentation()

    nonisolated init(data: Data, type: UTType = .pdf) throws {
        let id = UUID().uuidString
        let directory = Self.root.appending(path: id)
        file = directory.appending(path: "Page").appendingPathExtension(for: type)
        _ = Self.active.withLock { $0.insert(id) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            _ = Self.active.withLock { $0.remove(id) }
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    // Leave room for the PDF, image copy and PNG encoder. The bitmap gets at most a
    // quarter of the remaining process budget and never more than 64 MiB.
    nonisolated static func canDraw(_ size: CGSize) -> Bool {
        let remaining = os_proc_available_memory()
        #if targetEnvironment(simulator)
        // A simulator without a per-app dirty memory limit reports zero even for a 1 px capture.
        let available = remaining == 0 ? Int.max : remaining
        #else
        let available = remaining
        #endif
        let pixels = min(16 * 1024 * 1024, available / 16)
        return size.width >= 1 && size.height >= 1 && size.width <= 14_400 && size.height <= 32_768 &&
            size.width * size.height <= CGFloat(pixels)
    }

    // A tab can invalidate its request immediately. Only the worker finishing can free the bitmap budget.
    @MainActor private static var convertingScreenshot = false

    @MainActor static func screenshot<Output: Sendable>(
        pdf: Data, size: CGSize, current: @MainActor @Sendable () async -> Bool = { true },
        output: @Sendable (Data) throws -> Output = { $0 }
    ) async throws -> Output {
        // Refuse concurrent captures instead of retaining a queue of entire PDFs.
        guard !convertingScreenshot else { throw POSIXError(.EBUSY) }
        convertingScreenshot = true
        defer { convertingScreenshot = false }
        return try await convertScreenshot(pdf: pdf, size: size, current: current, output: output)
    }

    @concurrent private static func convertScreenshot<Output: Sendable>(
        pdf: Data, size: CGSize, current: @MainActor @Sendable () async -> Bool,
        output: @Sendable (Data) throws -> Output
    ) async throws -> Output {
        try Task.checkCancellation()
        guard canDraw(size) else { throw CocoaError(.fileReadTooLarge) }
        let invalid = CocoaError(.fileReadCorruptFile)
        guard let provider = CGDataProvider(data: pdf as CFData), let pages = CGPDFDocument(provider),
              pages.numberOfPages > 0,
              let bitmap = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                     bitsPerComponent: 8, bytesPerRow: Int(size.width) * 4,
                                     space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw invalid }
        // WebKit splits tall pages at the PDF page limit. Draw from the top of the single bitmap.
        var remaining = size.height
        for index in 1...pages.numberOfPages {
            guard let page = pages.page(at: index) else { throw invalid }
            let box = page.getBoxRect(.mediaBox)
            guard abs(box.width - size.width) <= 1, box.height > 0, box.height <= remaining + 1 else { throw invalid }
            remaining -= box.height
            bitmap.saveGState()
            bitmap.translateBy(x: -box.minX, y: remaining - box.minY)
            bitmap.clip(to: box)
            bitmap.drawPDFPage(page)
            bitmap.restoreGState()
            guard await current() else { throw CancellationError() }
        }
        // In premultiplied RGBA, transparent pixels are all zero. A solid colour is valid.
        guard abs(remaining) <= 1, let bytes = bitmap.data else { throw invalid }
        let byteCount = bitmap.bytesPerRow * bitmap.height
        guard bytes.load(as: UInt32.self) != 0 ||
              (byteCount > 4 && memcmp(bytes, bytes.advanced(by: 4), byteCount - 4) != 0),
              let image = bitmap.makeImage() else { throw invalid }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { throw invalid }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw invalid }
        guard await current() else { throw CancellationError() }
        return try output(png as Data)
    }

    deinit {
        let directory = file.deletingLastPathComponent()
        _ = Self.active.withLock { $0.remove(directory.lastPathComponent) }
        Task.detached { try? FileManager.default.removeItem(at: directory) }
    }

    @MainActor func show(_ controller: UIViewController, from root: UIViewController) {
        guard presentation.show(controller, from: root) else { return }
        retained = self
        presenter = root
    }

    @MainActor func cancel() {
        // A dismissal callback must never present a second controller over the private lock.
        presenter = nil
        edited.withLock { $0 = false }
        presentation.cancel()
        retained = nil
    }

    @MainActor func finishSharing() { retained = nil }

    @MainActor func export(from root: UIViewController) {
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        picker.delegate = self
        show(picker, from: root)
    }

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
        file as NSURL
    }
    func previewController(_ controller: QLPreviewController,
                           editingModeFor item: any QLPreviewItem) -> QLPreviewItemEditingMode { .updateContents }
    nonisolated func previewController(_ controller: QLPreviewController, didUpdateContentsOf item: any QLPreviewItem) {
        edited.withLock { $0 = true }
    }
    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        retained = nil
        if edited.withLock({ $0 }), let presenter { export(from: presenter) }
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { retained = nil }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { retained = nil }
}
