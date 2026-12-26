#if !SWIFT_PACKAGE && os(iOS)
import Foundation
import QuickLook
import SwiftUI
import UIKit
import WebKit
import XCTest
import os
@testable import Xenon
import XenonCore

extension BrowserSessionTests {
    func testAddingUnrecordedSitePurgesExistingAndRestoringWindows() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let hidden = try XCTUnwrap(URL(string: "https://news.example.org/"))
        let other = try XCTUnwrap(URL(string: "https://other.example/"))
        try fixture.write([hidden, other].map { HistoryEntry(title: "Saved", url: $0) }, key: "browser.history.v1")
        let first = fixture.launch()
        let second = fixture.launch(sceneID: "second", sharing: first)
        second.close(second.newTab(url: other))
        second.close(second.newTab(url: hidden))
        // No suspension before the change. The saved history is still on its way.
        first.addUnrecordedSite("example.org")
        XCTAssertEqual(second.recentlyClosed.map(\.url), [other])
        await first.noteLeaving().value
        XCTAssertEqual(first.history.map(\.url), [other])
        let restored = fixture.launch(sceneID: "second")
        await restored.finishRestoration()
        XCTAssertEqual(restored.unrecordedSites, ["example.org"])
        XCTAssertEqual(restored.recentlyClosed.map(\.url), [other])
        await restored.removeUnrecordedSite("example.org")
        XCTAssertEqual(restored.history.map(\.url), [other])
        let tab = try XCTUnwrap(restored.selectedTab)
        tab.onNavigation?(tab, hidden, "New visit", true)
        XCTAssertEqual(restored.history.map(\.url), [hidden, other])
        XCTAssertEqual(restored.history.first?.visitCount, 1)
        await restored.noteLeaving().value
    }

    func testUnrecordedSiteRemovalWaitsForInterruptedCleanup() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // The rule made it to disk before either the window or the library finished saving.
        let hidden = try XCTUnwrap(URL(string: "https://news.example.org/"))
        let other = try XCTUnwrap(URL(string: "https://other.test/"))
        let closed = [hidden, other].map { BrowserStore.ClosedTab(id: UUID(), title: "Closed", url: $0) }
        try fixture.write(["example.org"], key: "browser.unrecordedSites.v1")
        try fixture.write(closed, key: "browser.recentlyClosed.v1")
        try fixture.write([HistoryEntry(title: "Saved", url: hidden)], key: "browser.history.v1")
        let browser = fixture.launch()
        XCTAssertEqual(browser.recentlyClosed.map(\.url), [other])
        await browser.removeUnrecordedSite("example.org")
        // If interrupted now, even a saved removal must not reveal either old record.
        XCTAssertTrue(try fixture.read([HistoryEntry].self, key: "browser.history.v1").isEmpty)
        XCTAssertEqual(try fixture.read([BrowserStore.ClosedTab].self, key: "browser.recentlyClosed.v1").map(\.url), [other])
        await browser.noteLeaving().value
        XCTAssertTrue(try fixture.read([String].self, key: "browser.unrecordedSites.v1").isEmpty)
    }

    func testUnrecordedSitesLockRejectsLateRepliesAndGuardsRemoval() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var approvals = [false, true, true, false, true, true]
        var background: (() -> Void)?
        var prompts = 0
        let browser = await fixture.browser { _ in
            prompts += 1
            background?()
            return approvals.removeFirst()
        }
        await browser.setUnrecordedSitesLock(true)
        browser.noteBackgrounding()
        browser.returnToForeground()
        browser.addUnrecordedSite("example.org")
        XCTAssertEqual(prompts, 0)
        XCTAssertTrue(browser.unrecordedSitesLocked)
        await browser.resumeRecording(for: "news.example.org")
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(browser.unrecordedSites, ["example.org"])
        background = { browser.noteBackgrounding() }
        await browser.unlockUnrecordedSites()
        background = nil
        browser.returnToForeground()
        XCTAssertTrue(browser.unrecordedSitesLocked)
        await browser.unlockUnrecordedSites()
        XCTAssertFalse(browser.unrecordedSitesLocked)
        await browser.setUnrecordedSitesLock(false)
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertTrue(browser.unrecordedSitesLocked)
        await browser.resumeRecording(for: "news.example.org")
        XCTAssertTrue(browser.unrecordedSites.isEmpty)
        XCTAssertTrue(browser.unrecordedSitesLocked)
        await browser.setUnrecordedSitesLock(false)
        browser.noteBackgrounding()
        XCTAssertFalse(browser.unrecordedSitesLocked)
    }

    func testUnrecordedVisitsStayOutOfActivityButSupportUndo() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        try fixture.write(["example.org"], key: "browser.unrecordedSites.v1")
        let browser = await fixture.browser()
        let start = try XCTUnwrap(browser.selectedTab)
        let other = try XCTUnwrap(URL(string: "https://notexample.org/"))
        start.onNavigation?(start, other, "Other", true)
        let hidden = try XCTUnwrap(URL(string: "https://news.example.org/article"))
        let page = browser.newTab(url: hidden)
        page.onNavigation?(page, hidden, "News", true)
        browser.toggleBookmark("News", hidden)
        let ranked = await browser.suggestions(for: "news.example", in: start).value
        XCTAssertTrue(ranked.pages(besides: []).isEmpty)
        XCTAssertTrue(ranked.sites.isEmpty)
        XCTAssertTrue(browser.suggestedTabs(in: start).isEmpty)
        XCTAssertEqual(browser.history.map(\.url), [other])
        browser.close(page)
        XCTAssertTrue(browser.recentlyClosed.isEmpty)
        await browser.noteLeaving().value
        XCTAssertNil(fixture.defaults.data(forKey: "browser.recentlyClosed.v1"))
        browser.undoClose()
        XCTAssertEqual(browser.selectedTab?.url, hidden)
        await browser.noteLeaving().value
        XCTAssertEqual(try fixture.read([HistoryEntry].self, key: "browser.history.v1").map(\.url), [other])
    }

    func testFullPageScreenshotKeepsOneCopyOfEachBandInTheSplitTab() async throws {
        try await withScreenshotPage { browser, tab, view, root in
            let offset = view.scrollView.contentOffset
            let zoom = view.scrollView.zoomScale
            XCTAssertGreaterThan(offset.y, view.bounds.height)
            await tab.shareScreenshot(haptics: browser.haptics)
            let file = try XCTUnwrap(tab.presentedDocument?.file)
            await waitForPageOutput(in: root)
            let sheet = try XCTUnwrap(root.presentedViewController as? UIActivityViewController)
            XCTAssertTrue(sheet.presentingViewController === root)
            // A compact presentation adapts to a sheet and need not retain a popover anchor.
            if root.traitCollection.horizontalSizeClass == .regular && root.traitCollection.verticalSizeClass == .regular {
                XCTAssertTrue(sheet.popoverPresentationController?.sourceView === view)
            }
            XCTAssertNil(browser.selectedTab?.presentedDocument)
            XCTAssertEqual(view.scrollView.contentOffset, offset)
            XCTAssertEqual(view.scrollView.zoomScale, zoom)
            let data = try Data(contentsOf: file)
            XCTAssertTrue(data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
            let image = try XCTUnwrap(UIImage(data: data)?.cgImage)
            XCTAssertEqual(image.width, Int(view.bounds.width.rounded()))
            XCTAssertEqual(image.height, 15_000)
            // Black sticky header, red top, green middle and blue footer across WebKit's PDF page break.
            XCTAssertEqual(try bands(of: image), [0, 4, 2, 1])
            sheet.completionWithItemsHandler?(nil, false, nil, nil)
            XCTAssertNil(tab.presentedDocument)
        }
    }

    /// The colours down the middle column, one bit each for red, green and blue, with adjacent equal rows merged.
    private func bands(of image: CGImage) throws -> [Int] {
        try pixels(height: image.height) {
            $0.draw(image, in: CGRect(x: -image.width / 2, y: 0, width: image.width, height: image.height))
        }.reduce(into: []) { bands, pixel in
            let rgb = (pixel.red > 128 ? 4 : 0) | (pixel.green > 128 ? 2 : 0) | (pixel.blue > 128 ? 1 : 0)
            if bands.last != rgb { bands.append(rgb) }
        }
    }

    func testPrivateLockCancelsPendingScreenshotEvenAfterUnlock() async throws {
        try await withScreenshotPage { browser, tab, _, root in
            // Start synchronously through WebKit's first suspension. Lock before it can reply.
            guard #available(iOS 26, *) else { throw XCTSkip("Requires Task.immediate") }
            let capture = Task.immediate { await tab.shareScreenshot(haptics: browser.haptics) }
            XCTAssertNotNil(tab.screenshotID)
            browser.noteBackgrounding()
            XCTAssertTrue(browser.isLocked(tab))
            browser.returnToForeground()
            await browser.unlockPrivate()
            XCTAssertFalse(browser.isLocked(tab))
            await capture.value
            XCTAssertNil(root.presentedViewController)
            XCTAssertNil(tab.presentedDocument)
        }
    }

    func testOversizedPageRefusesScreenshotWithoutSharingAPartialImage() async throws {
        try await withScreenshotPage(height: 100_000) { browser, tab, _, root in
            await tab.shareScreenshot(haptics: browser.haptics)
            let error = try XCTUnwrap(root.presentedViewController as? UIAlertController)
            XCTAssertEqual(error.message, "This page is too large for a full page screenshot.")
            XCTAssertNil(tab.presentedDocument)
        }
    }

    func testScreenshotOfAPageScrollingInAPanelHoldsAllOfThePanel() async throws {
        try await checkPanelScreenshot("<main style='flex:1;overflow-y:auto'>\(panelRows)</main>")
    }

    func testScreenshotOfAPageScrollingInAFrameHoldsAllOfTheFrame() async throws {
        try await checkPanelScreenshot("<iframe style='flex:1;border:0' srcdoc=\"<body style='margin:0'>\(panelRows)\"></iframe>")
    }

    private var panelRows: String { "<div style='height:4000px;background:red'></div><div style='height:1000px;background:blue'></div>" }

    private func checkPanelScreenshot(_ panel: String) async throws {
        // The page redraws every frame, as one with a spinner does, which makes WebKit drop a zoom set in one step.
        try await withPanelPage("""
            <header style='height:60px;background:lime'></header>\(panel)
            <script>(function draw(frame) {
                document.querySelector('header').style.opacity = frame % 2 ? 1 : 0.9;
                requestAnimationFrame(() => draw(frame + 1));
            })(0)</script>
            """) { browser, tab, view, root in
            let scroller = try XCTUnwrap(panelScroller(in: view.scrollView))
            let place = "(document.querySelector('main')?.scrollTop ?? frames[0].scrollY)"
            @MainActor func page(reaches condition: String) async throws -> Bool {
                try await view.callAsyncJavaScript("""
                    for (let frame = 0; frame < 60; frame++) {
                        if (\(condition)) return true;
                        await new Promise(requestAnimationFrame);
                    }
                    return false;
                    """, contentWorld: .page) as? Bool == true
            }
            view.scrollView.setZoomScale(1.5, animated: true)
            let pinched = try await page(reaches: "visualViewport.scale === 1.5")
            XCTAssertTrue(pinched)
            view.scrollView.contentOffset = CGPoint(x: 40, y: 70)
            scroller.setContentOffset(CGPoint(x: 0, y: 900), animated: false)
            let scrolled = try await page(reaches: "\(place) === 900")
            XCTAssertTrue(scrolled)
            XCTAssertEqual(view.scrollView.zoomScale, 1.5, "The page must start pinched")
            XCTAssertEqual(view.scrollView.contentOffset.y, 70, "The page must start scrolled")
            let host = try XCTUnwrap(view.superview)
            let (offset, frame, panelHeight, views) = (view.scrollView.contentOffset, view.frame, scroller.bounds.height, host.subviews)
            await tab.shareScreenshot(haptics: browser.haptics)
            let restored = try XCTUnwrap(panelScroller(in: view.scrollView), "The panel must scroll again")
            XCTAssertEqual(restored.contentOffset.y, 900)
            XCTAssertEqual(restored.bounds.height, panelHeight)
            let kept = try await view.evaluateJavaScript(place) as? Double
            XCTAssertEqual(kept, 900, "The page must keep its place in the panel")
            XCTAssertEqual(view.scrollView.zoomScale, 1.5, "The page must stay pinched")
            XCTAssertEqual(view.scrollView.contentOffset, offset)
            XCTAssertEqual(view.frame, frame)
            XCTAssertEqual(host.subviews, views, "The still picture must leave with the capture")
            await waitForPageOutput(in: root)
            XCTAssertTrue(root.presentedViewController is UIActivityViewController)
            let file = try XCTUnwrap(tab.presentedDocument?.file)
            let image = try XCTUnwrap(UIImage(contentsOfFile: file.path)?.cgImage)
            XCTAssertEqual(image.height, 5060, "The image must hold the header and all of the panel")
            // Green header, then the panel from its red top to its blue end.
            XCTAssertEqual(try bands(of: image), [2, 4, 1])
        }
    }

    func testCancellingAPanelScreenshotReturnsThePageWhileWebKitIsHeld() async throws {
        try await withPanelPage("<main style='flex:1;overflow-y:auto'>\(panelRows)</main>") { browser, tab, view, root in
            let host = try XCTUnwrap(view.superview)
            let ended = expectation(description: "The capture ended while WebKit was held")
            ended.isInverted = true
            let capture = Task {
                await tab.shareScreenshot(haptics: browser.haptics)
                ended.fulfill()
            }
            for _ in 0..<120 where panelScroller(in: view.scrollView) != nil {
                _ = try await view.callAsyncJavaScript("await new Promise(requestAnimationFrame)", contentWorld: .page)
            }
            // The page stops answering once the panel has opened up, which leaves WebKit's drawing of it pending.
            view.evaluateJavaScript("for (const end = performance.now() + 10000; performance.now() < end;);", completionHandler: nil)
            await fulfillment(of: [ended], timeout: 2)
            XCTAssertNil(panelScroller(in: view.scrollView), "The panel must have opened up")
            XCTAssertNotEqual(host.subviews, [view], "A still picture must cover the page")
            tab.cancelScreenshot()
            let returned = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { host.subviews == [view] }
            }, object: nil)
            returned.expectationDescription = "The still picture left before WebKit answered"
            await fulfillment(of: [returned], timeout: 5)
            XCTAssertEqual(view.frame, host.bounds)
            await capture.value
            XCTAssertNil(root.presentedViewController)
        }
    }

    func testScreenshotOfAPanelThatCannotOpenUpSaysOnlyTheVisibleAreaWasCaptured() async throws {
        try await withPanelPage("""
            <main style="overflow-y:auto">\(panelRows)</main>
            <script>document.querySelector('main').style.height = innerHeight * .8 + 'px'</script>
            """) { browser, tab, view, root in
            let frame = view.frame
            await tab.shareScreenshot(haptics: browser.haptics)
            await waitForPageOutput(in: root)
            let notice = try XCTUnwrap(root.presentedViewController as? UIAlertController,
                                       "The share sheet offered one screen as the whole page")
            XCTAssertEqual(notice.title, "Only the visible area was captured")
            XCTAssertEqual(notice.actions.map(\.title), ["Cancel", "Share"])
            XCTAssertEqual(view.frame, frame)
            let file = try XCTUnwrap(tab.presentedDocument?.file)
            let image = try XCTUnwrap(UIImage(contentsOfFile: file.path)?.cgImage)
            XCTAssertEqual(image.height, Int(view.scrollView.contentSize.height.rounded(.up)))
        }
    }

    func testASmallScrollingBoxDoesNotInterruptAScreenshot() async throws {
        try await withPanelPage("""
            <div style="height:120px;overflow-y:auto"><div style="height:2000px;background:lime"></div></div>
            """) { browser, tab, view, root in
            XCTAssertNotNil(panelScroller(in: view.scrollView))
            await tab.shareScreenshot(haptics: browser.haptics)
            await waitForPageOutput(in: root)
            XCTAssertTrue(root.presentedViewController is UIActivityViewController)
        }
    }

    private func panelScroller(in view: UIView) -> UIScrollView? {
        for child in view.subviews {
            if let scroll = child as? UIScrollView, scroll.contentSize.height > scroll.bounds.height { return scroll }
            if let scroll = panelScroller(in: child) { return scroll }
        }
        return nil
    }

    /// A document exactly one screen tall, handed over once its inner scroller is on screen.
    private func withPanelPage(_ body: String,
                               check: (BrowserStore, BrowserTab, WKWebView, UIViewController) async throws -> Void) async throws {
        try await withScreenshotPage(html: """
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
            <body style="margin:0;height:100vh;display:flex;flex-direction:column">\(body)
            """, ready: { [self] in panelScroller(in: $0.scrollView) != nil }, check: check)
    }

    private func withScreenshotPage(height: Int = 15_000,
                                    check: (BrowserStore, BrowserTab, WKWebView, UIViewController) async throws -> Void) async throws {
        try await withScreenshotPage(html: """
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
            <style>body{margin:0;height:\(height)px;background:blue}
            header{position:sticky;top:0;height:50px;background:black}
            main{height:4950px;background:red}section{height:5000px;background:lime}</style>
            <header></header><main></main><section></section>
            """, ready: { $0.scrollView.contentSize.height == CGFloat(height) }) { browser, tab, view, root in
            view.scrollView.setContentOffset(CGPoint(x: 0, y: 6000), animated: false)
            try await check(browser, tab, view, root)
        }
    }

    private func withScreenshotPage(html: String, ready: @escaping @MainActor (WKWebView) -> Bool,
                                    check: (BrowserStore, BrowserTab, WKWebView, UIViewController) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.prepareContentRules()
        await browser.setPrivateLock(true)
        let tab = browser.newTab(isPrivate: true, select: false)
        browser.openInSplitView(tab)
        let local = try LocalPageFixture { _ in ("text/html", Data(html.utf8)) }
        let page = try local.url()
        let view = tab.displayWebView()
        let window = try showing(view)
        let root = try XCTUnwrap(window.rootViewController)
        defer {
            tab.dismissPageOutput()
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        // Give the web view its own pane, independent of the host window's orientation.
        root.view = UIView(frame: window.bounds)
        let host = BrowserWebView.PageHost(frame: CGRect(x: 0, y: 0, width: min(500, window.bounds.width),
                                                         height: window.bounds.height))
        host.addSubview(view)
        root.view.addSubview(host)
        await completedNavigation(of: tab) { tab.load(page) }
        let laidOut = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { ready(view) }
        }, object: nil)
        laidOut.expectationDescription = "WebKit reported the complete page layout"
        await fulfillment(of: [laidOut], timeout: 15)
        try await check(browser, tab, view, root)
    }

    func waitForPageOutput(in root: UIViewController) async {
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated {
                guard let output = root.presentedViewController else { return false }
                return output.viewIfLoaded?.window != nil && !output.isBeingPresented
            }
        }, object: nil)
        await fulfillment(of: [visible], timeout: 15)
    }

    func testPrivateLockDismissesMarkup() async throws {
        try await checkLockedOutput(markup: true)
    }

    /// UIKit ignores a dismissal while the preview is still opening.
    func testPrivateLockDismissesMarkupThatIsStillOpening() async throws {
        try await checkLockedOutput(markup: true, opened: false)
    }

    func testPrivateLockDismissesExport() async throws {
        try await checkLockedOutput(markup: false)
    }

    func testMarkupSavedFromQuickLooksFileQueueOffersTheEditedPDF() async throws {
        try await withPageOutput(markup: true) { _, _, _, root, output in
            let preview = try XCTUnwrap(output as? QLPreviewController)
            nonisolated(unsafe) let delegate = try XCTUnwrap(preview.delegate)
            nonisolated(unsafe) let item = try XCTUnwrap(preview.currentPreviewItem)
            // Quick Look rewrites the file through a file coordinator, and reports the save from its queue.
            await withCheckedContinuation { reported in
                DispatchQueue.global().async {
                    delegate.previewController?(preview, didUpdateContentsOf: item)
                    reported.resume()
                }
            }
            root.dismiss(animated: false)
            let exporting = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { root.presentedViewController is UIDocumentPickerViewController }
            }, object: nil)
            exporting.expectationDescription = "The edited page is offered for saving"
            await fulfillment(of: [exporting], timeout: 15)
        }
    }

    /// The report form's close handler holds the document it closes, private screenshots included.
    func testClosingAnOpenedAttachmentDeletesItsCopy() async throws {
        var document: PageDocument? = try PageDocument(data: Data("picture".utf8), type: .png)
        let copy = try XCTUnwrap(document?.file.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy))
        var closes: [Bool] = []
        document?.onClose = { [document] edited in withExtendedLifetime(document) { closes.append(edited) } }
        document?.previewControllerDidDismiss(QLPreviewController())
        document = nil
        XCTAssertEqual(closes, [false])
        let deleted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !FileManager.default.fileExists(atPath: copy)
        }, object: nil)
        deleted.expectationDescription = "The copy goes away with the closed picture"
        await fulfillment(of: [deleted], timeout: 5)
    }

    private func checkLockedOutput(markup: Bool, opened: Bool = true) async throws {
        try await withPageOutput(markup: markup, opened: opened) { browser, tab, data, root, output in
            // Two in-flight PDF generations can finish after the first viewer is already visible.
            let second = try PageDocument(data: data)
            tab.present(second, markup: !markup)
            XCTAssertTrue(root.presentedViewController === output)
            browser.noteBackgrounding()
            XCTAssertTrue(browser.isLocked(tab))
            XCTAssertTrue(output.view.isHidden, "The private document must be hidden as soon as the tab locks")
            let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                MainActor.assumeIsolated { root.presentedViewController == nil }
            }, object: nil)
            await fulfillment(of: [dismissed], timeout: 15)
        }
    }

    private func withPageOutput(markup: Bool, opened: Bool = true, check: (BrowserStore, BrowserTab, Data, UIViewController,
                                                      UIViewController) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.setPrivateLock(true)
        let tab = browser.newTab(isPrivate: true)
        let view = tab.displayWebView()
        let window = try showing(view)
        let root = try XCTUnwrap(window.rootViewController)
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 320, height: 480)).pdfData {
            $0.beginPage()
            "Private article".draw(at: CGPoint(x: 10, y: 10), withAttributes: nil)
        }
        let document = try PageDocument(data: data)
        XCTAssertTrue(tab.isDisplayedInWindow() && !tab.isPrivateLocked())
        XCTAssertTrue(tab.loadedWebView?.window === window)
        XCTAssertNil(tab.pageError)
        tab.present(document, markup: markup)
        if opened {
            await waitForPageOutput(in: root)
        } else {
            for _ in 0..<600 where root.presentedViewController == nil { await ScreenRefreshes.wait(1) }
            XCTAssertEqual(root.presentedViewController?.isBeingPresented, true, "The preview must still be opening")
        }
        try await check(browser, tab, data, root, try XCTUnwrap(root.presentedViewController))
    }

    func testPrivateLockNeedsOwnerConfirmationAndRelocksOnBackground() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        var ownerResults = [false, false, true]
        let browser = await fixture.browser { _ in ownerResults.removeFirst() }
        defer { browser.noteLeaving() }
        await browser.setPrivateLock(true)
        let regular = try XCTUnwrap(browser.selectedTab)
        let privateTab = browser.newTab(isPrivate: true)
        browser.openInSplitView(regular)

        browser.noteBackgrounding()
        XCTAssertTrue(browser.isLocked(privateTab))
        XCTAssertFalse(browser.isLocked(regular))
        XCTAssertEqual(browser.splitTab?.id, regular.id)
        XCTAssertEqual(browser.listedTabs(private: false).map(\.id), [regular.id])
        XCTAssertTrue(browser.listedTabs(private: true).isEmpty)

        await browser.unlockPrivate()
        await browser.setPrivateLock(false)
        XCTAssertTrue(browser.isLocked(privateTab))
        XCTAssertTrue(fixture.defaults.bool(forKey: BrowserStore.privateLockKey))
        XCTAssertTrue(browser.listedTabs(private: true).isEmpty)

        await browser.unlockPrivate()
        XCTAssertFalse(browser.isLocked(privateTab))
        XCTAssertEqual(browser.listedTabs(private: true).map(\.id), [privateTab.id])

        browser.select(regular)
        XCTAssertEqual(browser.splitTab?.id, privateTab.id)
        browser.noteBackgrounding()
        XCTAssertTrue(browser.isLocked(try XCTUnwrap(browser.splitTab)))
        XCTAssertTrue(browser.listedTabs(private: true).isEmpty)
        XCTAssertFalse(browser.isLocked(regular))
    }

    func testAnOwnerAnswerFromBeforeBackgroundingCannotUnlockPrivateTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // The app leaves again while the owner prompt is up, and only then does the prompt answer yes.
        // Acting inside the prompt orders the two events without timing how soon the runner starts the unlock.
        var leaveWhileAsking: () -> Void = {}
        var prompts = 0
        let browser = await fixture.browser { _ in
            prompts += 1
            leaveWhileAsking()
            return true
        }
        await browser.setPrivateLock(true)
        let tab = browser.newTab(isPrivate: true)
        browser.noteBackgrounding()
        leaveWhileAsking = { [weak browser] in browser?.noteBackgrounding() }

        await browser.unlockPrivate()
        await browser.noteLeaving().value

        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(browser.isLocked(tab))
        XCTAssertTrue(browser.listedTabs(private: true).isEmpty)
    }

    func testOnlyAForegroundNewTabDismissesUndoAndStillAllowsReopening() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let url = try XCTUnwrap(URL(string: "https://closed.example/"))
        let page = browser.newTab(url: url)
        browser.close(page)
        XCTAssertEqual(browser.undoTabs.map(\.id), [page.id])

        browser.newTab(select: false)
        XCTAssertEqual(browser.undoTabs.map(\.id), [page.id])
        let start = browser.newTab()
        XCTAssertTrue(browser.undoTabs.isEmpty)
        XCTAssertEqual(browser.recentlyClosed.map(\.url), [url])

        browser.perform(.reopenClosedTab, in: start)
        XCTAssertEqual(browser.selectedTab?.url, url)
        await browser.noteLeaving().value
    }

    func testReopeningFromStartPageKeepsTheCurrentTabAndRestoresTheGroupPosition() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let start = try XCTUnwrap(browser.selectedTab)
        browser.newGroup(named: "Work")
        let group = try XCTUnwrap(browser.currentGroup)
        let url = try XCTUnwrap(URL(string: "https://closed.example/"))
        let page = browser.newTab(url: url)
        let neighbor = browser.newTab()
        browser.close(page)
        browser.select(start)
        await browser.noteLeaving().value

        let relaunched = await fixture.browser()
        let original = try XCTUnwrap(relaunched.selectedTab)
        let recent = try XCTUnwrap(relaunched.recentlyClosed.first)
        relaunched.reopen(recent, in: original)
        await relaunched.noteLeaving().value
        XCTAssertEqual(relaunched.currentGroup, group)
        XCTAssertEqual(relaunched.selectedTab?.url, url)
        XCTAssertNil(original.url)
        XCTAssertEqual(relaunched.tabs(inGroup: group).map(\.url), [nil, url, neighbor.url])
        let emptyClosed = await fixture.browser().recentlyClosed.isEmpty
        XCTAssertTrue(emptyClosed)
    }

    func testClosingASetAfterRelaunchPreservesItsPinnedTabsAndTheirSelection() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let group = TabGroup(name: "Reading")
        let keep = try XCTUnwrap(URL(string: "https://keep.example/"))
        let close = try XCTUnwrap(URL(string: "https://close.example/"))
        try fixture.write([group], key: "browser.groups.v1")
        try fixture.write([
            BrowserFixture.Tab(title: "Article", url: keep, group: group.id, selected: true, pinned: true),
            BrowserFixture.Tab(title: "Article", url: close, group: group.id, selected: nil)
        ], key: "browser.session.v1")
        let browser = await fixture.browser()
        browser.close(Set(browser.listedTabs(private: false).map(\.id)))
        await browser.noteLeaving().value
        XCTAssertEqual(browser.tabs.map(\.url), [keep])
        XCTAssertEqual(browser.recentlyClosed.map(\.url), [close])
        let restored = await fixture.browser()
        XCTAssertEqual(restored.selectedTab?.url, keep)
        XCTAssertEqual(restored.currentGroup, group.id)
    }

    func testTheFrontCardOfTheStackOffersVoiceOverTheNextTab() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        try fixture.write([
            BrowserFixture.Tab(title: "First", url: nil, group: nil, selected: true),
            BrowserFixture.Tab(title: "Second", url: nil, group: nil, selected: nil)
        ], key: "browser.session.v1")
        let browser = await fixture.browser()
        browser.tabs[0].title = "First"
        browser.tabs[1].title = "Second"
        // SwiftUI builds its accessibility tree only for an assistive app.
        let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
        let state = try XCTUnwrap(dlsym(library, "_AXSAutomationEnabled"))
        let change = try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled"))
        let wasOn = unsafeBitCast(state, to: (@convention(c) () -> Int32).self)()
        let turn = unsafeBitCast(change, to: (@convention(c) (Int32) -> Void).self)
        turn(1)
        defer { turn(wasOn) }
        let window = try await showingOverview(of: browser, in: fixture)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        func elements(_ node: NSObject) -> [NSObject] {
            let children = (node.accessibilityElements as? [NSObject]) ?? (node as? UIView)?.subviews ?? []
            return [node] + children.flatMap(elements)
        }
        // The cards join the tree a moment after they are drawn.
        let read = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated { elements(window).contains { $0.accessibilityLabel == "First" } }
        }, object: nil)
        await fulfillment(of: [read], timeout: 15)
        let actions = elements(window).filter { $0.accessibilityLabel == "First" }
            .flatMap { $0.accessibilityCustomActions ?? [] }.map(\.name)
        XCTAssertTrue(actions.contains("Next Tab"), "The front card offers \(actions)")
        XCTAssertFalse(actions.contains("Previous Tab"), "The first card has no tab before it")
    }

    func testSearchAndReorderUseTabIdentityWithinTheUnlockedSide() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let main = try XCTUnwrap(browser.selectedTab)
        browser.newGroup(named: "Weekends")
        let blank = try XCTUnwrap(browser.selectedTab)
        let first = browser.newTab(url: URL(string: "https://news.example/one"))
        let second = browser.newTab(url: URL(string: "https://news.example/two"))
        first.title = "Travel"
        second.title = "Travel"
        let secret = browser.newTab(isPrivate: true, url: first.url)
        secret.title = first.title
        let found = browser.listedTabs(in: main.set, matching: "travel")
        XCTAssertEqual(found.map(\.id), [first.id, second.id])
        XCTAssertEqual(browser.listedTabs(in: main.set, matching: "NEWS.example").map(\.id), [first.id, second.id])
        XCTAssertEqual(browser.listedTabs(in: main.set, matching: "weekend").map(\.id), [blank.id, first.id, second.id])
        XCTAssertEqual(browser.listedTabs(in: secret.set, matching: "Travel").map(\.id), [secret.id])
        fixture.defaults.set(true, forKey: BrowserStore.privateLockKey)
        XCTAssertTrue(browser.listedTabs(in: secret.set, matching: "Travel").isEmpty)
        XCTAssertFalse(browser.reorder(secret.id, onto: first.id))
        browser.select(found[1])
        XCTAssertEqual(browser.currentGroup, first.group)
        XCTAssertTrue(browser.reorder(second.id, onto: first.id))
        browser.togglePin(first)
        XCTAssertFalse(browser.reorder(second.id, onto: first.id))
        XCTAssertEqual(browser.siblings(of: first).map(\.id), [first.id, blank.id, second.id])
        browser.togglePin(first)
        XCTAssertTrue(browser.reorder(second.id, onto: blank.id))
        await browser.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertEqual(restored.listedTabs(private: false).map(\.url), [first.url, second.url, nil])
        XCTAssertEqual(restored.selectedTab?.url, second.url)
    }

    func testRemovingAGroupKeepsItsPagesAndSplitWithoutChangingSelection() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let main = try XCTUnwrap(browser.selectedTab)
        browser.newGroup(named: "Reading")
        let group = try XCTUnwrap(browser.currentGroup)
        let first = try XCTUnwrap(browser.selectedTab)
        let second = browser.newTab(url: URL(string: "https://second.example/"))
        browser.openInSplitView(first)
        browser.deleteGroup(group)
        await browser.noteLeaving().value
        XCTAssertTrue(browser.groups.isEmpty)
        XCTAssertNil(browser.currentGroup)
        XCTAssertEqual(browser.tabs(inGroup: nil).map(\.id), [main.id, first.id, second.id])
        XCTAssertEqual(browser.selectedTab?.id, second.id)
        XCTAssertEqual(browser.splitTab?.id, first.id)
        let restored = await fixture.browser()
        XCTAssertEqual(restored.tabs(inGroup: nil).map(\.url), [nil, nil, second.url])
        XCTAssertEqual(restored.selectedTab?.url, second.url)
        XCTAssertTrue(restored.recentlyClosed.isEmpty)
    }

    func testClosingGroupMembersKeepsPinsAndRecoversOnlyEligiblePages() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let main = try XCTUnwrap(browser.selectedTab)
        browser.newGroup(named: "Same")
        let empty = try XCTUnwrap(browser.currentGroup)
        browser.move([try XCTUnwrap(browser.selectedTabID)], toGroup: nil)
        XCTAssertNil(browser.selectedTab)
        XCTAssertTrue(browser.tabs(inGroup: empty).isEmpty)
        browser.newGroup(named: "Same")
        let reading = try XCTUnwrap(browser.currentGroup)
        browser.renameGroup(reading, to: "  Articles ")
        browser.moveGroup(reading, by: -1)
        let pinned = try XCTUnwrap(browser.selectedTab)
        browser.togglePin(pinned)
        let article = browser.newTab(url: URL(string: "https://news.example/"))
        browser.openInSplitView(main)
        await browser.noteLeaving().value
        let restoredGroups = await fixture.browser().groups.map(\.name)
        XCTAssertEqual(restoredGroups, ["Articles", "Same"])

        browser.deleteGroup(empty, closingTabs: true)
        XCTAssertEqual(browser.selectedTab?.id, article.id)
        browser.deleteGroup(reading, closingTabs: true)
        await browser.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertTrue(restored.groups.isEmpty)
        XCTAssertEqual(restored.tabs.map(\.isPinned), [true, false, false])
        XCTAssertEqual(restored.recentlyClosed.map(\.url), [article.url])
        XCTAssertEqual(browser.splitTabID, main.id)
        XCTAssertEqual(browser.selectedTabID, browser.tabs.last?.id)
        browser.undoClose()
        XCTAssertEqual(browser.selectedTab?.url, article.url)
        XCTAssertNil(browser.currentGroup)
        XCTAssertEqual(browser.tabs.map(\.url), [nil, nil, nil, article.url])
        await browser.noteLeaving().value
    }

    func testOnlyAnActiveNewTabPreparesWebKitBeforeTheFirstAddress() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.noteLeaving() }
        let start = try XCTUnwrap(browser.selectedTab)
        let background = browser.newTab(select: false)
        XCTAssertNil(start.loadedWebView)
        XCTAssertNil(background.loadedWebView)
        XCTAssertEqual(browser.tabOpenEvents, 0)

        let blank = browser.newTab(in: TabSet(isPrivate: true, group: nil))
        XCTAssertEqual(browser.tabOpenEvents, 1)
        let prepared = try XCTUnwrap(blank.loadedWebView)
        XCTAssertFalse(prepared.configuration.websiteDataStore.isPersistent)
        XCTAssertNil(prepared.url)
        XCTAssertFalse(prepared.isLoading)
        // The first address waits for its page's scripts, so they are read and installed while the keyboard comes up.
        let read = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in blank.pageScriptsReady }, object: nil)
        let outcome = await XCTWaiter().fulfillment(of: [read], timeout: 15)
        XCTAssertEqual(outcome, .completed, "A new tab left its page scripts for the first address to read")
        // Snapshot script identities eagerly: WebKit's userScripts getter can alias its live mutable array.
        let installed = prepared.configuration.userContentController.userScripts.map { (id: ObjectIdentifier($0), source: $0.source) }
        XCTAssertTrue(installed.contains { $0.source.contains("__xenonSetDark") },
                      "A new tab must install its dark page script before reporting page scripts ready")
        XCTAssertTrue(installed.contains { $0.source.contains("Readability") },
                      "A new tab must install its reader script before reporting page scripts ready")
        // When privacy settings first arrive after prewarm, append the small privacy script without
        // removing and re-sending the prewarmed page scripts over IPC.
        blank.configurePrivacy(ruleList: nil, filters: [], settings: browser.preferences.privacy)
        let afterPrivacy = prepared.configuration.userContentController.userScripts.map { (id: ObjectIdentifier($0), source: $0.source) }
        XCTAssertTrue(afterPrivacy.contains { $0.source.contains("globalPrivacyControl") },
                      "Privacy settings must install the privacy script")
        XCTAssertEqual(afterPrivacy.count, installed.count + 1)
        XCTAssertTrue(afterPrivacy.map(\.id).starts(with: installed.map(\.id)),
                      "Initial privacy settings must append without removing and reinstalling prewarmed page scripts")
        // Applying unchanged privacy settings must keep every installed script intact.
        blank.configurePrivacy(ruleList: nil, filters: [], settings: browser.preferences.privacy)
        let afterRepeatIDs = prepared.configuration.userContentController.userScripts.map(ObjectIdentifier.init)
        XCTAssertEqual(afterRepeatIDs, afterPrivacy.map(\.id),
                       "Unchanged privacy settings must not reinstall user scripts")
        browser.select(start)
        XCTAssertNil(blank.loadedWebView)
        fixture.defaults.set(true, forKey: BrowserStore.privateLockKey)
        XCTAssertTrue(browser.isLocked(blank))
        // A background private tab stays locked and does not prewarm.
        XCTAssertNil(browser.newTab(isPrivate: true, select: false).loadedWebView)
        XCTAssertEqual(browser.tabOpenEvents, 1)
        // A fresh active private search opens unlocked and prewarms WebKit while existing private tabs stay locked.
        let freshPrivate = browser.newTab(isPrivate: true)
        XCTAssertFalse(browser.isLocked(freshPrivate))
        XCTAssertNotNil(freshPrivate.loadedWebView)
        XCTAssertEqual(browser.tabOpenEvents, 2)
        XCTAssertTrue(browser.recentlyClosed.isEmpty)
    }

    /// The toolbar, its editor and the page menu offer the same action by the same name and picture.
    func testToolbarButtonsShareTheirPageMenuItemsNameAndSymbol() {
        let pairs: [(ToolbarButton, PageMenuItem)] = [
            (.share, .share), (.bookmarks, .bookmarks), (.history, .history), (.reader, .reader), (.find, .find),
            (.addBookmark, .bookmark), (.addReadingList, .readingList), (.translate, .translate),
            (.darkPage, .darkPage), (.desktopSite, .desktopSite), (.contentBlockers, .contentBlockers),
            (.hideToolbars, .hideToolbar), (.favorites, .favorites), (.downloads, .downloads),
            (.siteSettings, .shields), (.moveAside, .moveAside), (.pageZoom, .zoom),
            (.fullPageScreenshot, .fullPageScreenshot), (.printPage, .printPage), (.exportPDF, .exportPDF),
            (.markup, .markup), (.listen, .listen)
        ]
        for (button, item) in pairs {
            XCTAssertEqual(button.title, item.title)
            XCTAssertEqual(button.symbol, item.symbol, button.title)
        }
    }

    func testHapticStrengthScalesControlsAndPullStagesWithoutReplaying() throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let haptics = BrowserHaptics(defaults: fixture.defaults)
        var impacts: [BrowserHaptics.Impact] = []
        haptics.output = { impacts.append($0) }
        var activations = 0
        let control = BrowserControl(title: "Done", symbol: "checkmark") { activations += 1 }
        let tap = control.activation(using: haptics)
        let toolbar = haptics.toolbarAction(.settings) { activations += 1 }
        let silent = BrowserControl(dismissing: "Cancel") { activations += 1 }.activation(using: haptics)
        tap()
        let initial = try XCTUnwrap(impacts.first)
        var previous: [CGFloat] = []
        for strength in BrowserHaptics.Strength.allCases {
            impacts.removeAll()
            fixture.defaults.set(strength.rawValue, forKey: BrowserHaptics.Strength.key)
            silent()
            XCTAssertTrue(impacts.isEmpty)
            tap()
            toolbar()
            haptics.play(.tap)
            haptics.play(.pickup)
            haptics.play(.swipeOrBulkClose)
            for stage in [BrowserLayout.PullStage.first, .middle, .last, .armed, .resting] {
                haptics.play(.pull(stage))
            }
            if strength == .off {
                XCTAssertTrue(impacts.isEmpty)
                continue
            }
            XCTAssertEqual(impacts.map(\.style), [.light, .light, .light, .light, .medium, .light, .light, .light, .rigid])
            guard impacts.count == 9 else { return }
            XCTAssertEqual(impacts[0], impacts[1])
            XCTAssertEqual(impacts[0], impacts[2])
            XCTAssertEqual(impacts[0], impacts[3])
            if strength == .standard { XCTAssertEqual(impacts[0], initial) }
            let levels = impacts.map(\.intensity)
            XCTAssertLessThan(levels[0], levels[4])
            XCTAssertTrue(zip(levels.dropFirst(5), levels.dropFirst(6)).allSatisfy { $0 < $1 })
            XCTAssertTrue(levels.allSatisfy { $0 > 0 && $0 <= 1 })
            XCTAssertTrue(zip(previous, levels).allSatisfy { $0 < $1 })
            previous = levels
        }
        XCTAssertEqual(activations, 13)
    }

    func testHapticsConfirmOnlyCommittedActionsInTheirWindow() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = fixture.launch()
        let other = fixture.launch(sceneID: "other", sharing: browser)
        var local: [BrowserHaptics.Impact] = [], remote: [BrowserHaptics.Impact] = []
        browser.haptics.output = { local.append($0) }
        other.haptics.output = { remote.append($0) }
        await browser.finishRestoration()
        await other.finishRestoration()
        let tab = try XCTUnwrap(browser.selectedTab)
        let url = try XCTUnwrap(URL(string: "https://example.test/page"))
        let privateTab = browser.newTab(isPrivate: true, select: false)
        browser.togglePin(privateTab)
        browser.haptics.toolbarAction(.addBookmark) { browser.toggleBookmark(for: tab) }()
        browser.undoClose()
        XCTAssertTrue(local.isEmpty)
        browser.togglePin(tab)
        browser.togglePin(tab)
        XCTAssertEqual(local.count, 2)
        let page = Bookmark(title: "Page", url: url)
        browser.haptics.toolbarAction(.addBookmark) { browser.keepBookmark(page) }()
        browser.keepBookmark(page)
        browser.removeBookmark(page)
        browser.removeBookmark(page)
        XCTAssertEqual(local.count, 4)
        browser.haptics.toolbarAction(.addReadingList) { browser.toggleReadingList("Page", url) }()
        browser.removeReading(try XCTUnwrap(browser.readingList.first))
        XCTAssertEqual(local.count, 6)
        XCTAssertTrue(remote.isEmpty)
        fixture.defaults.set("Strong", forKey: BrowserHaptics.Strength.key)
        other.toggleBookmark("Page", url)
        XCTAssertEqual(remote.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(remote.first).intensity, try XCTUnwrap(local.first).intensity)
        XCTAssertEqual(local.count, 6)
        fixture.defaults.set("Off", forKey: BrowserHaptics.Strength.key)
        browser.close(tab)
        XCTAssertEqual(browser.tabCloseEvents, 1)
        XCTAssertEqual(local.count, 6)
        fixture.defaults.set("Standard", forKey: BrowserHaptics.Strength.key)
        browser.undoClose()
        browser.undoClose()
        XCTAssertEqual(local.count, 7)
        XCTAssertEqual(remote.count, 1)
        await browser.noteLeaving().value
        await other.noteLeaving().value
    }

    func testSwipeCloseUsesStrongerFeedbackThanTappingClose() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let start = try XCTUnwrap(browser.selectedTab)
        var impacts: [BrowserHaptics.Impact] = []
        browser.haptics.output = { impacts.append($0) }
        let card = browser.newTab()
        browser.close(card, swiped: true)
        let close = BrowserControl(title: "Close", symbol: "xmark", feedback: .actionOwned) { browser.close(start) }
        close.activation(using: browser.haptics)()
        XCTAssertEqual(impacts.map(\.style), [.light, .medium, .soft])
        XCTAssertGreaterThan(try XCTUnwrap(impacts.first { $0.style == .medium }).intensity,
                             try XCTUnwrap(impacts.last).intensity)
        await browser.noteLeaving().value
    }

    func testBulkCloseWritesOnlyTheFinalSessionAndTenMostRecentTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let group = TabGroup(name: "Work")
        let pages = try (0...21).map { index in
            BrowserFixture.Tab(title: "Page \(index)", url: try XCTUnwrap(URL(string: "about:blank#page\(index)")),
                               group: index == 0 ? nil : group.id, selected: index == 7 ? true : nil)
        }
        try fixture.write([group], key: "browser.groups.v1")
        try fixture.write(pages, key: "browser.session.v1")
        let browser = await fixture.browser()
        let survivor = browser.tabs[21]
        browser.openInSplitView(survivor)
        let sessionWrites = fixture.defaults.writeCount("browser.session.v1")
        let recentWrites = fixture.defaults.writeCount("browser.recentlyClosed.v1")

        let batch = Set(browser.tabs[1...20].map(\.id))
        var impacts: [BrowserHaptics.Impact] = []
        browser.haptics.output = { impacts.append($0) }
        browser.close(batch)
        XCTAssertEqual(browser.tabCloseEvents, 1)
        browser.close(batch)
        XCTAssertEqual(impacts.map(\.style), [.medium])
        XCTAssertEqual(browser.tabCloseEvents, 1)
        await browser.noteLeaving().value

        XCTAssertEqual(browser.tabs.map(\.url), [pages[0].url, pages[21].url])
        XCTAssertEqual(browser.selectedTab?.id, survivor.id)
        XCTAssertNil(browser.splitTab)
        XCTAssertEqual(browser.currentGroup, group.id)
        XCTAssertEqual(browser.recentlyClosed.map(\.url), pages[11...20].reversed().compactMap(\.url))
        XCTAssertEqual(fixture.defaults.writeCount("browser.session.v1") - sessionWrites, 1)
        XCTAssertEqual(fixture.defaults.writeCount("browser.recentlyClosed.v1") - recentWrites, 1)
        XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1").map(\.selected),
                       [nil, true])

        let removed = try XCTUnwrap(browser.recentlyClosed.first)
        browser.removeClosed([removed.id])
        await browser.noteLeaving().value
        let recent = await fixture.browser().recentlyClosed.map(\.url)
        XCTAssertEqual(recent, pages[11...19].reversed().compactMap(\.url))
        browser.clearClosed()
        browser.undoClose()
        browser.reopen(removed)
        await browser.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertEqual(restored.tabs.map(\.url), [pages[0].url, pages[21].url])
        XCTAssertTrue(restored.recentlyClosed.isEmpty)
    }

    func testOnlyDisplayedRestoredPagesLoadAndOnlyAnIntentionalVisitChangesHistory() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let local = try LocalPageFixture { path in
            if path == "/icon.png" {
                let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aG1sAAAAASUVORK5CYII="
                return ("image/png", Data(base64Encoded: png) ?? Data())
            }
            let html = "<title>Page \(path)</title><link rel='apple-touch-icon' href='/icon.png'>"
            return ("text/html", Data(html.utf8))
        }
        let frontURL = try local.url("/front")
        let backgroundURL = try local.url("/background")
        let splitURL = try local.url("/split")
        let seeded = [
            HistoryEntry(title: "Saved background", url: backgroundURL,
                         lastVisitedAt: Date(timeIntervalSince1970: 1_700_000_000), visitCount: 3),
            HistoryEntry(title: "Saved front", url: frontURL,
                         lastVisitedAt: Date(timeIntervalSince1970: 1_699_000_000), visitCount: 2)
        ]
        try fixture.write(seeded, key: "browser.history.v1")
        try fixture.write([
            BrowserFixture.Tab(title: "Front", url: try local.url("/front?utm_source=saved"), group: nil, selected: true),
            BrowserFixture.Tab(title: "Background", url: backgroundURL, group: nil, selected: nil),
            BrowserFixture.Tab(title: "Split", url: splitURL, group: nil, selected: nil)
        ], key: "browser.session.v1")
        let browser = await fixture.browser()
        defer { browser.noteLeaving() }
        await browser.prepareContentRules()
        let front = try XCTUnwrap(browser.selectedTab)
        let background = try XCTUnwrap(browser.tabs.first { $0.url == backgroundURL })
        let companion = try XCTUnwrap(browser.tabs.first { $0.url == splitURL })

        await completedNavigation(of: front) { _ = front.displayWebView() }
        XCTAssertEqual(local.count("/front"), 1)
        XCTAssertNil(background.loadedWebView)
        XCTAssertNil(companion.loadedWebView)
        XCTAssertEqual(local.count("/background"), 0)
        XCTAssertEqual(local.count("/split"), 0)
        XCTAssertEqual(browser.history, seeded)

        browser.openInSplitView(companion)
        await completedNavigation(of: companion) { _ = companion.displayWebView() }
        XCTAssertEqual(local.count("/split"), 1)
        browser.select(background)
        await completedNavigation(of: background) { _ = background.displayWebView() }
        XCTAssertEqual(local.count("/background"), 1)
        XCTAssertEqual(browser.history, seeded)

        await completedNavigation(of: background) { background.load(backgroundURL) }
        XCTAssertEqual(local.count("/background"), 2)
        XCTAssertEqual(browser.history.first?.visitCount, 4)
        XCTAssertEqual(browser.history.first?.url, backgroundURL)
        XCTAssertEqual(browser.history.last, seeded.last)
    }

    func testRestoresAllRegularTabsAndKeepsTheFrontTab() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let groups = [TabGroup(name: "First group"), TabGroup(name: "Second group")]
        let pages = (1...25).map { index in
            BrowserFixture.Tab(title: "Saved page \(index)", url: URL(string: "about:blank#page\(index)"),
                               group: index.isMultiple(of: 2) ? groups[0].id : groups[1].id,
                               selected: index == 25 ? true : nil)
        }
        try fixture.write(groups, key: "browser.groups.v1")
        try fixture.write(pages, key: "browser.session.v1")

        let browser = await fixture.browser()
        XCTAssertEqual(browser.tabs.map(\.url), pages.map(\.url))
        XCTAssertEqual(browser.tabs.map(\.title), pages.map(\.title))
        XCTAssertEqual(browser.tabs.map(\.group), pages.map(\.group))
        XCTAssertEqual(browser.selectedTab?.url, pages.last?.url)

        let privateTab = browser.newTab(isPrivate: true, select: false, url: URL(string: "about:blank#private"))
        XCTAssertTrue(privateTab.isPrivate)
        await browser.noteLeaving().value
        let saved = try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1")
        XCTAssertEqual(saved, pages)
        let restoredTitle = await fixture.browser().selectedTab?.title
        XCTAssertEqual(restoredTitle, pages.last?.title)
    }

    func testAutomaticAdultSiteExclusionIsOptInAndUsesUnrecordedChokepoint() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let start = try XCTUnwrap(browser.selectedTab)
        let adult = try XCTUnwrap(URL(string: "https://www.pornhub.com/watch"))
        let adultTLD = try XCTUnwrap(URL(string: "https://videos.example.xxx/clip"))
        let safe = try XCTUnwrap(URL(string: "https://sussex.ac.uk/research"))

        // Opt-in: off by default so adult sites are recorded normally until enabled.
        XCTAssertFalse(fixture.defaults.bool(forKey: "xenon.privacy.excludeAdultSites"))
        XCTAssertFalse(browser.isUnrecorded(adult))
        XCTAssertFalse(browser.isUnrecorded(adultTLD))
        start.onNavigation?(start, adult, "Adult", true)
        XCTAssertEqual(browser.history.map(\.url), [adult])

        // Enabling the opt-in treats matching domains and adult TLDs as unrecorded without false positives.
        browser.setExcludeAdultSites(true)
        XCTAssertTrue(fixture.defaults.bool(forKey: "xenon.privacy.excludeAdultSites"))
        XCTAssertFalse(browser.history.contains { $0.url == adult },
                       "Enabling adult-site exclusion must purge existing matching history")
        XCTAssertTrue(browser.isUnrecorded(adult))
        XCTAssertTrue(browser.isUnrecorded(adultTLD))
        XCTAssertFalse(browser.isUnrecorded(safe))

        let page = browser.newTab(url: adultTLD)
        page.onNavigation?(page, adultTLD, "Clip", true)
        start.onNavigation?(start, safe, "Sussex", true)
        XCTAssertFalse(browser.history.contains { $0.url == adultTLD })
        XCTAssertTrue(browser.history.contains { $0.url == safe })

        browser.toggleBookmark("Clip", adultTLD)
        let ranked = await browser.suggestions(for: "videos.example.xxx", in: start).value
        XCTAssertTrue(ranked.pages(besides: []).isEmpty)
        XCTAssertTrue(ranked.sites.isEmpty)
        XCTAssertTrue(browser.suggestedTabs(in: start).isEmpty)

        browser.close(page)
        XCTAssertFalse(browser.recentlyClosed.contains { $0.url == adultTLD })

        // Enabling adult-site exclusion also invalidates History Undo across windows even when History is already empty.
        let other = fixture.launch(sceneID: "other", sharing: browser)
        await other.finishRestoration()
        browser.setExcludeAdultSites(false)
        browser.clearHistory()
        start.onNavigation?(start, adult, "Adult", true)
        let entry = try XCTUnwrap(browser.history.first)
        browser.clearHistory(in: Date.distantPast..<Date.distantFuture, only: entry.id)
        XCTAssertTrue(browser.history.isEmpty)
        let undo = try XCTUnwrap(browser.notice)
        other.setExcludeAdultSites(true)
        XCTAssertNil(browser.notice, "Enabling exclusion must invalidate pending History Undo even when History is empty")
        undo.perform(browser)
        XCTAssertTrue(browser.history.isEmpty, "Invalidated History Undo must not restore an excluded adult site")
        await other.noteLeaving().value
    }

    func testDecoupledPrivateSearchOpensUnlockedWhileExistingPrivateTabsStayLocked() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser { _ in false }
        await browser.setPrivateLock(true)
        let existing = browser.newTab(isPrivate: true, url: URL(string: "https://secret.example/"))
        browser.noteBackgrounding()
        browser.returnToForeground()

        XCTAssertTrue(browser.privateIsLocked)
        XCTAssertTrue(browser.isLocked(existing))
        XCTAssertTrue(browser.listedTabs(private: true).isEmpty)

        // Starting a fresh private search from Tab Overview / quick action / widget opens unlocked.
        let fresh = browser.newTab(isPrivate: true)
        XCTAssertFalse(browser.isLocked(fresh))
        XCTAssertTrue(browser.isLocked(existing))
        XCTAssertTrue(browser.privateIsLocked)
        XCTAssertTrue(browser.listedTabs(private: true).isEmpty)
        XCTAssertTrue(browser.suggestedTabs(in: fresh).isEmpty)

        browser.open(URL(string: "xenon://private")!)
        let fromShortcut = try XCTUnwrap(browser.selectedTab)
        XCTAssertTrue(fromShortcut.isPrivate)
        XCTAssertFalse(browser.isLocked(fromShortcut))
        XCTAssertTrue(browser.isLocked(existing))

        // Backgrounding locks the newly created private tabs as well.
        browser.noteBackgrounding()
        XCTAssertTrue(browser.isLocked(fresh))
        XCTAssertTrue(browser.isLocked(fromShortcut))
    }

    func testAlwaysOpenPrivateTabsRoutesLinksWidgetsAndSavedPagesToPrivateTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let external = try XCTUnwrap(URL(string: "https://external.example/article"))
        let saved = Bookmark(title: "Saved", url: try XCTUnwrap(URL(string: "https://saved.example/guide")))
        browser.toggleBookmark(saved.title, saved.url)
        let bookmark = try XCTUnwrap(browser.bookmarks.first)

        // Default off: incoming links open in regular tabs.
        XCTAssertFalse(fixture.defaults.bool(forKey: "xenon.private.alwaysOpen"))
        browser.open(external)
        XCTAssertEqual(browser.selectedTab?.url, external)
        XCTAssertFalse(try XCTUnwrap(browser.selectedTab).isPrivate)

        // Enabled: external links, widget search, and widget bookmark links open in private tabs.
        fixture.defaults.set(true, forKey: "xenon.private.alwaysOpen")
        let nextExternal = try XCTUnwrap(URL(string: "https://second.example/page"))
        browser.open(nextExternal)
        XCTAssertEqual(browser.selectedTab?.url, nextExternal)
        XCTAssertTrue(try XCTUnwrap(browser.selectedTab).isPrivate)

        browser.open(URL(string: "xenon://search")!)
        XCTAssertTrue(try XCTUnwrap(browser.selectedTab).isPrivate)
        XCTAssertTrue(try XCTUnwrap(browser.selectedTab).wantsAddressFocus)

        browser.open(URL(string: "xenon://bookmark/\(bookmark.id)")!)
        XCTAssertEqual(browser.selectedTab?.url, bookmark.url)
        XCTAssertTrue(try XCTUnwrap(browser.selectedTab).isPrivate)

        // Opening a bookmark from a regular tab routes through the same chokepoint into a private tab.
        let regular = browser.newTab(isPrivate: false)
        let secondBookmark = try XCTUnwrap(URL(string: "https://bookmark-open.example/"))
        browser.openLink(secondBookmark, in: regular, prefersBundled: true)
        XCTAssertEqual(browser.selectedTab?.url, secondBookmark)
        XCTAssertTrue(try XCTUnwrap(browser.selectedTab).isPrivate)
    }

    func testShowFavoritesInPrivateSearchControlsPrivateSuggestions() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        browser.keepShortcut(QuickLink(title: "PrivateFav", address: "https://favonly.example/"))
        let regular = try XCTUnwrap(browser.selectedTab)
        let priv = browser.newTab(isPrivate: true)

        // Default on: matches existing behavior.
        XCTAssertTrue(browser.showsFavorites(in: priv))
        XCTAssertTrue(browser.showsFavorites(in: regular))
        let defaultPrivate = await browser.suggestions(for: "favonly", in: priv).value
        XCTAssertTrue(defaultPrivate.sites.contains { $0.host == "favonly.example" })

        // Turned off: private suggestions omit favorites while regular tabs keep them.
        browser.setShowsFavoritesInPrivate(false)
        XCTAssertFalse(browser.showsFavorites(in: priv))
        XCTAssertTrue(browser.showsFavorites(in: regular))
        let hiddenPrivate = await browser.suggestions(for: "favonly", in: priv).value
        XCTAssertFalse(hiddenPrivate.sites.contains { $0.host == "favonly.example" })
        let stillRegular = await browser.suggestions(for: "favonly", in: regular).value
        XCTAssertTrue(stillRegular.sites.contains { $0.host == "favonly.example" })
    }

    /// Two windows on one profile with a visit and a search in its history, locked from the first. The owner answers each
    /// prompt with the next of `approvals`.
    @MainActor
    private final class LockedHistory {
        let fixture: BrowserFixture
        private(set) var first: BrowserStore!
        private(set) var second: BrowserStore!
        let visited = URL(string: "https://locked-history.example/diary")!
        private(set) var prompts = 0
        /// Runs while a prompt is up.
        var duringPrompt: (() -> Void)?
        private var approvals: [Bool]

        init(approvals: [Bool] = []) async throws {
            self.approvals = approvals
            fixture = try BrowserFixture()
            first = await fixture.browser { [unowned self] _ in
                prompts += 1
                duringPrompt?()
                return self.approvals.removeFirst()
            }
            second = fixture.launch(sceneID: "second", sharing: first)
            await second.finishRestoration()
            XCTAssertFalse(first.historyLocked)
            XCTAssertFalse(second.historyLocked)
            let tab = try XCTUnwrap(first.selectedTab)
            tab.onNavigation?(tab, visited, "Private Diary", true)
            first.search("locked secret query", in: tab)
            try await assertOffersHistory(true, in: first)
            await first.setHistoryLock(true)
            XCTAssertEqual(prompts, 0)
        }

        func relock() {
            first.noteBackgrounding()
            first.returnToForeground()
            XCTAssertTrue(first.historyLocked)
        }

        /// Whether the address in `browser` suggests the visit and the search.
        func assertOffersHistory(_ offered: Bool, in browser: BrowserStore, file: StaticString = #filePath,
                                 line: UInt = #line) async throws {
            let tab = try XCTUnwrap(browser.selectedTab)
            let activity = browser.suggestedActivity(in: tab)
            let pages = await browser.suggestions(for: "locked-history", in: tab).value.pages(besides: [])
            guard !offered else {
                XCTAssertTrue(activity.searches.contains("locked secret query"), file: file, line: line)
                return XCTAssertTrue(pages.contains { $0.url == visited }, file: file, line: line)
            }
            XCTAssertTrue(activity.visits.isEmpty, file: file, line: line)
            XCTAssertTrue(activity.searches.isEmpty, file: file, line: line)
            XCTAssertTrue(pages.isEmpty, "Locked History must stay out of address suggestions", file: file, line: line)
        }
    }

    func testHistoryLockHidesHistoryInOtherWindowsAtOnce() async throws {
        let history = try await LockedHistory()
        defer { history.fixture.remove() }
        XCTAssertFalse(history.first.historyLocked, "The window that turns the lock on stays open until it is backgrounded")
        XCTAssertTrue(history.second.historyLocked)
        try await history.assertOffersHistory(false, in: history.second)
    }

    func testHistoryRelocksOnBackgroundAndLeavesTheAddressSuggestions() async throws {
        let history = try await LockedHistory()
        defer { history.fixture.remove() }
        history.relock()
        try await history.assertOffersHistory(false, in: history.first)
    }

    func testLockedHistoryRejectsAFailedOrStaleApproval() async throws {
        let history = try await LockedHistory(approvals: [false, true])
        defer { history.fixture.remove() }
        history.relock()
        await history.first.unlockHistory()
        XCTAssertEqual(history.prompts, 1)
        XCTAssertTrue(history.first.historyLocked)

        // A late approval from before backgrounding cannot unlock History.
        history.duringPrompt = { [weak history] in history?.first.noteBackgrounding() }
        await history.first.unlockHistory()
        history.first.returnToForeground()
        XCTAssertEqual(history.prompts, 2)
        XCTAssertTrue(history.first.historyLocked)
    }

    func testApprovalUnlocksHistoryOnlyInItsOwnWindow() async throws {
        let history = try await LockedHistory(approvals: [true])
        defer { history.fixture.remove() }
        history.relock()
        await history.first.unlockHistory()
        XCTAssertEqual(history.prompts, 1)
        XCTAssertFalse(history.first.historyLocked)
        XCTAssertTrue(history.second.historyLocked)
        try await history.assertOffersHistory(true, in: history.first)
    }

    func testTurningOffHistoryLockNeedsTheOwner() async throws {
        let history = try await LockedHistory(approvals: [false, true])
        defer { history.fixture.remove() }
        await history.first.setHistoryLock(false)
        XCTAssertEqual(history.prompts, 1)
        XCTAssertTrue(history.fixture.defaults.bool(forKey: BrowserStore.historyLockKey))
        history.relock()

        await history.first.setHistoryLock(false)
        XCTAssertEqual(history.prompts, 2)
        XCTAssertFalse(history.fixture.defaults.bool(forKey: BrowserStore.historyLockKey))
        history.first.noteBackgrounding()
        XCTAssertFalse(history.first.historyLocked)
        XCTAssertFalse(history.second.historyLocked)
    }

    /// Shows `content` in a window in front, as a scene in the app would.
    private func showingInFront(_ content: some View, of browser: BrowserStore, _ fixture: BrowserFixture) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: content.environment(\.scenePhase, .active)
            .environmentObject(browser).defaultAppStorage(fixture.defaults))
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    func testEachNoticeIsReadOutOnceWithItsAction() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(false, forKey: NoticeKind.reader.key)
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.selectedTab)
        let spoken = Spoken(browser)
        let notices = BrowserNotices(tab: tab, downloads: browser.downloads)
        var window = try showingInFront(notices, of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }

        let url = try XCTUnwrap(URL(string: "https://example.test/secret"))
        await spoken.next { browser.close(browser.newTab(select: false, url: url)) }
        await spoken.next { browser.toggleBookmark("Secret", url) }
        let bookmarkAction = try XCTUnwrap(browser.notice).action
        // Turned off in Settings, so the notice after it is the next one read out.
        tab.readerUnavailable = true
        window.layoutIfNeeded()
        tab.readerUnavailable = false
        await spoken.next { browser.close([browser.newTab(select: false).id, browser.newTab(select: false).id]) }
        XCTAssertEqual(spoken.texts, ["Tab closed. Undo button", "Bookmark saved. \(bookmarkAction) button",
                                      "2 tabs closed. Undo button"])

        // The notices come back whenever a sheet or the address field leaves.
        window.isHidden = true
        window.rootViewController = nil
        window = try showingInFront(notices, of: browser, fixture)
        await spoken.next { browser.toggleReadingList("Secret", url) }
        XCTAssertEqual(spoken.texts.count, 4, "A notice shown again was read out again")
    }

    func testALinkNoAppOpensIsReadOutEachTimeItFails() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.selectedTab)
        let spoken = Spoken(browser)
        let window = try showingInFront(PagePromptCard(tab: tab), of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }
        let prompt = LinkPrompt.unopened(try XCTUnwrap(URL(string: "unknown-app://secret")), catalog: [])
        for _ in 1...2 {
            await spoken.next { tab.linkPrompt = prompt }
            tab.linkPrompt = nil
        }
        XCTAssertEqual(spoken.texts, Array(repeating: "No app opened this link. Open Once button", count: 2))
    }

    func testUndoCloseWaitsWhileVoiceOverRuns() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let clock = CoverClock(expected: nil)
        let browser = fixture.launch(clock: clock)
        await browser.finishRestoration()
        let spoken = Spoken(browser)
        browser.profile.announcer.waitsForAnswer = true
        let window = try showingInFront(BrowserNotices(tab: try XCTUnwrap(browser.selectedTab), downloads: browser.downloads),
                                        of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }
        await spoken.next { browser.close(browser.newTab(select: false)) }
        // A notice without a button leaves on time, so its timer shows that Undo Close would have had one by now.
        let reader = try XCTUnwrap(browser.selectedTab)
        fixture.defaults.set(8, forKey: NoticeKind.reader.durationKey)
        let readerTimer = clock.expectSleep("The Reader notice started its timer")
        reader.readerUnavailable = true
        await fulfillment(of: [readerTimer], timeout: 10)
        XCTAssertEqual(clock.deadlines, [.seconds(8)], "Undo Close started its timer while VoiceOver runs")
        XCTAssertFalse(browser.undoTabs.isEmpty)

        // Without VoiceOver it leaves after the usual five seconds.
        let undoTimer = clock.expectSleep("Undo Close started its timer")
        browser.profile.announcer.waitsForAnswer = false
        await fulfillment(of: [undoTimer], timeout: 10)
        XCTAssertEqual(clock.deadlines.last, .seconds(5))
        let left = expectation(description: "Undo Close left")
        let observer = browser.$undoTabs.first(where: \.isEmpty).sink { _ in left.fulfill() }
        defer { observer.cancel() }
        // Once for each notice in sight.
        clock.advance()
        clock.advance()
        await fulfillment(of: [left], timeout: 10)
    }

    func testALockedPrivateTabReadsOutNothingUntilItOpens() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.setPrivateLock(true)
        let tab = browser.newTab(isPrivate: true)
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertTrue(browser.isLocked(tab))
        let spoken = Spoken(browser)
        spoken.isLocked = { browser.isLocked(tab) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try showingInFront(BrowserRootView(windowScene: scene), of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }
        tab.readerUnavailable = true
        window.layoutIfNeeded()
        await spoken.next { Task { await browser.unlockPrivate() } }
        XCTAssertEqual(spoken.texts, ["Reader isn’t available for this page."])
        XCTAssertEqual(spoken.whileLocked, 0, "A locked private tab was read out")
    }

    func testTheToolbarHandleIsNamedForWhatItDoes() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        fixture.defaults.set("handle,tabs", forKey: ToolbarButton.key)
        fixture.defaults.set(0.5, forKey: "xenon.pill.fraction")
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.selectedTab)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let stopPublishing = try publishAccessibility()
        defer { stopPublishing() }
        let window = try showingInFront(BrowserRootView(windowScene: scene), of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.accessible("Tabs", in: window) != nil
        }, object: nil)], timeout: 10)
        let handle = try XCTUnwrap(accessible("Toolbar handle", in: window), "Nothing is called Toolbar handle")
        XCTAssertEqual(handle.accessibilityHint, "Swipe up or down to move the buttons.")
        handle.accessibilityDecrement()
        XCTAssertEqual(fixture.defaults.double(forKey: "xenon.pill.fraction"), 0.6, accuracy: 0.001)
        handle.accessibilityIncrement()
        XCTAssertEqual(fixture.defaults.double(forKey: "xenon.pill.fraction"), 0.5, accuracy: 0.001)
        let hide = try XCTUnwrap(handle.accessibilityCustomActions?.first { $0.name == "Hide Toolbar" })
        XCTAssertEqual(hide.actionHandler?(hide), true)
        XCTAssertEqual(tab.controls, .away)
    }

    /// SwiftUI builds its accessibility tree only while an assistive technology or automation runs.
    /// The simulator keeps the setting, so call the result to put it back.
    private func publishAccessibility() throws -> () -> Void {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let enabled = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        let enable = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled")),
                                   to: (@convention(c) (Int32) -> Void).self)
        let before = enabled()
        enable(1)
        return { enable(before) }
    }

    /// The first element VoiceOver would call `label`.
    private func accessible(_ label: String, in root: NSObject) -> NSObject? {
        if root.accessibilityLabel == label { return root }
        let elements = (root.accessibilityElements ?? []) + ((root as? UIView)?.subviews ?? [])
        return elements.lazy.compactMap { ($0 as? NSObject).flatMap { self.accessible(label, in: $0) } }.first
    }
}

/// Stands in for VoiceOver, and hears what the notices would have it say.
@MainActor private final class Spoken {
    private(set) var texts: [String] = []
    private(set) var whileLocked = 0
    var isLocked: () -> Bool = { false }
    private var heard: XCTestExpectation?

    init(_ browser: BrowserStore) {
        browser.profile.announcer.output = { [unowned self] text in
            texts.append(text)
            if isLocked() { whileLocked += 1 }
            heard?.fulfill()
        }
    }

    /// Waits for the announcement `action` leads to.
    func next(after action: () -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        let expected = XCTestExpectation(description: "A notice was read out")
        heard = expected
        action()
        let result = await XCTWaiter.fulfillment(of: [expected], timeout: 10)
        XCTAssertEqual(result, .completed, "Nothing was read out after \(texts)", file: file, line: line)
    }
}
#endif
