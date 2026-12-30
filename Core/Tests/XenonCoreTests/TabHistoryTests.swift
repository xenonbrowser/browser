import Foundation
import Testing
@testable import XenonCore

struct TabHistoryTests {
    private let storage = TestStorage()
    private var files: TabHistoryFiles { TabHistoryFiles(supportDirectory: storage.directory) }

    private func history(_ pages: String..., state: Data = Data("state".utf8)) throws -> TabHistory {
        TabHistory(state: state, pages: try pages.map { try #require(URL(string: $0)) }, top: 120)
    }

    @Test func aSavedListReadsBackOutsideBackupsAndLocksWithTheDevice() throws {
        let tab = UUID()
        let saved = try history("https://news.example/story", "https://news.example/")
        files.save(saved, for: tab)
        #expect(files.load(tab) == saved)
        #expect(try files.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        if TestStorage.recordsProtection {
            #expect(try TestStorage.recordedProtection(files.file(for: tab)) == .completeUntilFirstUserAuthentication)
        }
        try Data("damaged".utf8).write(to: files.file(for: tab))
        #expect(files.load(tab) == nil)
    }

    @Test(arguments: [
        "https://app.example/callback?code=SECRET", "https://app.example/callback#access_token=SECRET",
        "https://app.example/callback?x=1&ID_TOKEN=SECRET", "https://kagi.com/search?token=SECRET&q=x",
        "https://app.example/callback?%63ode=SECRET", "https://kagi.com/search?%74oken=SECRET",
        "https://app.example/callback?%61%63%63%65%73%73%5F%74%6F%6B%65%6E=SECRET",
    ])
    func noFileHoldsASignInReplyOrAKagiToken(address: String) throws {
        let utf16 = try #require(address.data(using: .utf16LittleEndian))
        for unsafe in [
            try history("https://app.example/", address),
            // A referrer and a frame's address appear only in WebKit's own bytes.
            try history("https://app.example/", state: Data([9, 0, 0]) + utf16 + Data([0])),
            try history("https://app.example/", state: Data(address.utf8)),
        ] {
            let tab = UUID()
            files.save(try history("https://app.example/"), for: tab)
            files.save(unsafe, for: tab)
            #expect(!FileManager.default.fileExists(atPath: files.file(for: tab).path))
        }
    }

    @Test func ordinaryAddressesAreKept() throws {
        let tab = UUID()
        files.save(try history("https://shop.example/?token=basket&zipcode=1", state: Data("?encode=1&token=basket#code".utf8)), for: tab)
        #expect(files.load(tab) != nil)
    }

    @Test func aListThatIsTooLongOrMustStayInMemoryLeavesNoFile() throws {
        let tab = UUID()
        files.save(try history("https://a.example/", state: Data(count: TabHistory.maxSize)), for: tab)
        #expect(files.load(tab) != nil)
        files.save(try history("https://a.example/", state: Data(count: TabHistory.maxSize + 1)), for: tab)
        #expect(files.load(tab) == nil)
        var form = try history("https://a.example/")
        form.keep = .untilQuit
        files.save(form, for: tab)
        #expect(files.load(tab) == nil)
    }

    @Test func onlyTheMostRecentlyUsedTabsKeepAFile() throws {
        let tabs = (0...TabHistoryFiles.limit).map { _ in UUID() }
        for (age, tab) in tabs.dropLast().enumerated() {
            files.save(try history("https://a.example/"), for: tab)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1000 - age))],
                                                  ofItemAtPath: files.file(for: tab).path)
        }
        files.save(try history("https://a.example/"), for: tabs[TabHistoryFiles.limit])
        #expect(tabs.filter { files.load($0) == nil } == [tabs[TabHistoryFiles.limit - 1]])
    }

    @Test func aRuleRemovesTheListsItMatchesAndThoseItCannotRead() throws {
        let (kept, matched, damaged) = (UUID(), UUID(), UUID())
        files.save(try history("https://a.example/"), for: kept)
        files.save(try history("https://a.example/", "https://b.example/"), for: matched)
        files.save(try history("https://a.example/"), for: damaged)
        try Data("damaged".utf8).write(to: files.file(for: damaged))
        files.remove { $0.contains { $0.host == "b.example" } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.directory.path) == ["\(kept.uuidString).plist"])
        files.remove(where: nil)
        #expect(files.load(kept) == nil)
    }
}
