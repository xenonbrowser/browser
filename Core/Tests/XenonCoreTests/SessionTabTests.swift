#if !SWIFT_PACKAGE && os(iOS)
import Combine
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
        let earlier = try XCTUnwrap(URL(string: "https://earlier.example/"))
        try fixture.write([hidden, other].map { HistoryEntry(title: "Saved", url: $0) }, key: "browser.history.v1")
        try fixture.write([hidden, earlier].map { TabManager.ClosedTab(id: UUID(), title: "Saved", url: $0) },
                          key: "browser.recentlyClosed.v1.second")
        let first = fixture.launch()
        let second = fixture.launch(sceneID: "second", sharing: first)
        second.tabManager.close(second.tabManager.newTab(url: other))
        second.tabManager.close(second.tabManager.newTab(url: hidden))
        // No suspension before the change. The saved history is still on its way.
        first.privacy.addUnrecordedSite("example.org")
        XCTAssertEqual(second.tabManager.recentlyClosed.map(\.url), [other])
        await first.tabManager.noteLeaving().value
        await second.tabManager.noteLeaving().value
        XCTAssertEqual(first.profile.history.map(\.url), [other])
        let restored = fixture.launch(sceneID: "second")
        await restored.tabManager.finishRestoration()
        XCTAssertEqual(restored.profile.unrecordedSites, ["example.org"])
        XCTAssertEqual(restored.tabManager.recentlyClosed.map(\.url), [other, earlier])
        await restored.privacy.removeUnrecordedSite("example.org")
        XCTAssertEqual(restored.profile.history.map(\.url), [other])
        let tab = try XCTUnwrap(restored.tabManager.selectedTab)
        tab.host?.recordNavigation(of: tab, to: hidden, title: "New visit", countsAsVisit: true)
        XCTAssertEqual(restored.profile.history.map(\.url), [hidden, other])
        XCTAssertEqual(restored.profile.history.first?.visitCount, 1)
        await restored.tabManager.noteLeaving().value
    }

    func testUnrecordedSiteRemovalWaitsForInterruptedCleanup() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // The rule made it to disk before either the window or the library finished saving.
        let hidden = try XCTUnwrap(URL(string: "https://news.example.org/"))
        let other = try XCTUnwrap(URL(string: "https://other.test/"))
        let closed = [hidden, other].map { TabManager.ClosedTab(id: UUID(), title: "Closed", url: $0) }
        try fixture.write(["example.org"], key: "browser.unrecordedSites.v1")
        try fixture.write(closed, key: "browser.recentlyClosed.v1")
        try fixture.write([HistoryEntry(title: "Saved", url: hidden)], key: "browser.history.v1")
        let browser = fixture.launch()
        await browser.tabManager.restoreMetadata?.value
        XCTAssertEqual(browser.tabManager.recentlyClosed.map(\.url), [other])
        await browser.privacy.removeUnrecordedSite("example.org")
        // If interrupted now, even a saved removal must not reveal either old record.
        XCTAssertTrue(try fixture.read([HistoryEntry].self, key: "browser.history.v1").isEmpty)
        XCTAssertEqual(try fixture.read([TabManager.ClosedTab].self, key: "browser.recentlyClosed.v1").map(\.url), [other])
        await browser.tabManager.noteLeaving().value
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
        await browser.privacy.setUnrecordedSitesLock(true)
        browser.noteBackgrounding()
        browser.returnToForeground()
        browser.privacy.addUnrecordedSite("example.org")
        XCTAssertEqual(prompts, 0)
        XCTAssertTrue(browser.privacy.unrecordedSitesLocked)
        await browser.privacy.resumeRecording(for: "news.example.org")
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(browser.profile.unrecordedSites, ["example.org"])
        background = { browser.noteBackgrounding() }
        await browser.privacy.unlockUnrecordedSites()
        background = nil
        browser.returnToForeground()
        XCTAssertTrue(browser.privacy.unrecordedSitesLocked)
        await browser.privacy.unlockUnrecordedSites()
        XCTAssertFalse(browser.privacy.unrecordedSitesLocked)
        await browser.privacy.setUnrecordedSitesLock(false)
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertTrue(browser.privacy.unrecordedSitesLocked)
        await browser.privacy.resumeRecording(for: "news.example.org")
        XCTAssertTrue(browser.profile.unrecordedSites.isEmpty)
        XCTAssertTrue(browser.privacy.unrecordedSitesLocked)
        await browser.privacy.setUnrecordedSitesLock(false)
        browser.noteBackgrounding()
        XCTAssertFalse(browser.privacy.unrecordedSitesLocked)
    }

    func testUnrecordedVisitsStayOutOfActivityButSupportUndo() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        try fixture.write(["example.org"], key: "browser.unrecordedSites.v1")
        let browser = await fixture.browser()
        let start = try XCTUnwrap(browser.tabManager.selectedTab)
        let other = try XCTUnwrap(URL(string: "https://notexample.org/"))
        start.host?.recordNavigation(of: start, to: other, title: "Other", countsAsVisit: true)
        let hidden = try XCTUnwrap(URL(string: "https://news.example.org/article"))
        let page = browser.tabManager.newTab(url: hidden)
        page.host?.recordNavigation(of: page, to: hidden, title: "News", countsAsVisit: true)
        browser.library.toggleBookmark("News", hidden)
        let ranked = await browser.library.suggestions(for: "news.example", in: start).value
        XCTAssertTrue(ranked.pages(besides: []).isEmpty)
        XCTAssertTrue(ranked.sites.isEmpty)
        let suggested = await browser.library.suggestedTabs(in: start)
        XCTAssertTrue(suggested.isEmpty)
        XCTAssertEqual(browser.profile.history.map(\.url), [other])
        browser.tabManager.close(page)
        XCTAssertTrue(browser.tabManager.recentlyClosed.isEmpty)
        await browser.tabManager.noteLeaving().value
        XCTAssertNil(fixture.defaults.data(forKey: "browser.recentlyClosed.v1"))
        browser.tabManager.undoClose()
        XCTAssertEqual(browser.tabManager.selectedTab?.url, hidden)
        await browser.tabManager.noteLeaving().value
        XCTAssertEqual(try fixture.read([HistoryEntry].self, key: "browser.history.v1").map(\.url), [other])
    }

    func testExportAndMarkupKeepTheWholePDFAtAnyZoom() async throws {
        try await withScreenshotPage(html: """
            <!doctype html><meta name="viewport" content="width=1200">
            <body style="margin:0;position:relative;width:1200px;height:3600px">
            <div style="position:absolute;bottom:0;right:0;width:40px;height:40px;background:red"></div>
            """, ready: { abs($0.scrollView.contentSize.height - 3600 * $0.scrollView.zoomScale) <= 1 }) { _, tab, view, root in
            let scroll = view.scrollView
            let fit = scroll.zoomScale
            XCTAssertLessThan(fit, 1)
            for (zoom, markup) in [(fit, false), (fit, true), (1, false), (1.5, false)] {
                if zoom != scroll.zoomScale { scroll.setZoomScale(zoom, animated: true) }
                try await rendered("Page at \(zoom)×") {
                    abs(scroll.zoomScale - zoom) < 0.001 && !scroll.isZooming && abs(scroll.contentSize.height - 3600 * zoom) <= 1
                }
                await tab.exportPDF(markup: markup)
                try await waitForPageOutput(in: root)
                let file = try XCTUnwrap(tab.presentedDocument?.file)
                if markup {
                    let preview = try XCTUnwrap(root.presentedViewController as? QLPreviewController)
                    XCTAssertEqual(preview.currentPreviewItem?.previewItemURL, file)
                } else {
                    XCTAssertTrue(root.presentedViewController is UIDocumentPickerViewController)
                }
                let pdf = try XCTUnwrap(CGPDFDocument(file as CFURL))
                let page = try XCTUnwrap(pdf.page(at: 1))
                let box = page.getBoxRect(.mediaBox)
                XCTAssertEqual(box.width, 1200, accuracy: 1, "Zoom \(zoom)")
                XCTAssertEqual(box.height, 3600, accuracy: 1, "Zoom \(zoom)")
                let corner = try pixels {
                    $0.translateBy(x: 20 - box.maxX, y: -box.minY - 20)
                    $0.drawPDFPage(page)
                }[0]
                XCTAssertTrue(corner.red > 200 && corner.green < 50 && corner.blue < 50, "Missing bottom right at \(zoom)×")
                tab.dismissPageOutput()
                try await rendered("Page output dismissed") { root.presentedViewController == nil }
            }
        }
    }

    func testScreenshotKeepsSolidPixelsAndRejectsUnpaintedPages() async throws {
        for side: CGFloat in [1, 8] {
            let box = CGRect(x: 0, y: 0, width: side, height: side)
            let renderer = UIGraphicsPDFRenderer(bounds: box)
            let solid = renderer.pdfData {
                $0.beginPage()
                $0.cgContext.setFillColor(UIColor.red.cgColor)
                $0.cgContext.fill(box)
            }
            do {
                let png = try await PageDocument.screenshot(pdf: solid, size: box.size)
                let image = try XCTUnwrap(UIImage(data: png)?.cgImage)
                XCTAssertEqual(image.width, Int(side))
                XCTAssertEqual(try bands(of: image), [4])
            } catch {
                XCTFail("Rejected a solid \(side) px page: \(error)")
            }
            let empty = renderer.pdfData { $0.beginPage() }
            do {
                _ = try await PageDocument.screenshot(pdf: empty, size: box.size)
                XCTFail("Accepted an unpainted page")
            } catch CocoaError.fileReadCorruptFile {}
        }
    }

    func testScreenshotRefusesAnOversizedBitmapBeforeConversion() async throws {
        // The PDF may arrive after the preflight budget has changed. Exercise the
        // conversion boundary directly with a wide but cheap one-row document.
        let box = CGRect(x: 0, y: 0, width: 14_401, height: 1)
        let pdf = UIGraphicsPDFRenderer(bounds: box).pdfData {
            $0.beginPage()
            $0.cgContext.fill(box)
        }
        do {
            _ = try await PageDocument.screenshot(pdf: pdf, size: box.size)
            XCTFail("Allocated a bitmap beyond the capture limit")
        } catch CocoaError.fileReadTooLarge {}
    }

    func testScreenshotAllowsOnlyOnePixelOfPageSizeRounding() async throws {
        let box = CGRect(x: 0, y: 0, width: 8, height: 8)
        let pdf = UIGraphicsPDFRenderer(bounds: box).pdfData {
            $0.beginPage()
            $0.cgContext.setFillColor(UIColor.red.cgColor)
            $0.cgContext.fill(box.insetBy(dx: 1, dy: 1))
        }
        for size in [CGSize(width: 8.5, height: 8), CGSize(width: 8, height: 8.5), CGSize(width: 8, height: 7)] {
            do {
                let png = try await PageDocument.screenshot(pdf: pdf, size: size)
                XCTAssertEqual(UIImage(data: png)?.cgImage?.height, Int(size.height))
            } catch {
                XCTFail("Rejected a rounded page at \(size): \(error)")
            }
        }
        for size in [CGSize(width: 10, height: 8), CGSize(width: 8, height: 10)] {
            do {
                _ = try await PageDocument.screenshot(pdf: pdf, size: size)
                XCTFail("Accepted a truncated page at \(size)")
            } catch CocoaError.fileReadCorruptFile {}
        }
    }

    func testFullPageScreenshotKeepsOneCopyOfEachBandInTheSplitTab() async throws {
        try await withScreenshotPage { browser, tab, view, root in
            let offset = view.scrollView.contentOffset
            let zoom = view.scrollView.zoomScale
            XCTAssertGreaterThan(offset.y, view.bounds.height)
            await tab.shareScreenshot(haptics: browser.haptics)
            let file = try XCTUnwrap(tab.presentedDocument?.file)
            try await waitForPageOutput(in: root)
            let sheet = try XCTUnwrap(root.presentedViewController as? UIActivityViewController)
            XCTAssertTrue(sheet.presentingViewController === root)
            // A compact presentation adapts to a sheet and need not retain a popover anchor.
            if root.traitCollection.horizontalSizeClass == .regular && root.traitCollection.verticalSizeClass == .regular {
                XCTAssertTrue(sheet.popoverPresentationController?.sourceView === view)
            }
            XCTAssertNil(browser.tabManager.selectedTab?.presentedDocument)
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

    func testScreenshotCancelledByACoveredPageShowsNoAlert() async throws {
        try await withScreenshotPage { browser, tab, view, root in
            let host = try XCTUnwrap(view.superview as? BrowserWebView.PageHost)
            XCTAssertTrue(host.lengthenPage(by: 100))
            defer { host.uncoverPage() }
            await tab.shareScreenshot(haptics: browser.haptics)
            XCTAssertNil(root.presentedViewController)
            XCTAssertNil(tab.presentedDocument)
        }
    }

    func testPrivateLockCancelsPendingScreenshotEvenAfterUnlock() async throws {
        try await withScreenshotPage { browser, tab, _, root in
            // Start synchronously through WebKit's first suspension. Lock before it can reply.
            guard #available(iOS 26, *) else { throw XCTSkip("Requires Task.immediate") }
            let capture = Task.immediate { await tab.shareScreenshot(haptics: browser.haptics) }
            XCTAssertNotNil(tab.screenshotID)
            browser.noteBackgrounding()
            XCTAssertTrue(browser.privacy.isLocked(tab))
            browser.returnToForeground()
            await browser.privacy.unlockPrivate()
            XCTAssertFalse(browser.privacy.isLocked(tab))
            await capture.value
            XCTAssertNil(root.presentedViewController)
            XCTAssertNil(tab.presentedDocument)
        }
    }

    func testPrivateLockKeepsTheBitmapReservedUntilTheScreenshotWorkerExits() async throws {
        let local = try LocalPageFixture { _ in ("text/html", Data("<body style='background:red'>Page".utf8)) }
        try await withScreenshotPage(local, ready: { $0.scrollView.contentSize.height > 0 }) { browser, tab, view, root in
            let other = try XCTUnwrap(browser.tabManager.selectedTab)
            let regular = other.displayWebView()
            regular.frame = view.frame
            root.view.addSubview(regular)
            let url = try local.url("/other")
            guard await completedNavigation(of: other, action: { other.load(url) }) else { return }
            browser.tabManager.select(tab)
            let config = WKPDFConfiguration()
            let size = CGSize(width: 100, height: 100)
            config.rect = CGRect(origin: .zero, size: size)
            let pdf = try await view.pdf(configuration: config)
            // Re-enter from the worker with its bitmap still alive, before encoding.
            do {
                _ = try await PageDocument.screenshot(pdf: pdf, size: size) {
                    browser.noteBackgrounding()
                    browser.returnToForeground()
                    browser.tabManager.select(other)
                    XCTAssertTrue(browser.tabManager.selectedTab === other)
                    XCTAssertTrue(browser.privacy.isLocked(tab))
                    let overlapping = try? await self.underHostCeiling("Second capture must not queue behind the first") {
                        await other.captureWholePageForFeedback() != nil
                    }
                    XCTAssertEqual(overlapping, false, "Another tab converted a second bitmap while the private bitmap was held")
                    return !browser.privacy.isLocked(tab)
                }
                XCTFail("Returned a private PNG after relock")
            } catch is CancellationError {}
            XCTAssertTrue(browser.privacy.isLocked(tab))
            XCTAssertNil(root.presentedViewController)
            let retry = await other.captureWholePageForFeedback()
            let image = try XCTUnwrap(retry.flatMap { UIImage(data: $0.png)?.cgImage })
            XCTAssertEqual(try bands(of: image), [4])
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
        // It starts once the pinch has landed: a frame the page drew before it heard of its first pinch, arriving
        // after the zoom has finished, undoes the zoom even though the page reports the new scale.
        try await withPanelPage("""
            <header style='height:60px;background:lime'></header>\(panel)
            <script>function draw(frame) {
                document.querySelector('header').style.opacity = frame % 2 ? 1 : 0.9;
                requestAnimationFrame(() => draw(frame + 1));
            }</script>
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
            // A snapshot returns once the page has drawn, so no frame from its load is still on the way.
            _ = try await view.takeSnapshot(configuration: nil)
            view.scrollView.setZoomScale(1.5, animated: true)
            try await rendered("The pinch finished") { !view.scrollView.isZoomAnimating }
            let pinched = try await page(reaches: "visualViewport.scale === 1.5")
            XCTAssertTrue(pinched)
            _ = try await view.evaluateJavaScript("draw(0); true")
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
            try await waitForPageOutput(in: root)
            XCTAssertTrue(root.presentedViewController is UIActivityViewController)
            let file = try XCTUnwrap(tab.presentedDocument?.file)
            let image = try XCTUnwrap(UIImage(contentsOfFile: file.path)?.cgImage)
            XCTAssertEqual(image.height, 5060, "The image must hold the header and all of the panel")
            // Green header, then the panel from its red top to its blue end.
            XCTAssertEqual(try bands(of: image), [2, 4, 1])
        }
    }

    func testCancellingAPanelScreenshotReturnsThePageWhileWebKitIsHeld() async throws {
        let hold = DispatchSemaphore(value: 0)
        let page = try LocalPageFixture.panel(fixed: false, hold: hold)
        try await withScreenshotPage(page, ready: hasPanel) { browser, tab, view, root in
            let host = try XCTUnwrap(view.superview)
            let answered = XCTestExpectation(description: "WebKit resumed after the fixture released the page")
            let replacement: Task<Void, Never>
            let ended = expectation(description: "The capture ended while WebKit was held")
            ended.isInverted = true
            async let capture: Void = { @MainActor in
                await tab.shareScreenshot(haptics: browser.haptics)
                ended.fulfill()
            }()
            do {
                defer { hold.signal() }
                try await rendered("The panel opened up") { !self.hasPanel(view) }
                // Block the page process on the fixture only while the capture is pending.
                view.evaluateJavaScript("""
                    const request = new XMLHttpRequest();
                    request.open('GET', '/hold', false);
                    request.send();
                    request.status
                    """) { status, error in
                        XCTAssertNil(error)
                        XCTAssertEqual(status as? Int, 200)
                        answered.fulfill()
                    }
                try await rendered("WebKit reached the held request") { page.count("/hold") == 1 }
                await fulfillment(of: [ended], timeout: 2)
                XCTAssertNil(panelScroller(in: view.scrollView), "The panel must have opened up")
                XCTAssertNotEqual(host.subviews, [view], "A still picture must cover the page")
                tab.cancelScreenshot()
                replacement = Task { await tab.shareScreenshot(haptics: browser.haptics) }
                try await rendered("The still picture left before WebKit answered", timeout: 5) {
                    host.subviews == [view]
                }
                XCTAssertEqual(view.frame, host.bounds)
                XCTAssertEqual(page.traffic("/hold").responses, 0, "The page must still be held")
                XCTAssertNil(root.presentedViewController)
            }
            await fulfillment(of: [answered], timeout: 15)
            await capture
            await replacement.value
            XCTAssertNotNil(tab.presentedDocument, "The replacement must wait for the cancelled capture to restore the panel")
        }
    }

    func testScreenshotOfAPanelThatCannotOpenUpSaysOnlyTheVisibleAreaWasCaptured() async throws {
        try await withPanelPage("""
            <main style="overflow-y:auto">\(panelRows)</main>
            <script>document.querySelector('main').style.height = innerHeight * .8 + 'px'</script>
            """) { browser, tab, view, root in
            let frame = view.frame
            await tab.shareScreenshot(haptics: browser.haptics)
            try await waitForPageOutput(in: root)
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
            try await waitForPageOutput(in: root)
            XCTAssertTrue(root.presentedViewController is UIActivityViewController)
        }
    }

    private func hasPanel(_ view: WKWebView) -> Bool {
        panelScroller(in: view.scrollView) != nil
    }

    /// A document exactly one screen tall, handed over once its inner scroller is on screen.
    private func withPanelPage(_ body: String,
                               check: (BrowserStore, BrowserTab, WKWebView, UIViewController) async throws -> Void) async throws {
        try await withScreenshotPage(html: """
            <!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
            <body style="margin:0;height:100vh;display:flex;flex-direction:column">\(body)
            """, ready: hasPanel, check: check)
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
        let local = try LocalPageFixture { _ in ("text/html", Data(html.utf8)) }
        try await withScreenshotPage(local, ready: ready, check: check)
    }

    private func withScreenshotPage(_ local: LocalPageFixture, ready: @escaping @MainActor (WKWebView) -> Bool,
                                    check: (BrowserStore, BrowserTab, WKWebView, UIViewController) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.prepareContentRules()
        await browser.privacy.setPrivateLock(true)
        let tab = browser.tabManager.newTab(isPrivate: true, select: false)
        browser.tabManager.openInSplitView(tab)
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
        try await rendered("WebKit reported the complete page layout") { ready(view) }
        try await check(browser, tab, view, root)
    }

    func testAPagesOwnPrintButtonOpensOnePanel() async throws {
        try await withPrintPanels(html: """
            <!doctype html><title>Receipt</title><button onclick="print()">Print</button>
            """) { _, _, view, clock in
            let bridge = try await view.evaluateJavaScript("typeof window.webkit")
            XCTAssertEqual(bridge as? String, "undefined", "The page can reach Xenon's message handlers")
            let press = "document.querySelector('button').click(); 0"
            _ = try await view.evaluateJavaScript(press)
            try await self.printPanelDrew(view, times: 1)
            _ = try await view.evaluateJavaScript("for (let i = 0; i < 100; i++) print(); 0")
            try await self.closePrintPanel(on: clock)
            _ = try await view.evaluateJavaScript(press)
            XCTAssertNil(UIPrintInteractionController.shared.printFormatter, "The page asked again within a second")
            let quiet = clock.expectSleep("A page that keeps asking waits another second")
            clock.advance()
            await self.fulfillment(of: [quiet], timeout: 15)
            for _ in 0..<600 where UIPrintInteractionController.shared.printFormatter == nil {
                clock.advance()
                _ = try await view.evaluateJavaScript(press)
                await ScreenRefreshes.wait(1)
            }
            try await self.printPanelDrew(view, times: 2)
        }
    }

    func testAPageThatPrintsWhileLoadingGetsOnePanelOnceItHasLoaded() async throws {
        try await withPrintPanels(html: "<script>print(); print()</script><p>Ticket</p>") { _, _, view, _ in
            try await self.printPanelDrew(view, times: 1)
        }
    }

    func testOnlyAFrameOfThePagesOwnSitePrintsAndOnlyItself() async throws {
        let silent = try LocalPageFixture(silent: true) { _ in nil }
        let picture = try silent.url()
        let elsewhere = try LocalPageFixture { $0 == "/style" ? ("text/css", Data("u { display: none }".utf8)) : nil }
        let style = try elsewhere.url("/style"), refused = try elsewhere.url("/refused")
        try await withPrintPanels(html: """
            <p>Order</p><iframe sandbox="allow-scripts allow-modals" srcdoc="<script>print()</script>"></iframe>
            """) { _, _, view, clock in
            // The other frame asked before the page finished loading, so its request came before this answer.
            _ = try await view.evaluateJavaScript("0")
            XCTAssertNil(UIPrintInteractionController.shared.printFormatter, "Another site's frame printed the page")
            // Sites write what they print into a frame of their own, which replaces the document Xenon prepared.
            _ = try await view.evaluateJavaScript("""
                const frame = document.body.appendChild(document.createElement('iframe')), said = [];
                const ticket = frame.contentDocument;
                ticket.write('<meta http-equiv=Content-Security-Policy content="img-src \(picture)">' +
                    '<link rel=stylesheet href="\(style)"><style>b { color: red } p { background: url(\(refused)) }' +
                    's { display: none } input[value^="12"] ~ s { display: block }</style><b>Draft</b><u>Unstyled</u>' +
                    '<p>Ticket</p><input><canvas width=9 height=9></canvas><s>A style rule read the answer</s>');
                ticket.close();
                // The policy stays with the frame, as one sent in a header does, and its copy does not show it.
                ticket.querySelector('meta').remove();
                ticket.querySelector('style').sheet.insertRule('b { display: none }');
                ticket.querySelector('input').value = '12A';
                ticket.querySelector('canvas').getContext('2d').fillRect(0, 0, 9, 9);
                frame.contentWindow.onbeforeprint = () => { said.push('before'); ticket.body.append('Admit one'); };
                frame.contentWindow.onafterprint = () => said.push('after');
                frame.contentWindow.print(); 0
                """)
            let printed = try await self.printedDocument()
            XCTAssertEqual(printed, ["Ticket", "Admit one", "12A", "1 drawing"])
            XCTAssertEqual(elsewhere.count("/refused"), 0, "The copy loaded what the site's policy refused")
            let said = try await view.evaluateJavaScript("said") as? [String]
            XCTAssertEqual(said, ["before", "after"])

            let rested = clock.expectFinish("The page may ask again")
            try await self.closePrintPanel(on: clock)
            clock.advance()
            await self.fulfillment(of: [rested], timeout: 15)
            // The frame asks for the picture first, and then its copy does.
            _ = try await view.evaluateJavaScript("""
                ticket.body.innerHTML = '<p>Seat</p><img src=\(picture)>'; frame.contentWindow.print(); 0
                """)
            try await self.rendered("The copy waits for its picture") { silent.trace().contains("#2 opened") }
            XCTAssertNil(UIPrintInteractionController.shared.printFormatter, "The panel opened before the copy was ready")
            clock.advance()
            let late = try await self.printedDocument()
            XCTAssertEqual(late.first, "Seat", "A picture that never arrives kept the panel closed")
        }
    }

    func testAPDFInAFramePrintsAllItsPages() async throws {
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { $0.beginPage(); $0.beginPage() }
        try await withPrintPanels(html: "<p>Order</p>", pdf: pdf) { _, _, view, _ in
            _ = try await view.evaluateJavaScript("""
                const frame = document.body.appendChild(document.createElement('iframe'));
                frame.onload = () => frame.contentWindow.print();
                frame.src = '/ticket.pdf'; 0
                """)
            try await self.rendered("The panel lays out both pages") {
                UIPrintInteractionController.shared.printFormatter?.pageCount == 2
            }
        }
    }

    func testAPageThatIsNotOnScreenOpensNoPrintPanel() async throws {
        try await withPrintPanels(html: "<p>Statement</p>", isPrivate: true) { browser, tab, view, _ in
            @MainActor func assertNoPanel(_ reason: String) async throws {
                _ = try await view.evaluateJavaScript("print(); 0")
                XCTAssertNil(UIPrintInteractionController.shared.printFormatter, reason)
            }
            browser.tabManager.newTab(isPrivate: true)
            XCTAssertFalse(tab.isDisplayedInWindow())
            try await assertNoPanel("A tab in the background printed")
            browser.tabManager.select(tab)

            browser.noteBackgrounding()
            browser.returnToForeground()
            XCTAssertTrue(tab.isPrivateLocked() && tab.isDisplayedInWindow())
            try await assertNoPanel("A locked private tab printed")
            await browser.privacy.unlockPrivate()
            XCTAssertFalse(tab.isPrivateLocked())

            let page = try XCTUnwrap(view.url)
            tab.load(try XCTUnwrap(URL(string: "http://127.0.0.1:1/")))
            try await self.rendered("The failed page's error") { tab.pageError != nil }
            try await assertNoPanel("The page under an error printed")

            guard await self.completedNavigation(of: tab, action: { tab.load(page) }) else { return }
            _ = try await view.evaluateJavaScript("print(); 0")
            try await self.printPanelDrew(view, times: 1)
        }
    }

    func testAReceiptWindowThatClosesItselfWaitsForItsPrintPanel() async throws {
        try await withPrintPanels(html: "<p>Receipt</p>") { browser, tab, view, clock in
            view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            _ = try await view.evaluateJavaScript("void window.open('/receipt')")
            try await self.rendered("The receipt opened in its own tab") {
                browser.tabManager.selectedTab !== tab && browser.tabManager.selectedTab?.finished == true
            }
            let receipt = try XCTUnwrap(browser.tabManager.selectedTab)
            let page = receipt.displayWebView()
            let window = try self.showing(page)
            defer { window.isHidden = true; window.rootViewController = nil }
            _ = try await page.evaluateJavaScript("print(); close(); 0")
            try await self.printPanelDrew(page, times: 1)
            XCTAssertTrue(browser.tabManager.tabs.contains { $0 === receipt }, "The window closed under its print panel")
            try await self.closePrintPanel(on: clock)
            XCTAssertFalse(browser.tabManager.tabs.contains { $0 === receipt }, "The window stayed open")
        }
    }

    func testAReceiptWrittenIntoABlankWindowPrintsOnceItHasLoadedOnScreen() async throws {
        try await withWrittenReceipt(then: "receipt.print()") { _, page, _, logo in
            // The page draws while its logo is still on the way.
            _ = try await page.callAsyncJavaScript("for (let i = 0; i < 3; i++) await new Promise(requestAnimationFrame)",
                                                   contentWorld: .page)
            XCTAssertNil(UIPrintInteractionController.shared.printFormatter, "The panel opened before the receipt had loaded")
            logo.signal()
            try await self.printPanelDrew(page, times: 1)
            let printed = try await self.printedDocument()
            XCTAssertEqual(printed.first, "Paid")
        }
    }

    func testAWrittenReceiptThatClosesItselfWaitsForItsPrintPanel() async throws {
        try await withWrittenReceipt(then: "receipt.print(); receipt.close()") { browser, page, clock, _ in
            // WebKit stops the logo of a window that closes, so the page loads no further.
            try await self.printPanelDrew(page, times: 1, state: "interactive")
            XCTAssertTrue(browser.tabManager.selectedTab?.loadedWebView === page, "The window closed under its print panel")
            try await self.closePrintPanel(on: clock)
            XCTAssertFalse(browser.tabManager.tabs.contains { $0.loadedWebView === page }, "The window stayed open")
        }
    }

    /// Opens a window without an address, writes a receipt into it and runs `script`, all in one turn of the page and so
    /// before the window's tab is on screen. The receipt's logo arrives once `check` signals.
    private func withWrittenReceipt(then script: String,
                                    check: (BrowserStore, WKWebView, CoverClock, DispatchSemaphore) async throws -> Void) async throws {
        let arrives = DispatchSemaphore(value: 0)
        defer { arrives.signal() }
        let shop = try LocalPageFixture { _ in
            _ = arrives.wait(timeout: .now() + 60)
            return ("image/png", LocalPageFixture.pixel)
        }
        let logo = try shop.url()
        try await withPrintPanels(html: "<p>Order</p>") { browser, tab, view, clock in
            view.configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
            _ = try await view.callAsyncJavaScript("""
                const receipt = window.open('');
                receipt.document.write(markup);
                receipt.document.close();
                \(script);
                """, arguments: ["markup": Self.hearsPrinting + "<p>Paid</p><img src='\(logo)'>"], contentWorld: .page)
            guard let receipt = browser.tabManager.selectedTab, receipt !== tab, let page = receipt.loadedWebView else {
                return XCTFail("The window closed without printing")
            }
            XCTAssertNil(UIPrintInteractionController.shared.printFormatter, "The window printed before it was on screen")
            let window = try self.showing(page)
            defer { window.isHidden = true; window.rootViewController = nil }
            try await check(browser, page, clock, arrives)
        }
    }

    /// Each event is heard with how far the page had loaded.
    private static let hearsPrinting = """
        <script>heard = []; for (const name of ['beforeprint', 'afterprint'])
        addEventListener(name, () => heard.push(name + ' ' + document.readyState))</script>
        """

    /// Waits for a print panel to draw the page, which is when WebKit sends the page both print events.
    /// UIKit reports only the first panel of a process to its delegate.
    private func printPanelDrew(_ view: WKWebView, times: Int, state: String = "complete", file: StaticString = #filePath, line: UInt = #line) async throws {
        var heard: [String]?
        for _ in 0..<600 where (heard?.count ?? 0) < times * 2 {
            heard = try await view.evaluateJavaScript("heard") as? [String]
            await ScreenRefreshes.wait(1)
        }
        XCTAssertEqual(heard, Array(repeating: ["beforeprint \(state)", "afterprint \(state)"], count: times).flatMap(\.self),
                       "The page was not drawn by \(times) print panels", file: file, line: line)
    }

    /// The lines, answers and drawings in the document that the open panel prints.
    private func printedDocument() async throws -> [String] {
        try await rendered("The print panel's document") { UIPrintInteractionController.shared.printFormatter != nil }
        let formatter = try XCTUnwrap(UIPrintInteractionController.shared.printFormatter as? UIViewPrintFormatter)
        let document = try XCTUnwrap(formatter.view as? WKWebView)
        let lines = try await document.callAsyncJavaScript("""
            return [...document.body.innerText.split('\\n'), ...[...document.querySelectorAll('input')].map(field => field.value),
                    document.querySelectorAll('img[src^="data:image/png"]').length + ' drawing'].map(line => line.trim()).filter(Boolean)
            """, contentWorld: .defaultClient)
        return try XCTUnwrap(lines as? [String])
    }

    private func closePrintPanel(on clock: CoverClock) async throws {
        let closed = clock.expectSleep("The print panel closed")
        await dismissPrintPanel()
        await fulfillment(of: [closed], timeout: 15)
        XCTAssertEqual(clock.deadlines.last, .seconds(1))
    }

    /// UIKit ignores a dismissal while the panel is still opening, and opens no other panel until this one is gone.
    /// `printPage` clears the formatter once it is.
    private func dismissPrintPanel() async {
        let printer = UIPrintInteractionController.shared
        for refresh in 0..<600 where printer.printFormatter != nil {
            // Asked again while it closes, UIKit leaves the next panel half drawn.
            if refresh.isMultiple(of: 120) { printer.dismiss(animated: false) }
            await ScreenRefreshes.wait(1)
        }
        XCTAssertNil(printer.printFormatter, "The print panel stayed open")
        printer.printFormatter = nil
    }

    private func withPrintPanels(html: String, isPrivate: Bool = false, pdf: Data? = nil,
                                 check: (BrowserStore, BrowserTab, WKWebView, CoverClock) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let page = Self.hearsPrinting + html
        let local = try LocalPageFixture { route in
            if route == "/ticket.pdf", let pdf { return ("application/pdf", pdf) }
            return ("text/html", Data(page.utf8))
        }
        let clock = CoverClock(expected: nil)
        let browser = fixture.launch(clock: clock, authenticateOwner: { _ in true })
        await browser.tabManager.finishRestoration()
        await browser.privacy.prepareContentRules()
        if isPrivate { await browser.privacy.setPrivateLock(true) }
        let tab = browser.tabManager.newTab(isPrivate: isPrivate)
        let view = tab.displayWebView()
        let window = try showing(view)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let address = try local.url()
        guard await completedNavigation(of: tab, action: { tab.load(address) }) else { return }
        do { try await check(browser, tab, view, clock) } catch {
            await dismissPrintPanel()
            throw error
        }
        await dismissPrintPanel()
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
            try await rendered("The edited page is offered for saving") {
                root.presentedViewController is UIDocumentPickerViewController
            }
        }
    }

    private func checkLockedOutput(markup: Bool, opened: Bool = true) async throws {
        try await withPageOutput(markup: markup, opened: opened) { browser, tab, data, root, output in
            // Two in-flight PDF generations can finish after the first viewer is already visible.
            let second = try PageDocument(data: data)
            tab.present(second, markup: !markup)
            XCTAssertTrue(root.presentedViewController === output)
            browser.noteBackgrounding()
            XCTAssertTrue(browser.privacy.isLocked(tab))
            XCTAssertTrue(output.view.isHidden, "The private document must be hidden as soon as the tab locks")
            try await rendered("Private output dismissed") { root.presentedViewController == nil }
        }
    }

    private func withPageOutput(markup: Bool, opened: Bool = true, check: (BrowserStore, BrowserTab, Data, UIViewController,
                                                      UIViewController) async throws -> Void) async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        await browser.privacy.setPrivateLock(true)
        let tab = browser.tabManager.newTab(isPrivate: true)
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
            try await waitForPageOutput(in: root)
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
        defer { browser.tabManager.noteLeaving() }
        await browser.privacy.setPrivateLock(true)
        let regular = try XCTUnwrap(browser.tabManager.selectedTab)
        let privateTab = browser.tabManager.newTab(isPrivate: true)
        browser.tabManager.openInSplitView(regular)

        browser.noteBackgrounding()
        XCTAssertTrue(browser.privacy.isLocked(privateTab))
        XCTAssertFalse(browser.privacy.isLocked(regular))
        XCTAssertEqual(browser.tabManager.splitTab?.id, regular.id)
        XCTAssertEqual(browser.tabManager.listedTabs(private: false).map(\.id), [regular.id])
        XCTAssertTrue(browser.tabManager.listedTabs(private: true).isEmpty)

        await browser.privacy.unlockPrivate()
        await browser.privacy.setPrivateLock(false)
        XCTAssertTrue(browser.privacy.isLocked(privateTab))
        XCTAssertTrue(fixture.defaults.bool(forKey: PrivacyController.privateLockKey))
        XCTAssertTrue(browser.tabManager.listedTabs(private: true).isEmpty)

        await browser.privacy.unlockPrivate()
        XCTAssertFalse(browser.privacy.isLocked(privateTab))
        XCTAssertEqual(browser.tabManager.listedTabs(private: true).map(\.id), [privateTab.id])

        browser.tabManager.select(regular)
        XCTAssertEqual(browser.tabManager.splitTab?.id, privateTab.id)
        browser.noteBackgrounding()
        XCTAssertTrue(browser.privacy.isLocked(try XCTUnwrap(browser.tabManager.splitTab)))
        XCTAssertTrue(browser.tabManager.listedTabs(private: true).isEmpty)
        XCTAssertFalse(browser.privacy.isLocked(regular))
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
        await browser.privacy.setPrivateLock(true)
        let tab = browser.tabManager.newTab(isPrivate: true)
        browser.noteBackgrounding()
        leaveWhileAsking = { [weak browser] in browser?.noteBackgrounding() }

        await browser.privacy.unlockPrivate()
        await browser.tabManager.noteLeaving().value

        XCTAssertEqual(prompts, 1)
        XCTAssertTrue(browser.privacy.isLocked(tab))
        XCTAssertTrue(browser.tabManager.listedTabs(private: true).isEmpty)
    }

    func testOnlyAForegroundNewTabDismissesUndoAndStillAllowsReopening() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let url = try XCTUnwrap(URL(string: "https://closed.example/"))
        let page = browser.tabManager.newTab(url: url)
        browser.tabManager.close(page)
        XCTAssertEqual(browser.tabManager.undoTabs.map(\.id), [page.id])

        browser.tabManager.newTab(select: false)
        XCTAssertEqual(browser.tabManager.undoTabs.map(\.id), [page.id])
        let start = browser.tabManager.newTab()
        XCTAssertTrue(browser.tabManager.undoTabs.isEmpty)
        XCTAssertEqual(browser.tabManager.recentlyClosed.map(\.url), [url])

        browser.tabManager.perform(.reopenClosedTab, in: start)
        XCTAssertEqual(browser.tabManager.selectedTab?.url, url)
        await browser.tabManager.noteLeaving().value
    }

    func testReopeningFromStartPageKeepsTheCurrentTabAndRestoresTheGroupPosition() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let start = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.tabManager.newGroup(named: "Work")
        let group = try XCTUnwrap(browser.tabManager.currentGroup)
        let url = try XCTUnwrap(URL(string: "https://closed.example/"))
        let page = browser.tabManager.newTab(url: url)
        let neighbor = browser.tabManager.newTab()
        browser.tabManager.close(page)
        browser.tabManager.select(start)
        await browser.tabManager.noteLeaving().value

        let relaunched = await fixture.browser()
        let original = try XCTUnwrap(relaunched.tabManager.selectedTab)
        let recent = try XCTUnwrap(relaunched.tabManager.recentlyClosed.first)
        relaunched.tabManager.reopen(recent, in: original)
        await relaunched.tabManager.noteLeaving().value
        XCTAssertEqual(relaunched.tabManager.currentGroup, group)
        XCTAssertEqual(relaunched.tabManager.selectedTab?.url, url)
        XCTAssertNil(original.url)
        XCTAssertEqual(relaunched.tabManager.tabs(inGroup: group).map(\.url), [nil, url, neighbor.url])
        let emptyClosed = await fixture.browser().tabManager.recentlyClosed.isEmpty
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
        browser.tabManager.close(Set(browser.tabManager.listedTabs(private: false).map(\.id)))
        await browser.tabManager.noteLeaving().value
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [keep])
        XCTAssertEqual(browser.tabManager.recentlyClosed.map(\.url), [close])
        let restored = await fixture.browser()
        XCTAssertEqual(restored.tabManager.selectedTab?.url, keep)
        XCTAssertEqual(restored.tabManager.currentGroup, group.id)
    }

    func testTabOverviewSelectsAndClosesAPrivateTab() async throws {
        let page = try article()
        try await withBrowserWindow(privateTab: true) { browser, window in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            let view = try await loadArticle(page, in: tab)
            let width = view.bounds.width
            XCTAssertGreaterThan(width, 0)
            try await activate("Tabs", in: window)
            // SwiftUI can omit the pager's identifier while exposing its cards.
            let name = "Private tab, Reading fixture"
            let card = try await settledElement(name, in: window)
            let grid = try await reader(for: card, in: window)
            XCTAssertGreaterThanOrEqual(grid.bounds.width, width - 2)
            XCTAssertNil(accessible("Close tab overview", in: window))
            try await control("browser.pagePreview", in: window)
            try await activate(name, in: window)
            try await rendered("the private article") {
                grid.window == nil && view.window === window
            }
            XCTAssertTrue(browser.tabManager.selectedTab === tab)
            try await checkArticle(in: tab)
            try await activate("Tabs", in: window)
            try await activate("Close private tab, Reading fixture", in: window)
            try await rendered("the empty private stack") {
                self.accessible(name, in: window) == nil && self.accessible("New private tab", in: window) != nil
            }
            XCTAssertFalse(browser.tabManager.tabs.contains { $0 === tab })
        }
    }

    func testCloseStaysOnThePreviewInStackAndInsideItsTile() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let title = "A reading fixture whose title wraps onto another line"
        let page = try article(title: title)
        try fixture.write([BrowserFixture.Tab(title: title, url: page.url(), group: nil, selected: true)],
                          key: "browser.session.v1")
        let browser = await fixture.browser()
        await browser.privacy.prepareContentRules()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let web = try showing(tab.displayWebView())
        defer { web.isHidden = true; web.rootViewController = nil }
        try await rendered("restored article preview") { tab.snapshots.cachedPreview != nil }
        try await checkArticle(in: tab)

        // Only the layout changes. Mount each overview over the same real preview.
        let stop = try publishAccessibility()
        defer { stop() }
        for tiles in [false, true] {
            fixture.defaults.set(tiles ? "Tiles" : "Stack", forKey: ToolbarOptions.tabLayoutKey)
            tab.title = tiles ? "Reading fixture" : title
            let window = try mountOverview(of: browser, in: fixture)
            defer { window.isHidden = true; window.rootViewController = nil }
            window.traitOverrides.preferredContentSizeCategory = tiles ? .large : .accessibilityExtraExtraExtraLarge
            if tiles {
                // Closed Duo in landscape, camera above the grid and home indicator below it.
                window.frame.size = CGSize(width: 678, height: 466)
                window.rootViewController?.additionalSafeAreaInsets = UIEdgeInsets(top: 82, left: 0, bottom: 34, right: 0)
            }
            window.layoutIfNeeded()
            let closeTitle = "Close " + tab.title
            try await rendered("resting preview and close button") {
                guard let picture = self.accessible("browser.pagePreview", in: window),
                      let close = self.accessible(closeTitle, in: window) else { return false }
                return !picture.accessibilityFrame.isEmpty && !close.accessibilityFrame.isEmpty
            }
            let card = try await control(tab.title, in: window)
            let picture = try await control("browser.pagePreview", in: window)
            let close = try await control(closeTitle, in: window)
            let frame = close.accessibilityFrame
            if tiles {
                XCTAssertTrue(card.accessibilityFrame.insetBy(dx: -1, dy: -1).contains(frame))
                let newTab = try await control("New tab", in: window)
                XCTAssertLessThan(card.accessibilityFrame.maxY, newTab.accessibilityFrame.minY,
                                  "The bottom bar covers the tile's caption")
            } else {
                XCTAssertGreaterThanOrEqual(frame.minY, picture.accessibilityFrame.minY - 1)
                XCTAssertGreaterThanOrEqual(frame.minX, picture.accessibilityFrame.minX - 1)
            }
        }
    }

    func testAnEmptyTabListSaysWhatPrivateTabsAreFor() async throws {
        try await withBrowserWindow(prepare: { $0.defaults.set("Tab List", forKey: ToolbarOptions.tabsOpenKey) }) { _, window in
            try await activate("Tabs", in: window)
            try await activate("Show private tabs", in: window)
            try await control("Private tabs stay out of your history, and their cookies go when you close them.", in: window)
        }
    }

    func testPageNoticesStayCenteredAboveTheAddressWithASideRail() async throws {
        try await withBrowserWindow(buttons: "newTab,closeTab,handle,tabs,search,darkPage", prepare: { fixture in
            fixture.defaults.set(true, forKey: ToolbarOptions.rightKey)
            fixture.defaults.set(1.0, forKey: "xenon.pill.fraction")
            fixture.defaults.set("Bottom", forKey: AddressPosition.foldedKey)
            fixture.defaults.set("Bottom", forKey: AddressPosition.openKey)
            fixture.defaults.set(-1, forKey: NoticeKind.undoClose.durationKey)
        }) { browser, window in
            browser.tabManager.newTab().wantsAddressFocus = false
            try await activate("Close Tab", in: window)
            // The notice is accessible while it is still sliding out from behind the address.
            let notice = try await settledElement("Undo close tab", in: window)
            let rail = try await control("Dark Page", in: window)
            let address = try await control("Address", in: window)
            let frame = notice.accessibilityFrame
            XCTAssertFalse(frame.isEmpty)
            XCTAssertEqual(frame.midX, UIAccessibility.convertToScreenCoordinates(window.bounds, in: window).midX, accuracy: 1)
            XCTAssertLessThan(frame.maxX, rail.accessibilityFrame.minX)
            XCTAssertLessThan(frame.maxY, address.accessibilityFrame.minY)
        }
    }

    func testUndoReopensTheClosedPageAlongsideItsNeighbor() async throws {
        let page = try article(title: "Closed article")
        try await withBrowserWindow(prepare: { $0.defaults.set(-1, forKey: NoticeKind.undoClose.durationKey) }) { browser, window in
            let neighbor = try XCTUnwrap(browser.tabManager.selectedTab)
            let tab = browser.tabManager.newTab()
            tab.wantsAddressFocus = false
            try await loadArticle(page, in: tab)
            let tabs = try await control("Tabs", in: window)
            let count = try XCTUnwrap(tabs.accessibilityValue)
            try await activate("Tabs", in: window)
            try await activate("Close Closed article", in: window)
            try await reopenArticle(page, in: browser, window: window)
            let restored = try await control("Tabs", in: window)
            XCTAssertEqual(restored.accessibilityValue, count)
            XCTAssertTrue(browser.tabManager.tabs.contains { $0 === neighbor })
        }
    }

    private func reopenArticle(_ page: LocalPageFixture, in browser: BrowserStore, window: UIWindow) async throws {
        let before = page.count("/")
        try await activate("Undo close tab", in: window)
        try await rendered("the reopened document") {
            guard let tab = browser.tabManager.selectedTab else { return false }
            return page.count("/") > before && tab.loadedWebView?.window === window && !tab.isLoading
                && self.accessible("Undo close tab", in: window) == nil
        }
        try await checkArticle(in: XCTUnwrap(browser.tabManager.selectedTab))
    }

    func testUndoCloseStaysUsableBesideAnUnexpectedCloseNotice() async throws {
        let page = try article()
        try await withBrowserWindow(buttons: "closeTab,handle,tabs", prepare: { fixture in
            fixture.defaults.set(UUID().uuidString, forKey: "xenon.feedback.activeSession")
            fixture.defaults.set(-1, forKey: NoticeKind.unexpectedClose.durationKey)
            fixture.defaults.set(-1, forKey: NoticeKind.undoClose.durationKey)
            try fixture.write([BrowserFixture.Tab(title: "Start Page", url: nil, group: nil, selected: nil),
                               BrowserFixture.Tab(title: "Closed article", url: page.url(), group: nil, selected: true)],
                              key: "browser.session.v1")
        }) { browser, window in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            try await rendered("restored article") { page.count("/") > 0 && !tab.isLoading }
            try await checkArticle(in: tab)
            try await control("Send Report", in: window)
            try await activate("Close Tab", in: window)
            try await control("Undo close tab", in: window)
            XCTAssertNotNil(accessible("Send Report", in: window))
            try await reopenArticle(page, in: browser, window: window)
            try await activate("Dismiss crash report", in: window)
            try await rendered("dismissed report") { self.accessible("Send Report", in: window) == nil }
            XCTAssertNil(accessible("Send Feedback", in: window))
        }
    }

    func testTheFrontCardOfTheStackOffersVoiceOverTheNextTab() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        try fixture.write([
            BrowserFixture.Tab(title: "First", url: nil, group: nil, selected: true),
            BrowserFixture.Tab(title: "Second", url: nil, group: nil, selected: nil)
        ], key: "browser.session.v1")
        let browser = await fixture.browser()
        browser.tabManager.tabs[0].title = "First"
        browser.tabManager.tabs[1].title = "Second"
        let stop = try publishAccessibility()
        defer { stop() }
        let window = try await showingOverview(of: browser, in: fixture)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await control("First", in: window)
        let actions = elements(in: window) { $0.accessibilityLabel == "First" }
            .flatMap { $0.accessibilityCustomActions ?? [] }.map(\.name)
        XCTAssertTrue(actions.contains("Next Tab"), "The front card offers \(actions)")
        XCTAssertFalse(actions.contains("Previous Tab"), "The first card has no tab before it")
    }

    func testSearchAndReorderUseTabIdentityWithinTheUnlockedSide() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let main = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.tabManager.newGroup(named: "Weekends")
        let blank = try XCTUnwrap(browser.tabManager.selectedTab)
        let first = browser.tabManager.newTab(url: URL(string: "https://news.example/one"))
        let second = browser.tabManager.newTab(url: URL(string: "https://news.example/two"))
        first.title = "Travel"
        second.title = "Travel"
        let secret = browser.tabManager.newTab(isPrivate: true, url: first.url)
        secret.title = first.title
        let found = browser.tabManager.listedTabs(in: main.set, matching: "travel")
        XCTAssertEqual(found.map(\.id), [first.id, second.id])
        XCTAssertEqual(browser.tabManager.listedTabs(in: main.set, matching: "NEWS.example").map(\.id), [first.id, second.id])
        XCTAssertEqual(browser.tabManager.listedTabs(in: main.set, matching: "weekend").map(\.id), [blank.id, first.id, second.id])
        XCTAssertEqual(browser.tabManager.listedTabs(in: secret.set, matching: "Travel").map(\.id), [secret.id])
        fixture.defaults.set(true, forKey: PrivacyController.privateLockKey)
        XCTAssertTrue(browser.tabManager.listedTabs(in: secret.set, matching: "Travel").isEmpty)
        XCTAssertFalse(browser.tabManager.reorder(secret.id, onto: first.id))
        browser.tabManager.select(found[1])
        XCTAssertEqual(browser.tabManager.currentGroup, first.group)
        XCTAssertTrue(browser.tabManager.reorder(second.id, onto: first.id))
        browser.tabManager.togglePin(first)
        XCTAssertFalse(browser.tabManager.reorder(second.id, onto: first.id))
        XCTAssertEqual(browser.tabManager.siblings(of: first).map(\.id), [first.id, blank.id, second.id])
        browser.tabManager.togglePin(first)
        XCTAssertTrue(browser.tabManager.reorder(second.id, onto: blank.id))
        await browser.tabManager.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertEqual(restored.tabManager.listedTabs(private: false).map(\.url), [first.url, second.url, nil])
        XCTAssertEqual(restored.tabManager.selectedTab?.url, second.url)
    }

    func testRemovingAGroupKeepsItsPagesAndSplitWithoutChangingSelection() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let main = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.tabManager.newGroup(named: "Reading")
        let group = try XCTUnwrap(browser.tabManager.currentGroup)
        let first = try XCTUnwrap(browser.tabManager.selectedTab)
        let second = browser.tabManager.newTab(url: URL(string: "https://second.example/"))
        browser.tabManager.togglePin(first)
        browser.tabManager.openInSplitView(first)
        browser.tabManager.deleteGroup(group)
        await browser.tabManager.noteLeaving().value
        XCTAssertTrue(browser.tabManager.groups.isEmpty)
        XCTAssertNil(browser.tabManager.currentGroup)
        XCTAssertEqual(browser.tabManager.tabs(inGroup: nil).map(\.id), [first.id, main.id, second.id])
        XCTAssertEqual(browser.tabManager.selectedTab?.id, second.id)
        XCTAssertEqual(browser.tabManager.splitTab?.id, first.id)
        let restored = await fixture.browser()
        XCTAssertEqual(restored.tabManager.tabs(inGroup: nil).map(\.url), [nil, nil, second.url])
        XCTAssertEqual(restored.tabManager.tabs.map(\.isPinned), [true, false, false])
        XCTAssertEqual(restored.tabManager.selectedTab?.url, second.url)
        XCTAssertTrue(restored.tabManager.recentlyClosed.isEmpty)
    }

    func testClosingGroupMembersClosesPinsAndRestoresThemOnUndo() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let main = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.tabManager.newGroup(named: "Same")
        let empty = try XCTUnwrap(browser.tabManager.currentGroup)
        browser.tabManager.move([try XCTUnwrap(browser.tabManager.selectedTabID)], toGroup: nil)
        XCTAssertNil(browser.tabManager.selectedTab)
        XCTAssertTrue(browser.tabManager.tabs(inGroup: empty).isEmpty)
        browser.tabManager.newGroup(named: "Same")
        let reading = try XCTUnwrap(browser.tabManager.currentGroup)
        browser.tabManager.renameGroup(reading, to: "  Articles ")
        browser.tabManager.moveGroup(reading, by: -1)
        let pinned = try XCTUnwrap(browser.tabManager.selectedTab)
        browser.tabManager.togglePin(pinned)
        let article = browser.tabManager.newTab(url: URL(string: "https://news.example/"))
        browser.tabManager.openInSplitView(main)
        await browser.tabManager.noteLeaving().value
        let restoredGroups = await fixture.browser().tabManager.groups.map(\.name)
        XCTAssertEqual(restoredGroups, ["Articles", "Same"])

        browser.tabManager.deleteGroup(empty, closingTabs: true)
        XCTAssertEqual(browser.tabManager.selectedTab?.id, article.id)
        browser.tabManager.deleteGroup(reading, closingTabs: true)
        await browser.tabManager.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertTrue(restored.tabManager.groups.isEmpty)
        XCTAssertEqual(restored.tabManager.tabs.map(\.isPinned), [false, false])
        XCTAssertEqual(restored.tabManager.recentlyClosed.map(\.url), [article.url])
        XCTAssertEqual(browser.tabManager.splitTabID, main.id)
        XCTAssertEqual(browser.tabManager.selectedTabID, browser.tabManager.tabs.last?.id)
        browser.tabManager.undoClose()
        XCTAssertEqual(browser.tabManager.tabs.map(\.isPinned), [true, false, false, false])
        XCTAssertEqual(browser.tabManager.selectedTab?.url, article.url)
        XCTAssertNil(browser.tabManager.currentGroup)
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [nil, nil, nil, article.url])
        await browser.tabManager.noteLeaving().value
    }

    func testOnlyAnActiveNewTabPreparesWebKitBeforeTheFirstAddress() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        defer { browser.tabManager.noteLeaving() }
        let start = try XCTUnwrap(browser.tabManager.selectedTab)
        let background = browser.tabManager.newTab(select: false)
        XCTAssertNil(start.loadedWebView)
        XCTAssertNil(background.loadedWebView)
        XCTAssertEqual(browser.tabManager.tabOpenEvents, 0)

        let blank = browser.tabManager.newTab(in: TabSet(isPrivate: true, group: nil))
        XCTAssertEqual(browser.tabManager.tabOpenEvents, 1)
        let prepared = try XCTUnwrap(blank.loadedWebView)
        XCTAssertFalse(prepared.configuration.websiteDataStore.isPersistent)
        XCTAssertNil(prepared.url)
        XCTAssertFalse(prepared.isLoading)
        // The first address waits for its page's scripts, so they are read and installed while the keyboard comes up.
        try await rendered("Page scripts installed before the first address") { blank.pageScriptsReady }
        // Snapshot script identities eagerly: WebKit's userScripts getter can alias its live mutable array.
        let installed = prepared.configuration.userContentController.userScripts.map { (id: ObjectIdentifier($0), source: $0.source) }
        XCTAssertTrue(installed.contains { $0.source.contains("__xenonSetDark") },
                      "A new tab must install its dark page script before reporting page scripts ready")
        XCTAssertTrue(installed.contains { $0.source.contains("Readability") },
                      "A new tab must install its reader script before reporting page scripts ready")
        // When privacy settings first arrive after prewarm, append the small privacy script without
        // removing and re-sending the prewarmed page scripts over IPC.
        blank.configurePrivacy(ruleList: nil, filters: [], settings: browser.profile.preferences.privacy)
        let afterPrivacy = prepared.configuration.userContentController.userScripts.map { (id: ObjectIdentifier($0), source: $0.source) }
        XCTAssertTrue(afterPrivacy.contains { $0.source.contains("globalPrivacyControl") },
                      "Privacy settings must install the privacy script")
        XCTAssertEqual(afterPrivacy.count, installed.count + 1)
        XCTAssertTrue(afterPrivacy.map(\.id).starts(with: installed.map(\.id)),
                      "Initial privacy settings must append without removing and reinstalling prewarmed page scripts")
        // Applying unchanged privacy settings must keep every installed script intact.
        blank.configurePrivacy(ruleList: nil, filters: [], settings: browser.profile.preferences.privacy)
        let afterRepeatIDs = prepared.configuration.userContentController.userScripts.map(ObjectIdentifier.init)
        XCTAssertEqual(afterRepeatIDs, afterPrivacy.map(\.id),
                       "Unchanged privacy settings must not reinstall user scripts")
        browser.tabManager.select(start)
        XCTAssertNil(blank.loadedWebView)
        fixture.defaults.set(true, forKey: PrivacyController.privateLockKey)
        XCTAssertTrue(browser.privacy.isLocked(blank))
        // A background private tab stays locked and does not prewarm.
        XCTAssertNil(browser.tabManager.newTab(isPrivate: true, select: false).loadedWebView)
        XCTAssertEqual(browser.tabManager.tabOpenEvents, 1)
        // A fresh active private search opens unlocked and prewarms WebKit while existing private tabs stay locked.
        let freshPrivate = browser.tabManager.newTab(isPrivate: true)
        XCTAssertFalse(browser.privacy.isLocked(freshPrivate))
        XCTAssertNotNil(freshPrivate.loadedWebView)
        XCTAssertEqual(browser.tabManager.tabOpenEvents, 2)
        XCTAssertTrue(browser.tabManager.recentlyClosed.isEmpty)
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

    func testContextualButtonChoicesSurviveDisablingAndReopeningTheToolbar() async throws {
        // AppStorage resolves its suite when SwiftUI mounts the preferences.
        struct ReaderChoices: View {
            var preferences = ContextualButtonPreferences()
            let apply: (ContextualButtonPreferences) -> Void

            var body: some View {
                Color.clear.onAppear { apply(preferences) }
            }
        }

        let defaults = makeIsolatedDefaults()
        func mount(_ apply: @escaping (ContextualButtonPreferences) -> Void) async throws {
            let appeared = expectation(description: "Contextual button preferences loaded")
            let content = ReaderChoices { choices in
                apply(choices)
                appeared.fulfill()
            }
            let window = try hosting(UIHostingController(rootView: content.defaultAppStorage(defaults)))
            defer { window.isHidden = true }
            await fulfillment(of: [appeared], timeout: 15)
        }
        try await mount { choices in
            XCTAssertTrue(choices.enabled)
            XCTAssertTrue(choices.visibility(.readerAppearance).wrappedValue)
            choices.visibility(.readerAppearance).wrappedValue = false
            choices.enabled = false
        }
        try await mount { choices in
            XCTAssertFalse(choices.enabled)
            XCTAssertEqual(choices.actions(reader: true, listening: true, aside: false, translated: false), [])
            choices.enabled = true
        }
        try await mount { choices in
            XCTAssertTrue(choices.enabled)
            XCTAssertFalse(choices.visibility(.readerAppearance).wrappedValue)
            XCTAssertEqual(choices.actions(reader: true, listening: true, aside: false, translated: false),
                           [.pauseResume, .stopListening, .hideReader])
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
            let reads = fixture.defaults.hapticStrengthReads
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
            XCTAssertEqual(fixture.defaults.hapticStrengthReads, reads, "Ticks use the current strength without reading preferences")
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
        await browser.tabManager.finishRestoration()
        await other.tabManager.finishRestoration()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let url = try XCTUnwrap(URL(string: "https://example.test/page"))
        let privateTab = browser.tabManager.newTab(isPrivate: true, select: false)
        browser.tabManager.togglePin(privateTab)
        browser.haptics.toolbarAction(.addBookmark) { browser.library.toggleBookmark(for: tab) }()
        browser.tabManager.undoClose()
        XCTAssertTrue(local.isEmpty)
        browser.tabManager.togglePin(tab)
        browser.tabManager.togglePin(tab)
        XCTAssertEqual(local.count, 2)
        let page = Bookmark(title: "Page", url: url)
        browser.haptics.toolbarAction(.addBookmark) { browser.library.keepBookmark(page) }()
        browser.library.keepBookmark(page)
        browser.library.removeBookmark(page)
        browser.library.removeBookmark(page)
        XCTAssertEqual(local.count, 4)
        browser.haptics.toolbarAction(.addReadingList) { browser.library.toggleReadingList("Page", url) }()
        browser.library.removeReading(try XCTUnwrap(browser.profile.readingList.first))
        XCTAssertEqual(local.count, 6)
        XCTAssertTrue(remote.isEmpty)
        fixture.defaults.set("Strong", forKey: BrowserHaptics.Strength.key)
        other.library.toggleBookmark("Page", url)
        XCTAssertEqual(remote.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(remote.first).intensity, try XCTUnwrap(local.first).intensity)
        XCTAssertEqual(local.count, 6)
        fixture.defaults.set("Off", forKey: BrowserHaptics.Strength.key)
        browser.tabManager.close(tab)
        XCTAssertEqual(browser.tabManager.tabCloseEvents, 1)
        XCTAssertEqual(local.count, 6)
        fixture.defaults.set("Standard", forKey: BrowserHaptics.Strength.key)
        browser.tabManager.undoClose()
        browser.tabManager.undoClose()
        XCTAssertEqual(local.count, 7)
        XCTAssertEqual(remote.count, 1)
        await browser.tabManager.noteLeaving().value
        await other.tabManager.noteLeaving().value
    }

    func testSwipeCloseUsesStrongerFeedbackThanTappingClose() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let start = try XCTUnwrap(browser.tabManager.selectedTab)
        var impacts: [BrowserHaptics.Impact] = []
        browser.haptics.output = { impacts.append($0) }
        let card = browser.tabManager.newTab()
        browser.tabManager.close(card, swiped: true)
        let close = BrowserControl(title: "Close", symbol: "xmark", feedback: .actionOwned) { browser.tabManager.close(start) }
        close.activation(using: browser.haptics)()
        XCTAssertEqual(impacts.map(\.style), [.light, .medium, .soft])
        XCTAssertGreaterThan(try XCTUnwrap(impacts.first { $0.style == .medium }).intensity,
                             try XCTUnwrap(impacts.last).intensity)
        await browser.tabManager.noteLeaving().value
    }

    func testClosingTabsSilencesOnlyTheirPagesForGood() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let source = await fixture.browser()
        let destination = fixture.launch(sceneID: "second", sharing: source)
        await destination.tabManager.finishRestoration()
        await source.privacy.prepareContentRules()
        await destination.privacy.prepareContentRules()
        let sample = silentWAV().base64EncodedString()
        let site = try LocalPageFixture { _ in
            ("text/html", Data("<audio loop src='data:audio/wav;base64,\(sample)'></audio>".utf8))
        }
        // WebKit suspends a page that is off screen. This window also keeps the closed pages alive.
        let pages = UIStackView()
        pages.axis = .vertical
        pages.distribution = .fillEqually
        let host = UIViewController()
        host.view = pages
        let window = try hosting(host)
        defer { window.isHidden = true; window.rootViewController = nil }
        func open(_ path: String, isPrivate: Bool = false) async throws -> (tab: BrowserTab, view: WKWebView) {
            let tab = source.tabManager.newTab(isPrivate: isPrivate, url: try site.url(path))
            await completedNavigation(of: tab) { pages.addArrangedSubview(tab.displayWebView()) }
            return (tab, try XCTUnwrap(tab.loadedWebView))
        }

        // iOS pauses one page's sound when another page starts, so each part has a single player.
        for isPrivate in [false, true] {
            let player = try await open(isPrivate ? "/private" : "/regular", isPrivate: isPrivate)
            let idle = try await open(isPrivate ? "/private-idle" : "/regular-idle", isPrivate: isPrivate)
            try await play(player.view)
            source.tabManager.close(source.tabManager.newTab(isPrivate: isPrivate))
            XCTAssertFalse(source.tabManager.selectedTab === player.tab)
            try await assertPlaying(player.view, "after another tab was selected and closed")
            source.tabManager.close([player.tab.id, idle.tab.id])
            XCTAssertFalse(source.tabManager.tabs.contains { $0 === player.tab || $0 === idle.tab })
            try await assertSilenced(player.view)
            try await assertSilenced(idle.view)
        }

        let moved = try await open("/moved")
        try await play(moved.view)
        let start = try XCTUnwrap(destination.tabManager.selectedTab)
        XCTAssertTrue(destination.tabManager.reorder(moved.tab.id, onto: start.id))
        destination.tabManager.close(start)
        try await assertPlaying(moved.view, "after moving to another window")
        destination.tabManager.close(moved.tab)
        XCTAssertTrue(destination.tabManager.tabs.isEmpty)
        try await assertSilenced(moved.view)
    }

    /// One second of 8-bit, 8 kHz mono sound at zero volume. WebKit counts it as audible, and a test run stays quiet.
    private func silentWAV() -> Data {
        func bytes(_ value: UInt32, _ count: Int) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0.prefix(count)) } }
        let rate: UInt32 = 8000
        let format = bytes(16, 4) + bytes(1, 2) + bytes(1, 2) + bytes(rate, 4) + bytes(rate, 4) + bytes(1, 2) + bytes(8, 2)
        return Data("RIFF".utf8) + bytes(36 + rate, 4) + Data("WAVEfmt ".utf8) + format
            + Data("data".utf8) + bytes(rate, 4) + Data(repeating: 128, count: Int(rate))
    }

    /// Never waits for `play()`: without a sound output, as on the merge queue's Macs, it doesn't finish.
    private func play(_ view: WKWebView) async throws {
        _ = try await view.callAsyncJavaScript(
            "document.querySelector('audio').play().catch(() => {})", contentWorld: .page)
        try await assertPlaying(view, "once started")
    }

    /// WebKit still answers "playing" for a player that another page's sound paused. Only the page knows.
    private func assertPlaying(_ view: WKWebView, _ moment: String,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let page = view.url?.path ?? ""
        let state = await view.requestMediaPlaybackState()
        XCTAssertEqual(state, .playing, "\(page) \(moment)", file: file, line: line)
        let paused = try await view.callAsyncJavaScript(
            "return document.querySelector('audio').paused", contentWorld: .page) as? Bool
        XCTAssertEqual(paused, false, "\(page)'s player is paused \(moment)", file: file, line: line)
    }

    /// Reads the player, then has the page press Play again, as a site that restarts its own player does.
    private func assertSilenced(_ view: WKWebView, file: StaticString = #filePath, line: UInt = #line) async throws {
        let page = view.url?.path ?? ""
        let paused = try await view.callAsyncJavaScript("""
            const player = document.querySelector('audio'), stopped = player.paused
            player.play().catch(() => {})
            return [stopped, player.paused]
            """, contentWorld: .page) as? [Bool]
        XCTAssertEqual(paused, [true, true], "\(page)'s player is paused after its tab closed, then after Play",
                       file: file, line: line)
        let state = await view.requestMediaPlaybackState()
        XCTAssertNotEqual(state, .playing, "\(page) after its tab closed", file: file, line: line)
    }

    func testBulkCloseWritesOnlyTheFinalSessionAndKeepsTheNewestHundredPages() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let group = TabGroup(name: "Work")
        let pages = try (0...41).map { index in
            BrowserFixture.Tab(title: "Page \(index)", url: try XCTUnwrap(URL(string: "about:blank#page\(index)")),
                               group: index == 0 ? nil : group.id, selected: index == 7 ? true : nil)
        }
        let now = Date()
        let older = try (1...61).map { index in
            Bookmark(title: "Older \(index)", url: try XCTUnwrap(URL(string: "about:blank#older\(index)")), createdAt: now)
        }
        try fixture.write(older, key: "browser.recentlyClosed.v1")
        try fixture.write([group], key: "browser.groups.v1")
        try fixture.write(pages, key: "browser.session.v1")
        let browser = await fixture.browser()
        let survivor = browser.tabManager.tabs[41]
        browser.tabManager.openInSplitView(survivor)
        let sessionWrites = fixture.defaults.writeCount("browser.session.v1")
        let recentWrites = fixture.defaults.writeCount("browser.recentlyClosed.v1")

        let batch = Set(browser.tabManager.tabs[1...40].map(\.id))
        var impacts: [BrowserHaptics.Impact] = []
        browser.haptics.output = { impacts.append($0) }
        browser.tabManager.close(batch)
        XCTAssertEqual(browser.tabManager.tabCloseEvents, 1)
        browser.tabManager.close(batch)
        XCTAssertEqual(impacts.map(\.style), [.medium])
        XCTAssertEqual(browser.tabManager.tabCloseEvents, 1)
        await browser.tabManager.noteLeaving().value

        XCTAssertEqual(browser.tabManager.tabs.map(\.url), [pages[0].url, pages[41].url])
        XCTAssertEqual(browser.tabManager.selectedTab?.id, survivor.id)
        XCTAssertNil(browser.tabManager.splitTab)
        XCTAssertEqual(browser.tabManager.currentGroup, group.id)
        let expected: [URL?] = pages[1...40].reversed().map(\.url) + older.prefix(60).map(\.url)
        XCTAssertEqual(browser.tabManager.recentlyClosed.map(\.url), expected)
        XCTAssertEqual(fixture.defaults.writeCount("browser.session.v1") - sessionWrites, 1)
        XCTAssertEqual(fixture.defaults.writeCount("browser.recentlyClosed.v1") - recentWrites, 1)
        XCTAssertEqual(try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1").map(\.selected),
                       [nil, true])

        let removed = try XCTUnwrap(browser.tabManager.recentlyClosed.last)
        browser.tabManager.removeClosed([removed.id])
        await browser.tabManager.noteLeaving().value
        let recent = await fixture.browser().tabManager.recentlyClosed.map(\.url)
        XCTAssertEqual(recent, Array(expected.dropLast()))
        browser.tabManager.clearClosed()
        browser.tabManager.undoClose()
        browser.tabManager.reopen(removed)
        await browser.tabManager.noteLeaving().value
        let restored = await fixture.browser()
        XCTAssertEqual(restored.tabManager.tabs.map(\.url), [pages[0].url, pages[41].url])
        XCTAssertTrue(restored.tabManager.recentlyClosed.isEmpty)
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
        defer { browser.tabManager.noteLeaving() }
        await browser.privacy.prepareContentRules()
        let front = try XCTUnwrap(browser.tabManager.selectedTab)
        let background = try XCTUnwrap(browser.tabManager.tabs.first { $0.url == backgroundURL })
        let companion = try XCTUnwrap(browser.tabManager.tabs.first { $0.url == splitURL })

        await completedNavigation(of: front) { _ = front.displayWebView() }
        XCTAssertEqual(local.count("/front"), 1)
        XCTAssertNil(background.loadedWebView)
        XCTAssertNil(companion.loadedWebView)
        XCTAssertEqual(local.count("/background"), 0)
        XCTAssertEqual(local.count("/split"), 0)
        XCTAssertEqual(browser.profile.history, seeded)

        browser.tabManager.openInSplitView(companion)
        await completedNavigation(of: companion) { _ = companion.displayWebView() }
        XCTAssertEqual(local.count("/split"), 1)
        browser.tabManager.select(background)
        await completedNavigation(of: background) { _ = background.displayWebView() }
        XCTAssertEqual(local.count("/background"), 1)
        XCTAssertEqual(browser.profile.history, seeded)

        await completedNavigation(of: background) { background.load(backgroundURL) }
        XCTAssertEqual(local.count("/background"), 2)
        XCTAssertEqual(browser.profile.history.first?.visitCount, 4)
        XCTAssertEqual(browser.profile.history.first?.url, backgroundURL)
        XCTAssertEqual(browser.profile.history.last, seeded.last)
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
        XCTAssertEqual(browser.tabManager.tabs.map(\.url), pages.map(\.url))
        XCTAssertEqual(browser.tabManager.tabs.map(\.title), pages.map(\.title))
        XCTAssertEqual(browser.tabManager.tabs.map(\.group), pages.map(\.group))
        XCTAssertEqual(browser.tabManager.selectedTab?.url, pages.last?.url)

        let regular = browser.tabManager.tabs[1]
        browser.tabManager.select(regular)
        await browser.profile.snapshots.finish()
        let before = try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1")
        let privateTab = browser.tabManager.newTab(isPrivate: true, url: URL(string: "about:blank#private"))
        XCTAssertTrue(privateTab.isPrivate && browser.tabManager.selectedTab === privateTab)
        await browser.tabManager.noteLeaving().value
        let saved = try fixture.read([BrowserFixture.Tab].self, key: "browser.session.v1")
        XCTAssertEqual(saved, before)
        let restoredTitle = await fixture.browser().tabManager.selectedTab?.title
        XCTAssertEqual(restoredTitle, regular.title)
    }

    func testTurningExclusionOffDuringRestoreStillPurgesEarlierVisits() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let listed = try XCTUnwrap(URL(string: "https://www.pornhub.com/old"))
        let later = try XCTUnwrap(URL(string: "https://www.pornhub.com/new"))
        let safe = try XCTUnwrap(URL(string: "https://example.org/"))
        let key = BrowserStore.Keys.history
        try fixture.write([listed, safe].map { HistoryEntry(title: "Saved", url: $0) }, key: key)
        var preferences = BrowserPreferences()
        for name in ["earlier", "again"] {
            preferences.bangs.save(try .custom(key: name, name: name, template: listed.absoluteString + "?q={query}"))
        }
        try fixture.write(preferences, key: BrowserStore.Keys.preferences)
        try fixture.write(["earlier", "again"].map { BrowserStore.PastSearch($0, isBang: true) }, key: BrowserStore.Keys.searches)
        let browser = fixture.launch()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        // Both changes happen before either the library or the domain list can publish.
        browser.privacy.setExcludeAdultSites(true)
        browser.privacy.setExcludeAdultSites(false)
        browser.library.rememberSearch("again", in: tab, isBang: true)
        browser.library.recordNavigation(tab: tab, url: later, title: "After", countsAsVisit: true)
        await browser.tabManager.finishRestoration()
        await browser.profile.snapshots.finish()
        XCTAssertEqual(browser.profile.history.map(\.url), [later, safe])
        XCTAssertEqual(try fixture.read([HistoryEntry].self, key: key).map(\.url), [later, safe])
        XCTAssertEqual(browser.library.suggestedActivity(in: tab).bangs, ["again"])
        XCTAssertEqual(try fixture.read([BrowserStore.PastSearch].self, key: BrowserStore.Keys.searches).compactMap(\.bang), ["again"])
        XCTAssertFalse(browser.privacy.excludeAdultSites)
        XCTAssertNil(AdultSiteList.bundled.current)
    }

    func testAdultSitePurgeOutlivesTheWindowThatEnabledIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let listed = try XCTUnwrap(URL(string: "https://www.pornhub.com/saved"))
        let safe = try XCTUnwrap(URL(string: "https://example.org/"))
        try fixture.write([listed, safe].map { HistoryEntry(title: "Saved", url: $0) }, key: BrowserStore.Keys.history)
        let browser = await fixture.browser()
        let manager = browser.tabManager
        manager.close(manager.newTab(url: listed))
        XCTAssertEqual(manager.recentlyClosed.map(\.url), [listed])

        var other: BrowserStore? = fixture.launch(sceneID: "other", sharing: browser)
        await other?.tabManager.finishRestoration()
        defer { browser.privacy.setExcludeAdultSites(false) }
        // Discard before the list can publish on the main actor.
        weak var initiatingWindow = other
        autoreleasepool {
            other?.privacy.setExcludeAdultSites(true)
            browser.profile.discard(sceneID: "other")
            other = nil
        }
        XCTAssertNil(initiatingWindow)
        XCTAssertNil(AdultSiteList.bundled.current)
        XCTAssertEqual(browser.profile.history.map(\.url), [listed, safe])
        await manager.finishRestoration()
        XCTAssertEqual(browser.profile.history.map(\.url), [safe])
        XCTAssertTrue(manager.recentlyClosed.isEmpty)
    }

    func testAutomaticAdultSiteExclusionIsOptInAndUsesUnrecordedChokepoint() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let start = try XCTUnwrap(browser.tabManager.selectedTab)
        let adult = try XCTUnwrap(URL(string: "https://www.pornhub.com/watch"))
        let adultTLD = try XCTUnwrap(URL(string: "https://videos.example.xxx/clip"))
        let safe = try XCTUnwrap(URL(string: "https://sussex.ac.uk/research"))

        // Opt-in: off by default so adult sites are recorded normally until enabled.
        XCTAssertFalse(fixture.defaults.bool(forKey: "xenon.privacy.excludeAdultSites"))
        XCTAssertNil(AdultSiteList.bundled.current, "A disabled launch allocated the domain set")
        XCTAssertFalse(browser.privacy.isUnrecorded(adult))
        XCTAssertFalse(browser.privacy.isUnrecorded(adultTLD))
        start.host?.recordNavigation(of: start, to: adult, title: "Adult", countsAsVisit: true)
        XCTAssertEqual(browser.profile.history.map(\.url), [adult])

        // Enabling the opt-in treats matching domains and adult TLDs as unrecorded without false positives.
        browser.privacy.setExcludeAdultSites(true)
        await browser.tabManager.finishRestoration()
        XCTAssertNotNil(AdultSiteList.bundled.current)
        XCTAssertTrue(fixture.defaults.bool(forKey: "xenon.privacy.excludeAdultSites"))
        XCTAssertFalse(browser.profile.history.contains { $0.url == adult },
                       "Enabling adult-site exclusion must purge existing matching history")
        XCTAssertTrue(browser.privacy.isUnrecorded(adult))
        XCTAssertTrue(browser.privacy.isUnrecorded(adultTLD))
        XCTAssertFalse(browser.privacy.isUnrecorded(safe))

        let page = browser.tabManager.newTab(url: adultTLD)
        page.host?.recordNavigation(of: page, to: adultTLD, title: "Clip", countsAsVisit: true)
        start.host?.recordNavigation(of: start, to: safe, title: "Sussex", countsAsVisit: true)
        XCTAssertFalse(browser.profile.history.contains { $0.url == adultTLD })
        XCTAssertTrue(browser.profile.history.contains { $0.url == safe })

        browser.library.toggleBookmark("Clip", adultTLD)
        let ranked = await browser.library.suggestions(for: "videos.example.xxx", in: start).value
        XCTAssertTrue(ranked.pages(besides: []).isEmpty)
        XCTAssertTrue(ranked.sites.isEmpty)
        let suggested = await browser.library.suggestedTabs(in: start)
        XCTAssertTrue(suggested.isEmpty)

        browser.tabManager.close(page)
        XCTAssertFalse(browser.tabManager.recentlyClosed.contains { $0.url == adultTLD })

        // Enabling adult-site exclusion also invalidates History Undo across windows even when History is already empty.
        let other = fixture.launch(sceneID: "other", sharing: browser)
        await other.tabManager.finishRestoration()
        browser.privacy.setExcludeAdultSites(false)
        XCTAssertNil(AdultSiteList.bundled.current, "The last disabled profile retained the domain set")
        browser.library.clearHistory()
        start.host?.recordNavigation(of: start, to: adult, title: "Adult", countsAsVisit: true)
        let entry = try XCTUnwrap(browser.profile.history.first)
        browser.library.clearHistory(in: Date.distantPast..<Date.distantFuture, only: entry.id)
        XCTAssertTrue(browser.profile.history.isEmpty)
        let undo = try XCTUnwrap(browser.library.notice)
        other.privacy.setExcludeAdultSites(true)
        XCTAssertNil(browser.library.notice, "Enabling exclusion must invalidate pending History Undo even when History is empty")
        undo.perform(browser.library)
        XCTAssertTrue(browser.profile.history.isEmpty, "Invalidated History Undo must not restore an excluded adult site")
        other.privacy.setExcludeAdultSites(false)
        await other.tabManager.noteLeaving().value
    }

    func testDecoupledPrivateSearchOpensUnlockedWhileExistingPrivateTabsStayLocked() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser { _ in false }
        await browser.privacy.setPrivateLock(true)
        let existing = browser.tabManager.newTab(isPrivate: true, url: URL(string: "https://secret.example/"))
        browser.noteBackgrounding()
        browser.returnToForeground()

        XCTAssertTrue(browser.privacy.privateIsLocked)
        XCTAssertTrue(browser.privacy.isLocked(existing))
        XCTAssertTrue(browser.tabManager.listedTabs(private: true).isEmpty)

        // Starting a fresh private search from Tab Overview / quick action / widget opens unlocked.
        let fresh = browser.tabManager.newTab(isPrivate: true)
        XCTAssertFalse(browser.privacy.isLocked(fresh))
        XCTAssertTrue(browser.privacy.isLocked(existing))
        XCTAssertTrue(browser.privacy.privateIsLocked)
        XCTAssertTrue(browser.tabManager.listedTabs(private: true).isEmpty)
        let suggested = await browser.library.suggestedTabs(in: fresh)
        XCTAssertTrue(suggested.isEmpty)

        browser.open(URL(string: "xenon://private")!)
        let fromShortcut = try XCTUnwrap(browser.tabManager.selectedTab)
        XCTAssertTrue(fromShortcut.isPrivate)
        XCTAssertFalse(browser.privacy.isLocked(fromShortcut))
        XCTAssertTrue(browser.privacy.isLocked(existing))

        // Backgrounding locks the newly created private tabs as well.
        browser.noteBackgrounding()
        XCTAssertTrue(browser.privacy.isLocked(fresh))
        XCTAssertTrue(browser.privacy.isLocked(fromShortcut))
    }

    func testAlwaysOpenPrivateTabsRoutesLinksWidgetsAndSavedPagesToPrivateTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let external = try XCTUnwrap(URL(string: "https://external.example/article"))
        let saved = Bookmark(title: "Saved", url: try XCTUnwrap(URL(string: "https://saved.example/guide")))
        browser.library.toggleBookmark(saved.title, saved.url)
        let bookmark = try XCTUnwrap(browser.profile.bookmarks.first)

        // Default off: incoming links open in regular tabs.
        XCTAssertFalse(fixture.defaults.bool(forKey: "xenon.private.alwaysOpen"))
        browser.open(external)
        XCTAssertEqual(browser.tabManager.selectedTab?.url, external)
        XCTAssertFalse(try XCTUnwrap(browser.tabManager.selectedTab).isPrivate)

        // Enabled: external links, widget search, and widget bookmark links open in private tabs.
        browser.privacy.setAlwaysOpenPrivateTabs(true)
        let restored = fixture.launch()
        XCTAssertTrue(restored.privacy.alwaysOpenPrivateTabs)
        XCTAssertTrue(restored.privacy.showsFavoritesInPrivate)
        let nextExternal = try XCTUnwrap(URL(string: "https://second.example/page"))
        browser.open(nextExternal)
        XCTAssertEqual(browser.tabManager.selectedTab?.url, nextExternal)
        XCTAssertTrue(try XCTUnwrap(browser.tabManager.selectedTab).isPrivate)

        browser.open(URL(string: "xenon://search")!)
        XCTAssertTrue(try XCTUnwrap(browser.tabManager.selectedTab).isPrivate)
        XCTAssertTrue(try XCTUnwrap(browser.tabManager.selectedTab).wantsAddressFocus)

        browser.open(URL(string: "xenon://bookmark/\(bookmark.id)")!)
        XCTAssertEqual(browser.tabManager.selectedTab?.url, bookmark.url)
        XCTAssertTrue(try XCTUnwrap(browser.tabManager.selectedTab).isPrivate)

        // Opening a bookmark from a regular tab routes through the same chokepoint into a private tab.
        let regular = browser.tabManager.newTab(isPrivate: false)
        let secondBookmark = try XCTUnwrap(URL(string: "https://bookmark-open.example/"))
        browser.openLink(secondBookmark, in: regular, prefersBundled: true)
        XCTAssertEqual(browser.tabManager.selectedTab?.url, secondBookmark)
        XCTAssertTrue(try XCTUnwrap(browser.tabManager.selectedTab).isPrivate)

        browser.privacy.setAlwaysOpenPrivateTabs(false)
        XCTAssertFalse(restored.privacy.alwaysOpenPrivateTabs)
    }

    func testShowFavoritesInPrivateSearchControlsPrivateSuggestions() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        browser.library.keepShortcut(QuickLink(title: "PrivateFav", address: "https://favonly.example/"))
        let regular = try XCTUnwrap(browser.tabManager.selectedTab)
        let priv = browser.tabManager.newTab(isPrivate: true)

        // Default on: matches existing behavior.
        XCTAssertTrue(browser.privacy.showsFavorites(in: priv))
        XCTAssertTrue(browser.privacy.showsFavorites(in: regular))
        let defaultPrivate = await browser.library.suggestions(for: "favonly", in: priv).value
        XCTAssertTrue(defaultPrivate.sites.contains { $0.host == "favonly.example" })

        // Turned off: private suggestions omit favorites while regular tabs keep them.
        browser.privacy.setShowsFavoritesInPrivate(false)
        XCTAssertFalse(browser.privacy.showsFavorites(in: priv))
        XCTAssertTrue(browser.privacy.showsFavorites(in: regular))
        let hiddenPrivate = await browser.library.suggestions(for: "favonly", in: priv).value
        XCTAssertFalse(hiddenPrivate.sites.contains { $0.host == "favonly.example" })
        let stillRegular = await browser.library.suggestions(for: "favonly", in: regular).value
        XCTAssertTrue(stillRegular.sites.contains { $0.host == "favonly.example" })

        let restored = fixture.launch()
        XCTAssertFalse(restored.privacy.showsFavoritesInPrivate)
        XCTAssertFalse(restored.privacy.alwaysOpenPrivateTabs)
        browser.privacy.setShowsFavoritesInPrivate(true)
        XCTAssertTrue(restored.privacy.showsFavoritesInPrivate)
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
            await second.tabManager.finishRestoration()
            XCTAssertFalse(first.privacy.historyLocked)
            XCTAssertFalse(second.privacy.historyLocked)
            let tab = try XCTUnwrap(first.tabManager.selectedTab)
            tab.host?.recordNavigation(of: tab, to: visited, title: "Private Diary", countsAsVisit: true)
            first.search("locked secret query", in: tab)
            try await assertOffersHistory(true, in: first)
            await first.privacy.setHistoryLock(true)
            XCTAssertEqual(prompts, 0)
        }

        func relock() {
            first.noteBackgrounding()
            first.returnToForeground()
            XCTAssertTrue(first.privacy.historyLocked)
        }

        /// Whether the address in `browser` suggests the visit and the search.
        func assertOffersHistory(_ offered: Bool, in browser: BrowserStore, file: StaticString = #filePath,
                                 line: UInt = #line) async throws {
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            let activity = browser.library.suggestedActivity(in: tab)
            let pages = await browser.library.suggestions(for: "locked-history", in: tab).value.pages(besides: [])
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
        XCTAssertFalse(history.first.privacy.historyLocked, "The window that turns the lock on stays open until it is backgrounded")
        XCTAssertTrue(history.second.privacy.historyLocked)
        try await history.assertOffersHistory(false, in: history.second)
    }

    func testHistoryRelocksOnBackgroundAndLeavesTheAddressSuggestions() async throws {
        let history = try await LockedHistory()
        defer { history.fixture.remove() }
        let tab = try XCTUnwrap(history.first.tabManager.selectedTab)
        func favoriteHosts() async -> [String] {
            await history.first.library.favoriteOffers(in: tab).flatMap(\.pages).compactMap { $0.url.host }
        }
        let unlocked = await favoriteHosts()
        XCTAssertTrue(unlocked.contains("locked-history.example"))
        history.relock()
        try await history.assertOffersHistory(false, in: history.first)
        let locked = await favoriteHosts()
        XCTAssertFalse(locked.contains("locked-history.example"))
    }

    func testLockedHistoryRejectsAFailedOrStaleApproval() async throws {
        let history = try await LockedHistory(approvals: [false, true])
        defer { history.fixture.remove() }
        history.relock()
        await history.first.privacy.unlockHistory()
        XCTAssertEqual(history.prompts, 1)
        XCTAssertTrue(history.first.privacy.historyLocked)

        // A late approval from before backgrounding cannot unlock History.
        history.duringPrompt = { [weak history] in history?.first.noteBackgrounding() }
        await history.first.privacy.unlockHistory()
        history.first.returnToForeground()
        XCTAssertEqual(history.prompts, 2)
        XCTAssertTrue(history.first.privacy.historyLocked)
    }

    func testApprovalUnlocksHistoryOnlyInItsOwnWindow() async throws {
        let history = try await LockedHistory(approvals: [true])
        defer { history.fixture.remove() }
        history.relock()
        await history.first.privacy.unlockHistory()
        XCTAssertEqual(history.prompts, 1)
        XCTAssertFalse(history.first.privacy.historyLocked)
        XCTAssertTrue(history.second.privacy.historyLocked)
        try await history.assertOffersHistory(true, in: history.first)
    }

    func testTurningOffHistoryLockNeedsTheOwner() async throws {
        let history = try await LockedHistory(approvals: [false, true])
        defer { history.fixture.remove() }
        await history.first.privacy.setHistoryLock(false)
        XCTAssertEqual(history.prompts, 1)
        XCTAssertTrue(history.fixture.defaults.bool(forKey: PrivacyController.historyLockKey))
        history.relock()

        await history.first.privacy.setHistoryLock(false)
        XCTAssertEqual(history.prompts, 2)
        XCTAssertFalse(history.fixture.defaults.bool(forKey: PrivacyController.historyLockKey))
        history.first.noteBackgrounding()
        XCTAssertFalse(history.first.privacy.historyLocked)
        XCTAssertFalse(history.second.privacy.historyLocked)
    }

    func testUnrelatedDefaultsWriteSkipsAllLoadedTabs() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("Off", forKey: BrowserTab.darkPagesKey)
        let first = await fixture.browser()
        let second = fixture.launch(sceneID: "second", sharing: first)
        await second.tabManager.finishRestoration()
        let tabs = [first, second].flatMap { window in
            (0..<10).map { _ in window.tabManager.newTab(select: false) }
        }
        for tab in tabs { _ = tab.displayWebView() }
        defer { for tab in tabs { tab.discardUnusedWebView() } }
        try await rendered("All 20 tabs installed their initial scripts") { tabs.allSatisfy(\.pageScriptsReady) }

        // A preference refresh asks the window for the page's Dark Pages override, even on a blank page.
        let hosts = tabs.map(\.standIn)
        func reads() -> Int { hosts.reduce(0) { $0 + $1.siteSettingsReads } }
        let before = reads()
        fixture.defaults.set("saved", forKey: "unrelated")
        // The defaults observers deliver to the main queue. Cross their delivery before sampling.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        XCTAssertEqual(reads() - before, 0)
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        try await rendered("Dark Pages reached both windows") { tabs.allSatisfy(\.lastDarkPreference) }
        XCTAssertTrue(hosts.allSatisfy { $0.siteSettingsReads > 0 })
    }

    func testOpenSitePanelTracksDarkPageDefaultsFromAnotherWindow() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set("On", forKey: BrowserTab.darkPagesKey)
        let browser = await fixture.browser()
        let tab = browser.tabManager.newTab(isPrivate: true)
        tab.url = URL(string: "https://article.example/")
        let profiles = BrowserProfiles(original: browser.profile, support: fixture.directory)
        let stop = try publishAccessibility()
        defer { stop() }
        let panel = SiteSettingsPanel(tab: tab).environmentObject(profiles)
        let window = try showingInFront(panel, of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }
        window.overrideUserInterfaceStyle = .dark
        func expectValue(_ value: String) async throws {
            try await rendered("Dark Page shows \(value)", timeout: 10) {
                self.accessible("Dark Page", in: window)?.accessibilityValue == value
                    || self.accessible(value, in: window) != nil
            }
        }
        try await expectValue("Default (Always On)")
        fixture.defaults.set("Match System", forKey: BrowserTab.darkPagesKey)
        try await expectValue("Default (Match Appearance)")
        fixture.defaults.set("On", forKey: BrowserTab.privateDarkPagesKey)
        try await expectValue("Default (Always On)")
    }

    func testEachNoticeIsReadOutOnceWithItsAction() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(false, forKey: NoticeKind.reader.key)
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let spoken = Spoken(browser)
        let notices = BrowserNotices(tab: tab, downloads: browser.profile.downloads, openSettings: { _ in })
        var window = try showingInFront(notices, of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }

        let url = try XCTUnwrap(URL(string: "https://example.test/secret"))
        await spoken.next { browser.tabManager.close(browser.tabManager.newTab(select: false, url: url)) }
        await spoken.next { browser.library.toggleBookmark("Secret", url) }
        let bookmarkAction = try XCTUnwrap(browser.library.notice).action
        // Turned off in Settings, so the notice after it is the next one read out.
        tab.reader.readerUnavailable = true
        window.layoutIfNeeded()
        tab.reader.readerUnavailable = false
        await spoken.next { browser.tabManager.close([browser.tabManager.newTab(select: false).id, browser.tabManager.newTab(select: false).id]) }
        XCTAssertEqual(spoken.texts, ["Tab closed. Undo button", "Bookmark saved. \(bookmarkAction) button",
                                      "2 tabs closed. Undo button"])

        // The notices come back whenever a sheet or the address field leaves.
        window.isHidden = true
        window.rootViewController = nil
        window = try showingInFront(notices, of: browser, fixture)
        await spoken.next { browser.library.toggleReadingList("Secret", url) }
        XCTAssertEqual(spoken.texts.count, 4, "A notice shown again was read out again")
        await spoken.next { tab.darkPageNotice = UUID() }
        XCTAssertTrue(spoken.texts.last?.hasSuffix("Dismiss Dark Page explanation button") == true,
                      "VoiceOver must hear how to dismiss the explanation")
    }

    func testALinkNoAppOpensIsReadOutEachTimeItFails() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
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
        await browser.tabManager.finishRestoration()
        let spoken = Spoken(browser)
        browser.profile.announcer.waitsForAnswer = true
        let window = try showingInFront(BrowserNotices(tab: try XCTUnwrap(browser.tabManager.selectedTab), downloads: browser.profile.downloads, openSettings: { _ in }),
                                        of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }
        await spoken.next { browser.tabManager.close(browser.tabManager.newTab(select: false)) }
        // A notice without a button leaves on time, so its timer shows that Undo Close would have had one by now.
        let reader = try XCTUnwrap(browser.tabManager.selectedTab)
        fixture.defaults.set(8, forKey: NoticeKind.reader.durationKey)
        let readerTimer = clock.expectSleep("The Reader notice started its timer")
        reader.reader.readerUnavailable = true
        await fulfillment(of: [readerTimer], timeout: 10)
        XCTAssertEqual(clock.deadlines, [.seconds(8)], "Undo Close started its timer while VoiceOver runs")
        XCTAssertFalse(browser.tabManager.undoTabs.isEmpty)

        // Without VoiceOver it leaves after the usual five seconds.
        let undoTimer = clock.expectSleep("Undo Close started its timer")
        browser.profile.announcer.waitsForAnswer = false
        await fulfillment(of: [undoTimer], timeout: 10)
        XCTAssertEqual(clock.deadlines.last, .seconds(5))
        let left = expectation(description: "Undo Close left")
        let observer = onNextChange(of: browser.tabManager.undoTabs) { left.fulfill() }
        defer { observer.cancel() }
        clock.advance()
        await fulfillment(of: [left], timeout: 10)
    }

    func testALockedPrivateTabReadsOutNothingUntilItOpens() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        let browser = await fixture.browser(authenticateOwner: { _ in true })
        await browser.privacy.setPrivateLock(true)
        let tab = browser.tabManager.newTab(isPrivate: true)
        browser.noteBackgrounding()
        browser.returnToForeground()
        XCTAssertTrue(browser.privacy.isLocked(tab))
        let spoken = Spoken(browser)
        spoken.isLocked = { browser.privacy.isLocked(tab) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = try showingInFront(BrowserRootView(windowScene: scene), of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }
        tab.reader.readerUnavailable = true
        window.layoutIfNeeded()
        await spoken.next { Task { await browser.privacy.unlockPrivate() } }
        XCTAssertEqual(spoken.texts, ["Reader isn’t available for this page."])
        XCTAssertEqual(spoken.whileLocked, 0, "A locked private tab was read out")
    }
}

extension BrowserSessionTestCase {
    func panelScroller(in view: UIView) -> UIScrollView? {
        for child in view.subviews {
            if let scroll = child as? UIScrollView, scroll.contentSize.height > scroll.bounds.height { return scroll }
            if let scroll = panelScroller(in: child) { return scroll }
        }
        return nil
    }

    func visibleMenu(in view: UIView) -> (UIContextMenuInteraction, UIMenu)? {
        for case let interaction as UIContextMenuInteraction in view.interactions {
            var presented: UIMenu?
            interaction.updateVisibleMenu { presented = $0; return $0 }
            if let presented { return (interaction, presented) }
        }
        for child in view.subviews {
            if let menu = visibleMenu(in: child) { return menu }
        }
        return nil
    }

    /// Read the menu UIKit actually presented. Its collection cells don't implement
    /// accessibilityActivate, but each enabled UIAction retains the app's handler.
    func menu(_ title: String, in window: UIWindow, submenu: String? = nil,
              matching matches: @escaping (NSObject) -> Bool = { _ in true },
              file: StaticString = #filePath, line: UInt = #line) async throws -> [UIAction] {
        func items(_ menu: UIMenu) -> [UIMenuElement] {
            menu.children.flatMap { child -> [UIMenuElement] in
                if let group = child as? UIMenu, group.options.contains(.displayInline) { return items(group) }
                return [child]
            }
        }
        // SwiftUI can expose the menu label before installing its interaction.
        // Once the system accepts activation, wait only for the resulting presentation.
        var activated = false
        var presentation: (UIContextMenuInteraction, UIMenu)?
        try await rendered("Open \(title)") {
            if !activated {
                if let element = self.accessible(title, in: window, matching: matches) {
                    activated = element.accessibilityActivate()
                } else if let picker = HostedAccessibility.picker(title, in: window, matching: matches) {
                    activated = HostedAccessibility.activate(picker)
                }
            }
            presentation = self.visibleMenu(in: window)
            return presentation != nil
        }
        let (interaction, visible) = try XCTUnwrap(presentation, title, file: file, line: line)
        interaction.dismissMenu()
        try await rendered("Close \(title)") { self.visibleMenu(in: window) == nil }
        var entries = items(visible)
        if let submenu {
            let group = try XCTUnwrap(entries.first { $0.title == submenu } as? UIMenu, submenu, file: file, line: line)
            entries = items(group)
        }
        return entries.compactMap { $0 as? UIAction }.filter { !$0.attributes.contains(.hidden) }
    }

    func choose(_ item: String, from actions: [UIAction], file: StaticString = #filePath, line: UInt = #line) throws {
        let action = try XCTUnwrap(actions.first { $0.title == item && !$0.attributes.contains(.disabled) },
                                   "Missing \(item) in \(actions.map(\.title))", file: file, line: line)
        UIControl().sendAction(action)
    }
}

extension BrowserSessionTests {
    private func withListeningToolbar(_ buttons: String = "tabs,handle,share", more: String = "", privateTab: Bool = false,
                                      contextual: Bool = true, hidden: String = "",
                                      check: (UIWindow) async throws -> Void) async throws {
        try await withBrowserWindow(buttons: buttons, privateTab: privateTab, articlePath: "/reader-auto", prepare: { fixture in
            fixture.defaults.set(more, forKey: ToolbarButton.overflowKey)
            fixture.defaults.set(contextual, forKey: ToolbarOptions.contextualKey)
            fixture.defaults.set(hidden, forKey: ContextualButton.hiddenKey)
            fixture.defaults.set(true, forKey: "xenon.listen.voiceTipConsidered")
        }) { _, window in
            defer { SpokenArticle.shared.stop() }
            try await check(window)
        }
    }

    func testToolbarListenGivesItsPlaceToPauseUntilStopped() async throws {
        try await withListeningToolbar("tabs,handle,listen,share") { window in
            let listen = try await self.control("Listen to Page", in: window)
            let place = listen.accessibilityFrame
            XCTAssertFalse(place.isEmpty)
            try await self.activate("Listen to Page", in: window)
            try await self.control("Pause Listening", in: window)
            XCTAssertNil(self.accessible("Listen to Page", in: window))
            try await self.activate("Stop Listening", in: window)
            try await self.control("Listen to Page", in: window, matching: { button in
                let frame = button.accessibilityFrame
                return abs(frame.minX - place.minX) <= 1 && abs(frame.minY - place.minY) <= 1
                    && abs(frame.width - place.width) <= 1 && abs(frame.height - place.height) <= 1
            })
            XCTAssertNil(self.accessible("Pause Listening", in: window))
        }
    }

    func testListenKeptInMorePausesWhenThePauseButtonIsOff() async throws {
        try await withListeningToolbar(more: "listen", hidden: "pauseResume") { window in
            let more = "More Toolbar Buttons"
            try self.choose("Listen to Page", from: await self.menu(more, in: window))
            try await self.control("Stop Listening", in: window)
            try self.choose("Pause Listening", from: await self.menu(more, in: window))
            try self.choose("Resume Listening", from: await self.menu(more, in: window))
            let resumed = try await self.menu(more, in: window)
            XCTAssertTrue(resumed.contains { $0.title == "Pause Listening" })
        }
    }

    func testDisablingContextualButtonsLeavesListeningInThePageMenu() async throws {
        try await withListeningToolbar(more: "settings", contextual: false) { window in
            try self.choose("Listen to Page", from: await self.menu("Xenon menu", in: window, submenu: "More Page Tools"))
            try await self.rendered("Start listening") { SpokenArticle.shared.tabID != nil }
            let tools = try await self.menu("Xenon menu", in: window, submenu: "More Page Tools")
            XCTAssertTrue(tools.contains { $0.title == "Stop Listening" })
            try self.choose("Pause Listening", from: tools)
            try await self.control("More Toolbar Buttons", in: window, matching: { _ in SpokenArticle.shared.paused })
            XCTAssertNil(self.accessible("Resume Listening", in: window))
            let more = try await self.menu("More Toolbar Buttons", in: window)
            XCTAssertTrue(more.contains { $0.title == "Settings" })
            XCTAssertFalse(more.contains { $0.title == "Stop Listening" })
        }
    }

    func testListeningMakesRoomOnTheSideToolbar() async throws {
        try await withListeningToolbar("tabs,handle,share,reload,bookmarks,newTab,find,newPrivateTab,history", privateTab: true) { window in
            try await self.control("History", in: window)
            try self.choose("Listen to Page", from: await self.menu("Xenon menu", in: window, submenu: "More Page Tools"))
            try await self.control("Pause Listening", in: window)
            XCTAssertNil(self.accessible("History", in: window))
            try await self.activate("Pause Listening", in: window)
            try await self.control("Resume Listening", in: window)
            try self.choose("History", from: await self.menu("More Toolbar Buttons", in: window))
            try await self.control("No history", in: window)
            try await self.activate("Close", in: window)
            try await self.activate("Resume Listening", in: window)
            try await self.control("Pause Listening", in: window)
            try await self.activate("Stop Listening", in: window)
            try await self.control("History", in: window)
            XCTAssertNil(self.accessible("More Toolbar Buttons", in: window))
        }
    }

    func testWebsiteReaderOpensArticlesOnTheNextVisit() async throws {
        try await withBrowserWindow(articlePath: "/") { browser, window in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            let page = try XCTUnwrap(tab.url).appendingPathComponent("reader-auto")
            try self.choose("Website Settings", from: await self.menu("Xenon menu", in: window, submenu: "More Page Tools"))
            try await self.activate("Use Reader Automatically", in: window)
            try await self.activate("Close", in: window)
            let next = browser.tabManager.newTab(url: page)
            let shown = self.expectation(description: "Reader opened the next article")
            let observer = next.reader.$isReader.first(where: { $0 }).sink { _ in shown.fulfill() }
            defer { observer.cancel() }
            guard await self.completedNavigation(of: next, action: { _ = next.displayWebView() }) else { return }
            await self.fulfillment(of: [shown], timeout: 15)
            let view = try XCTUnwrap(next.reader.webView)
            let body = try await view.evaluateJavaScript("document.body.innerText")
            XCTAssertTrue(try XCTUnwrap(body as? String).contains("3 min read"))
        }
    }

    func testTheStartPageShowsTheSectionsChosenForIt() async throws {
        try await withBrowserWindow(privateTab: true, prepare: { fixture in
            fixture.defaults.set("recentlyClosed", forKey: StartSection.key)
        }) { _, window in
            try await self.control("Customize start page", in: window)
            XCTAssertNil(self.accessible("Add favorite", in: window))
            try await self.activate("Customize start page", in: window)
            try await self.control("Start Page", in: window)
            try await self.control("Show Favorites", in: window)
            try await self.activate("Background", in: window)
            try await self.control("Background", in: window, matching: { $0.accessibilityTraits.contains(.header) })
        }
    }

    func testAnUpdateOffersWhatChangedOnTheStartPageUntilTheOfferIsClosed() async throws {
        try await withBrowserWindow(prepare: { fixture in
            fixture.defaults.set(true, forKey: BrowserStore.Keys.owesNotes)
        }) { browser, window in
            let title = "What’s New in Xenon"
            try await self.control(title, in: window, prefix: true)
            try await self.activate("Close What’s New", in: window)
            try await self.rendered("Dismiss What’s New") {
                self.accessible(title, in: window, prefix: true) == nil
            }
            XCTAssertFalse(browser.profile.updates.owesNotes)
        }
    }

    func testBookmarkConfirmationUndoesTheSaveInThePresentingTab() async throws {
        try await withBrowserWindow(privateTab: true, articlePath: "/", prepare: { fixture in
            fixture.defaults.set(-1, forKey: NoticeKind.bookmarkSaved.durationKey)
        }) { browser, window in
            let tab = try XCTUnwrap(browser.tabManager.selectedTab)
            let page = try XCTUnwrap(tab.url)
            try self.choose("Add Bookmark", from: await self.menu("Xenon menu", in: window))
            try await self.activate("Undo bookmark", in: window)
            let restored = try await self.menu("Xenon menu", in: window)
            XCTAssertTrue(restored.contains { $0.title == "Add Bookmark" })
            XCTAssertFalse(browser.library.isBookmarked(page))
        }
    }

    func testLockedHistoryHidesVisitsAndToolbarActions() async throws {
        try await withBrowserWindow(forMenus: true, prepare: { fixture in
            fixture.defaults.set(true, forKey: PrivacyController.historyLockKey)
            let visit = HistoryEntry(title: "Private Visit", url: try XCTUnwrap(URL(string: "https://a.test")))
            try fixture.write([visit], key: BrowserStore.Keys.history)
        }) { browser, window in
            try self.choose("History", from: await self.menu("Xenon menu", in: window, submenu: "Library"))
            try await self.control("History Is Locked", in: window)
            XCTAssertEqual(browser.profile.history.map(\.title), ["Private Visit"])
            XCTAssertNil(self.accessible("Private Visit,", in: window, prefix: true))
            XCTAssertNil(self.accessible("Clear history", in: window))
            XCTAssertNil(self.accessible("Filter", in: window))
        }
    }

    func testTheToolbarHandleIsNamedForWhatItDoes() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        fixture.defaults.set(true, forKey: "xenon.walkthrough.seen")
        fixture.defaults.set("handle,tabs", forKey: ToolbarButton.key)
        fixture.defaults.set(0.5, forKey: "xenon.pill.fraction")
        let browser = await fixture.browser()
        let tab = try XCTUnwrap(browser.tabManager.selectedTab)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let stopPublishing = try publishAccessibility()
        defer { stopPublishing() }
        let window = try showingInFront(BrowserRootView(windowScene: scene), of: browser, fixture)
        defer { window.isHidden = true; window.rootViewController = nil }
        try await rendered("Tabs button", timeout: 10) { self.accessible("Tabs", in: window) != nil }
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
