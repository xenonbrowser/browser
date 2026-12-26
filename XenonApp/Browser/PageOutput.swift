import ImageIO
import os
import QuickLook
import UIKit
import UniformTypeIdentifiers
import WebKit

extension BrowserTab {
    private var outputView: WKWebView? {
        guard isDisplayedInWindow(), !isPrivateLocked(), pageError == nil,
              let view = loadedWebView, view.window != nil else { return nil }
        return view
    }

    func shareWebPage() {
        guard let view = outputView, continuationURL != nil, let url = shareableURL,
              let root = view.window?.rootViewController else { return }
        root.present(shareSheet(for: [url, view], in: view), animated: true)
    }

    /// A failed or still loading page can share its address without a rendered document.
    func shareAddress() {
        guard !isPrivateLocked(), let url = shareableURL, let view = loadedWebView,
              let root = view.window?.rootViewController else { return }
        root.present(shareSheet(for: [url], in: view), animated: true)
    }

    private func shareSheet(for items: [Any], in view: WKWebView) -> UIActivityViewController {
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        return sheet
    }

    func printPage() {
        guard let view = outputView, UIPrintInteractionController.isPrintingAvailable else { return }
        let printer = UIPrintInteractionController.shared
        let formatter = view.viewPrintFormatter()
        activePrintFormatter = formatter
        printer.printFormatter = formatter
        let info = UIPrintInfo(dictionary: nil)
        info.jobName = isPrivate ? "Page" : title
        printer.printInfo = info
        printer.present(from: view.bounds, in: view, animated: true) { controller, _, _ in
            if controller.printFormatter === formatter { controller.printFormatter = nil }
        }
    }

    func dismissPageOutput() {
        screenshotID = nil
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
            let capture = try await captureWholePage(in: view, current: current)
            let document = try await Task.detached { try PageDocument(data: capture.png, type: .png) }.value
            guard current() else { return }
            presentedDocument = document
            guard capture.visibleAreaOnly else { return share(document, in: view, from: root, haptics: haptics) }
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
        return try? await captureWholePage(in: view) { [self] in
            screenshotID == request && !Task.isCancelled && !isSceneBackgrounded() &&
                outputView === view && canCaptureScreenshot
        }
    }

    private func captureWholePage(in view: WKWebView, current: @escaping () -> Bool) async throws -> WholePageCapture {
        let host = view.superview as? BrowserWebView.PageHost
        // A capture that was cancelled may still be putting the page back.
        await Self.poll { host?.isPageCovered != true }
        guard current(), host?.isPageCovered != true else { throw CancellationError() }
        let panels = view.scrollingPanels
        guard !panels.isEmpty, let host else {
            return (try await drawDocument(in: view, current: current), !panels.isEmpty)
        }
        // A page that scrolls inside a panel fits its screen, so give it a screen tall enough for all of the panel.
        let document = documents
        let scroll = view.scrollView
        let (zoom, offset) = (scroll.zoomScale, scroll.contentOffset)
        let places = panels.map { (frame: view.frame(ofPanel: $0), offset: $0.contentOffset) }
        // Ends once WebKit has drawn the page, or at once when the capture is cancelled, however long WebKit takes.
        let lengthened = Task { while current() { try? await Task.sleep(for: .milliseconds(50)) } }
        let restored = Task {
            await lengthened.value
            host.restorePageHeight()
            // WebKit drops the scroll view of a panel with nothing left to scroll, and makes a new one now.
            var restored: [UIScrollView?] = []
            await Self.poll {
                let found = view.panelsHidingContent
                restored = places.map { place in
                    found.first {
                        let frame = view.frame(ofPanel: $0)
                        // Within a point, as the zoom may differ.
                        return frame.insetBy(dx: -1, dy: -1).contains(place.frame) &&
                            place.frame.insetBy(dx: -1, dy: -1).contains(frame)
                    }
                }
                return documents != document || !restored.contains(nil)
            }
            // A new height also undoes a pinch, and a layout still on its way from the page can undo these.
            // Lists that keep only the rows on screen use the quiet time to draw them again.
            var quiet = 0
            await Self.poll {
                guard documents == document else { return true }
                quiet += 1
                if scroll.zoomScale != zoom {
                    // WebKit drops a zoom set in one step when the page redraws before it hears of it.
                    scroll.setZoomScale(zoom, animated: true)
                    quiet = 0
                }
                if scroll.contentOffset != offset { (scroll.contentOffset, quiet) = (offset, 0) }
                for case let (panel?, place) in zip(restored, places) where panel.contentOffset != place.offset {
                    (panel.contentOffset, quiet) = (place.offset, 0)
                }
                return quiet == 8
            }
            host.uncoverPage()
        }
        func restore() async {
            lengthened.cancel()
            await restored.value
        }
        return try await withTaskCancellationHandler {
            do {
                if try await fit(panels, in: view, host: host, current: current) {
                    return (try await drawDocument(in: view, current: current, drawn: restore), false)
                }
                await restore()
            } catch {
                await restore()
                throw error
            }
            guard current() else { throw CancellationError() }
            return (try await drawDocument(in: view, current: current), true)
        } onCancel: {
            lengthened.cancel()
        }
    }

