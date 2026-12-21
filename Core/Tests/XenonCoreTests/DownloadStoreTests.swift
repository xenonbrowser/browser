#if !SWIFT_PACKAGE && os(iOS)
import Foundation
import os
import PassKit
import WebKit
import XCTest
@testable import Xenon

@MainActor
final class DownloadStoreTests: XCTestCase {
    func testRemovingAnInactiveProfileCancelsItsRunningDownload() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let started = expectation(description: "Transfer reached the local origin")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let local = try LocalPageFixture { _ in
            started.fulfill()
            if release.wait(timeout: .now() + 15) != .success { XCTFail("Transfer was never released") }
            return ("application/octet-stream", Data("file".utf8))
        }
        let original = await fixture.browser()
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory)
        let id = profiles.create(name: "Download")
        let other = try XCTUnwrap(profiles.assign(id, to: "single"))
        await other.finishRestoration()
        let request = URLRequest(url: try local.url("/held"))
        let view = try XCTUnwrap(other.selectedTab?.displayWebView())
        let accepted = await other.downloads.begin(request, in: view)
        XCTAssertTrue(accepted)
        await fulfillment(of: [started], timeout: 10)
        let session = other.downloads.sessionID
        XCTAssertFalse(other.downloads.transfers.isEmpty)
        XCTAssertTrue(profiles.assign(nil, to: "single") === original)
        let removed = await profiles.delete(id, from: "single")
        XCTAssertNotEqual(removed, .refused)
        // This test still holds the profile's web view, so cleanup keeps owning the cancelled session.
        XCTAssertTrue(profiles.downloads(for: session) === other.downloads)
        XCTAssertTrue(other.downloads.transfers.isEmpty)
        XCTAssertTrue(original.downloads.files.isEmpty)
    }

    /// A process can stop after saving the removal marker and before disposing the profile's background session.
    func testInterruptedProfileRemovalOwnsItsSessionUntilRestartErasesIt() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let original = await fixture.browser()
        let profiles = BrowserProfiles(original: original.profile, support: fixture.directory)
        let removed = profiles.create(name: "Removed")
        let sibling = profiles.create(name: "Kept")
        let files = try [removed, sibling].map(fixture.profileFile)
        // Save the catalog exactly as removal does, then stop before the session is disposed.
        let key = "browser.profiles.v1"
        var catalog = try XCTUnwrap(JSONSerialization.jsonObject(
            with: XCTUnwrap(fixture.defaults.data(forKey: key))) as? [String: Any])
        catalog["ids"] = [sibling.uuidString]
        catalog["identities"] = (catalog["identities"] as? [[String: Any]])?.filter { $0["id"] as? String != removed.uuidString }
        catalog["removing"] = [removed.uuidString]
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: catalog), forKey: key)

        let restarted = BrowserProfiles(original: original.profile, support: fixture.directory) { _ in
            KagiSession(read: { nil }, write: { _ in })
        }
        let session = DownloadStore.identifier(for: removed)
        // The system can relaunch Xenon for the removed session's events before cleanup runs.
        let owner = try XCTUnwrap(restarted.downloads(for: session), "Cleanup must keep owning the removed profile's session")
        var completed = false
        owner.backgroundCompletion = { completed = true }
        let erased = await restarted.retryRemovals().value
        XCTAssertTrue(erased)
        XCTAssertTrue(completed, "Disposing the removed session must complete its background events")
        XCTAssertNil(restarted.cleanup)
        XCTAssertNil(restarted.downloads(for: session))
        XCTAssertNil(restarted.resolve(removed.uuidString))
        XCTAssertNil(restarted.assign(removed, to: "single"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[1].path))
        XCTAssertEqual(try fixture.removalMarkers(), [])
    }

    func testAnonymousDownloadPublishesOnceWithoutForwardingTheReferringPage() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let bytes = Data("complete file".utf8)
        let local = try LocalPageFixture { path in
            if path == "/notes.txt" { return ("application/octet-stream", bytes) }
            return ("text/html", Data("<a download href='/notes.txt'>Download</a>".utf8))
        }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let browser = await fixture.browser()
        await browser.prepareContentRules()
        let tab = try XCTUnwrap(browser.selectedTab)
        let view = tab.displayWebView()
        let page = try local.url("/article")
        await completedNavigation(of: tab) { tab.load(page) }
        try await observeDownload(downloads, in: tab, returningTo: page, from: local, path: "/notes.txt") {
            _ = try await view.evaluateJavaScript("document.querySelector('a').click()")
        }
        let file = try XCTUnwrap(downloads.completed)
        XCTAssertEqual(file.lastPathComponent, "notes.txt")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        await downloads.refresh()
        XCTAssertEqual(downloads.files, [file])
        XCTAssertEqual(local.count("/notes.txt"), 1)
        XCTAssertFalse(local.sentCookieOrReferrer("/notes.txt"), "An anonymous background request must omit page identity")
    }

    /// A pass's type has no file extension of its own in iOS, so a server that names it only by type must still
    /// leave a pass in Downloads, whether WebKit keeps a one-shot link or the system session takes a plain one.
    func testPassNamedOnlyByItsTypeIsSavedAsAPassOnBothDownloadPaths() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        // Over WebKit's 512-byte sniffing window, as a signed pass always is, so the type decides at once.
        let pass = Data(repeating: 0x50, count: 1024)
        let local = try LocalPageFixture { path in
            if path.hasPrefix("/boarding") { return ("application/vnd.apple.pkpass", pass) }
            return ("text/html", Data("<a download href='/boarding'>Pass</a>".utf8))
        }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let browser = await fixture.browser()
        await browser.prepareContentRules()
        let tab = try XCTUnwrap(browser.selectedTab)
        let view = tab.displayWebView()
        let page = try local.url("/trip")
        await completedNavigation(of: tab) { tab.load(page) }
        let oneShot = "/boarding?ticket=one-shot"
        try await observeDownload(downloads, in: tab, returningTo: page, from: local, path: oneShot) {
            tab.load(try local.url(oneShot))
        }
        XCTAssertEqual(downloads.completed?.lastPathComponent, "boarding.pkpass")
        downloads.completed = nil
        try await observeDownload(downloads, in: tab, returningTo: page, from: local, path: "/boarding") {
            _ = try await view.evaluateJavaScript("document.querySelector('a').click()")
        }
        XCTAssertEqual(downloads.completed?.lastPathComponent, "boarding 2.pkpass")
        XCTAssertEqual(local.count(oneShot), 1, "WebKit must not replay a one-shot address")
        XCTAssertFalse(local.sentCookieOrReferrer("/boarding"))
    }

    /// Only a pass Wallet accepts reaches Wallet's sheet, and only through it: a device without Wallet, an event, a
    /// contact and any other file open the system preview, and a broken or removed pass says why instead.
    func testOpeningADownloadHandsOnlyAValidPassToWalletsSheet() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        func saved(_ name: String, _ text: String) throws -> URL {
            let file = fixture.directory.appending(path: name)
            try Data(text.utf8).write(to: file)
            return file
        }
        let signed = Data("signed pass".utf8)
        let pass = try saved("boarding.pkpass", "signed pass")
        let broken = try saved("broken.pkpass", "unsigned pass")
        let removed = fixture.directory.appending(path: "removed.pkpass")
        let event = try saved("invite.ics", "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nSUMMARY:Fixture\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")
        let contact = try saved("card.vcf", "BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Fixture Person\r\nEND:VCARD\r\n")
        let notes = try saved("notes.txt", "notes")
        let checked = OSAllocatedUnfairLock(initialState: [Data]())
        // Stands in for PassKit's signature check, which runs off the main actor: it accepts only the signed bytes.
        let validate: @Sendable (Data) throws -> sending String = { data in
            XCTAssertFalse(Thread.isMainThread, "A pass's signature is checked off the main thread")
            checked.withLock { $0.append(data) }
            guard data == signed else { throw PKPassKitError(.invalidDataError) }
            return "Wallet sheet"
        }
        func opening(_ file: URL, canAddPasses: Bool = true) async -> String {
            switch await DownloadOpening.of(file, canAddPasses: canAddPasses, validate: validate) {
            case .preview(let shown): "preview " + shown.lastPathComponent
            case .wallet(let sheet): sheet
            case .failed(let reason): reason
            }
        }

        let walletOpened = await opening(pass)
        XCTAssertEqual(walletOpened, "Wallet sheet")
        let withoutWallet = await opening(pass, canAddPasses: false)
        XCTAssertEqual(withoutWallet, "preview boarding.pkpass")
        let rejected = await opening(broken)
        XCTAssertEqual(rejected, "This file isn’t a valid Wallet pass.")
        let gone = await opening(removed)
        XCTAssertEqual(gone, "The pass is no longer in Downloads.")
        for file in [event, contact, notes] {
            let shown = await opening(file)
            XCTAssertEqual(shown, "preview " + file.lastPathComponent)
        }
        XCTAssertEqual(checked.withLock { $0 }, [signed, Data("unsigned pass".utf8)],
                       "Only a pass on a device with Wallet is checked")
        XCTAssertEqual(AddableFile(file: event)?.action?.title, "Add to Calendar")
        XCTAssertEqual(AddableFile(file: contact)?.action?.title, "Add to Contacts")
        XCTAssertNil(AddableFile(file: notes))
        XCTAssertNil(AddableFile(file: URL(filePath: "trip.pkpasses"))?.action, "No public API opens a pass bundle")
    }

    /// A calendar or contact served under another name keeps its type, so it still offers to be added.
    func testEventAndContactServedUnderAnotherNameKeepTheirType() {
        XCTAssertEqual(AddableFile.name("invite", mimeType: "text/calendar"), "invite.ics")
        XCTAssertEqual(AddableFile.name("invite.txt", mimeType: "TEXT/CALENDAR"), "invite.txt.ics")
        XCTAssertEqual(AddableFile.name("card.vcard", mimeType: "text/x-vcard"), "card.vcard")
        XCTAssertEqual(AddableFile.name("trip", mimeType: "application/vnd.apple.pkpasses"), "trip.pkpasses")
        XCTAssertEqual(AddableFile.name("invite.ics", mimeType: "application/octet-stream"), "invite.ics")
    }

    func testFormsAndAuthenticatedDownloadsStayWithWebKit() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let downloads = DownloadStore(directory: fixture.directory.appending(path: "Downloads"))
        let view = WKWebView()
        var request = URLRequest(url: URL(string: "https://files.example/receipt.pdf")!)
        request.httpMethod = "POST"
        let form = await downloads.begin(request, in: view)
        XCTAssertFalse(form)
        request.httpMethod = "GET"
        request.setValue("session=fixture", forHTTPHeaderField: "Cookie")
        let session = await downloads.begin(request, in: view)
        XCTAssertFalse(session)
        XCTAssertTrue(downloads.transfers.isEmpty)
    }

    func testDownloadInventoryWaitsForTheLibraryAndDeletionKeepsTheSibling() async throws {
        let fixture = try BrowserFixture()
        defer { fixture.remove() }
        let directory = fixture.directory.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let older = directory.appending(path: "old.txt")
        let newer = directory.appending(path: "new.txt")
        for (file, instant) in [(older, 1_700_000_000.0), (newer, 1_700_000_001.0)] {
            try Data("download".utf8).write(to: file)
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: instant)], ofItemAtPath: file.path)
        }

        let downloads = DownloadStore(directory: directory)
        XCTAssertTrue(downloads.files.isEmpty)

        await downloads.refresh()
        XCTAssertEqual(downloads.files, [newer, older])
        await downloads.delete(newer)
        XCTAssertEqual(downloads.files, [older])
        XCTAssertFalse(FileManager.default.fileExists(atPath: newer.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: older.path))
    }

}
#endif
