import UniformTypeIdentifiers
import SwiftUI
import XenonCore

struct ImportExportSettings: View {
    @Environment(BrowserStore.self) private var browser
    @State private var importing = false
    @State private var exporting = false
    @State private var document: BookmarksDocument?
    @State private var transfer: Task<Void, Never>?
    @State private var result: String?

    var body: some View {
        Form {
            Section {
                Button(SettingsPage.Control.importBookmarks) { importing = true }
                Button(SettingsPage.Control.exportBookmarks) {
                    transfer = Task {
                        defer { transfer = nil }
                        let snapshot = await browser.library.exportBookmarks()
                        guard !Task.isCancelled else { return }
                        document = BookmarksDocument(data: snapshot.data, count: snapshot.count)
                        exporting = true
                    }
                }.disabled(browser.profile.bookmarks.isEmpty && browser.profile.folders.isEmpty)
            } footer: {
                if let result { Text(result) }
            }
            .disabled(transfer != nil)
            if let transfer {
                BrowserControl(dismissing: "Cancel transfer", symbol: "xmark.circle") { transfer.cancel() }
            }
        }
        .onDisappear { transfer?.cancel() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.html]) { picked in
            transfer = Task {
                defer { transfer = nil }
                do {
                    let found = try await BookmarkFile.load(picked.get())
                    let added = try await browser.library.importBookmarks(found.pages, folders: found.folders)
                    result = BookmarkFile.importMessage(added: added, total: found.pages.count)
                } catch {
                    if !Task.isCancelled, (error as? CocoaError)?.code != .userCancelled {
                        result = "That file could not be read."
                    }
                }
            }
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: .html, defaultFilename: "Xenon Bookmarks") { saved in
            defer { document = nil }
            switch saved {
            case .success: result = BookmarkFile.exportMessage(count: document?.count ?? 0)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { result = "That file could not be saved." }
            }
        }
    }
}

private struct BookmarksDocument: FileDocument {
    static let readableContentTypes = [UTType.html]
    let data: Data
    let count: Int

    init(data: Data, count: Int) {
        self.data = data
        self.count = count
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        count = 0
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