    /// Lengthens the page until the panels show what they held when the capture began. A feed may load more
    /// as it grows, so stop after three rounds. False for a panel whose size ignores the screen's.
    private func fit(_ panels: [UIScrollView], in view: WKWebView, host: BrowserWebView.PageHost,
                     current: () -> Bool) async throws -> Bool {
        let loaded = panels.map(\.contentSize.height)
        let heights = panels.map(\.bounds.height)
        let document = view.documentSize
        // The page lays out for its unzoomed width, whatever it is pinched to now.
        let scale = view.scrollView.minimumZoomScale
        var extra = zip(loaded, heights).map { $0 - $1 }.max() ?? 0
        guard Self.canDraw(CGSize(width: document.width, height: document.height + extra)) else {
            throw CocoaError(.fileReadTooLarge)
        }
        // A panel with nothing left to scroll loses its scroll view.
        func isOpen(_ panel: UIScrollView) -> Bool { panel.window == nil || !panel.hidesContent }
        for _ in 0..<3 {
            func shape() -> [CGFloat] {
                [view.scrollView.contentSize.height] +
                    panels.flatMap { $0.window == nil ? [0] : [$0.bounds.height, $0.contentSize.height] }
            }
            let before = shape()
            guard host.lengthenPage(by: extra * scale) else { return false }
            var last = before
            var quiet = 0
            await Self.poll {
                let now = shape()
                quiet = now == last && now != before ? quiet + 1 : 0
                last = now
                return quiet == 6 || !current()
            }
            guard current() else { throw CancellationError() }
            guard let short = panels.indices.filter({ !isOpen(panels[$0]) }).max(by: {
                panels[$0].contentSize.height - panels[$0].bounds.height < panels[$1].contentSize.height - panels[$1].bounds.height
            }) else { return true }
            // A panel can take only a share of the screen, so scale by what this round gained.
            let gained = panels[short].bounds.height - heights[short]
            guard gained > 1 else { break }
            extra *= (panels[short].contentSize.height - heights[short]) / gained
            guard Self.canDraw(CGSize(width: document.width, height: document.height + extra)) else { break }
        }
        return zip(panels, loaded).allSatisfy { isOpen($0) || $0.bounds.height + UIScrollView.panelSlack >= $1 }
    }

    /// Checks every 50 ms, for at most two seconds. WebKit reports a panel's new size from the page's own process.
    private static func poll(_ done: () -> Bool) async {
        for _ in 0..<40 {
            if done() { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// At most 64 MiB of RGBA pixels, before the PDF and encoder's working space.
    private static func canDraw(_ size: CGSize) -> Bool {
        size.width > 0 && size.height > 0 && size.width <= 14_400 && size.height <= 32_768 &&
            size.width * size.height <= 16 * 1024 * 1024
    }

    private func drawDocument(in view: WKWebView, current: () -> Bool, drawn: () async -> Void = {}) async throws -> Data {
        // WebKit draws in document coordinates, so the page's scroll position and zoom stay out of it.
        let size = view.documentSize
        guard Self.canDraw(size) else { throw CocoaError(.fileReadTooLarge) }
        let config = WKPDFConfiguration()
        config.rect = CGRect(origin: .zero, size: size)
        let pdf = try await view.pdf(configuration: config)
        await drawn()
        guard current() else { throw CancellationError() }
        let png = try await PageDocument.screenshot(pdf: pdf, size: size)
        guard current() else { throw CancellationError() }
        return png
    }

    func present(_ document: PageDocument, markup: Bool) {
        // Reserve the tab before presenting. UIKit may attach its controller on a later turn.
        guard presentedDocument == nil, let root = outputView?.window?.rootViewController,
              root.presentedViewController == nil else { return }
        presentedDocument = document
        if markup {
            document.preview(from: root)
        } else {
            document.export(from: root)
        }
    }

    func exportPDF(markup: Bool) async {
        guard let view = outputView, let root = view.window?.rootViewController else { return }
        let page = url
        let config = WKPDFConfiguration()
        config.rect = CGRect(origin: .zero, size: view.scrollView.contentSize)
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
        func panels(in view: UIView) -> [UIScrollView] {
            view.subviews.filter { !$0.isHidden }.flatMap { child in
                if let panel = child as? UIScrollView, panel.hidesContent { return [panel] }
                return panels(in: child)
            }
        }
        return panels(in: scrollView)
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

/// Markup's color picker opens inside Quick Look's view, below its bars. In an iPhone Duo's side rail those covered the
/// picker's Close button, so they stay at the top and bottom.
private class DocumentPreview: QLPreviewController {
    @available(iOS 27.1, *)
    override var preferredVerticalBarBehavior: UIVerticalBarBehavior { .disabled }
}

/// Quick Look offers Share at the top until an editable picture has loaded, then sets new buttons with Markup, at the
/// bottom on an iPhone. Without the first Share, nothing moves.
private final class PicturePreview: DocumentPreview {
    var onGone: (@MainActor () -> Void)?

    deinit {
        if let onGone { Task { @MainActor in onGone() } }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard navigationController?.isBeingPresented == true else { return }
        navigationItem.rightBarButtonItems?.forEach { $0.isHidden = true }
    }

    /// Quick Look sets the same bottom buttons again just after they appear. Animated, that blurs Markup out and back.
    override func setToolbarItems(_ items: [UIBarButtonItem]?, animated: Bool) {
        let names = { (items: [UIBarButtonItem]?) in (items ?? []).map { $0.accessibilityLabel ?? $0.title } }
        super.setToolbarItems(items, animated: animated && names(items) != names(toolbarItems))
    }
}

/// Only an explicit save or share survives dismissal.
final class PageDocument: NSObject, QLPreviewControllerDataSource, @MainActor QLPreviewControllerDelegate,
                                  UIDocumentPickerDelegate, @unchecked Sendable {
    let file: URL
    @MainActor private var retained: PageDocument?
    @MainActor private weak var presenter: UIViewController?
    /// Counts the edits Quick Look has saved, which it reports from its file queue.
    private let saves = OSAllocatedUnfairLock(initialState: 0)
    @MainActor private var savesBeforeLeaving = 0
    @MainActor private var left = false
    @MainActor private weak var controller: UIViewController?
    @MainActor var editable = true
    /// Takes over from offering an edited page for saving. A cancelled document closes unedited.
    @MainActor var onClose: ((_ edited: Bool) -> Void)?

    nonisolated init(data: Data, type: UTType = .pdf, name: String = "Page") throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        file = directory.appending(path: name).appendingPathExtension(for: type)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try data.write(to: file, options: [.atomic, .completeFileProtection])
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    @concurrent static func screenshot(pdf: Data, size: CGSize) async throws -> Data {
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
            guard box.width == size.width, box.height > 0, box.height <= remaining else { throw invalid }
            remaining -= box.height
            bitmap.saveGState()
            bitmap.translateBy(x: -box.minX, y: remaining - box.minY)
            bitmap.clip(to: box)
            bitmap.drawPDFPage(page)
            bitmap.restoreGState()
        }
        // Reject truncated output and single-colour renders, including an empty transparent surface.
        guard remaining == 0, let bytes = bitmap.data,
              memcmp(bytes, bytes.advanced(by: 4), bitmap.bytesPerRow * bitmap.height - 4) != 0,
              let image = bitmap.makeImage() else { throw invalid }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { throw invalid }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw invalid }
        return png as Data
    }

    deinit {
        Task.detached { [file] in try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }

    @MainActor func show(_ controller: UIViewController, from root: UIViewController) {
        guard root.presentedViewController == nil else { return }
        retained = self
        self.controller = controller
        presenter = root
        root.present(controller, animated: true) { [weak self] in
            // UIKit ignores a dismissal until the controller has opened, so one cancelled on its way in goes here.
            if self?.controller !== controller { controller.presentingViewController?.dismiss(animated: false) }
        }
    }

    @MainActor func preview(from root: UIViewController) {
        guard root.presentedViewController == nil else {
            _ = close(edited: false)
            return
        }
        let picture = file.pathExtension != UTType.pdf.preferredFilenameExtension
        let editor = picture && editable ? PicturePreview() : nil
        editor?.onGone = { [weak self] in self?.finish() }
        let preview = editor ?? DocumentPreview()
        preview.dataSource = self
        preview.delegate = self
        guard picture else { return show(preview, from: root) }
        // On its own, Quick Look opens a picture with its controls hidden. In a navigation bar it shows them, and a tap
        // still hides them. Leaving saves the drawing, so the way out is Done.
        let bar = UINavigationController(rootViewController: preview)
        bar.modalPresentationStyle = .fullScreen
        let done = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak bar] _ in bar?.dismiss(animated: true) })
        done.accessibilityLabel = "Done"
        preview.navigationItem.leftBarButtonItem = done
        show(bar, from: root)
    }

    @MainActor func cancel() {
        // Done has closed the picture, and the drawing it saved may cover something private.
        guard !left else { return }
        // A dismissal callback must never present a second controller over the private lock.
        presenter = nil
        // Quick Look opens through a picture of its own beside its view, so what holds both is hidden.
        controller?.viewIfLoaded?.isHidden = true
        controller?.presentationController?.containerView?.isHidden = true
        controller?.presentingViewController?.dismiss(animated: false)
        controller = nil
        retained = nil
        _ = close(edited: false)
    }

    /// The handler may hold the document, and the file stays as long as the document does, so it runs once and goes.
    @MainActor private func close(edited: Bool) -> Bool {
        guard let onClose else { return false }
        self.onClose = nil
        onClose(edited)
        return true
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
                           editingModeFor item: any QLPreviewItem) -> QLPreviewItemEditingMode {
        editable ? .updateContents : .disabled
    }
    nonisolated func previewController(_ controller: QLPreviewController, didUpdateContentsOf item: any QLPreviewItem) {
        saves.withLock { $0 += 1 }
        Task { @MainActor in finishIfSaved() }
    }
    func previewControllerWillDismiss(_ controller: QLPreviewController) {
        savesBeforeLeaving = saves.withLock { $0 }
    }
    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        guard controller is PicturePreview else { return finish() }
        left = true
        finishIfSaved()
    }
    /// Closed from a navigation bar, Quick Look saves on its way out and often reports that after it has gone from the
    /// screen. It says nothing when there was nothing to save, but its controller lasts until no report can follow.
    @MainActor private func finishIfSaved() {
        if left, saves.withLock({ $0 }) > savesBeforeLeaving { finish() }
    }
    @MainActor private func finish() {
        retained = nil
        // A saved picture's controller can still go away later, and must not offer it again.
        let root = presenter
        presenter = nil
        let edited = saves.withLock { $0 } > 0
        if !close(edited: edited), edited, let root { export(from: root) }
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { retained = nil }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { retained = nil }
}
