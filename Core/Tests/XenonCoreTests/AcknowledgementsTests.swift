import Foundation
import Testing
@testable import XenonCore

@Suite("Acknowledgements")
struct AcknowledgementsTests {
    @Test func everyShippedComponentIsCreditedWithItsLicence() throws {
        #if SWIFT_PACKAGE
        let list = URL(filePath: #filePath).appending(path: "../../../../XenonApp/Resources/Acknowledgements.json").standardized
        #else
        let list = try #require(Bundle.main.url(forResource: "Acknowledgements", withExtension: "json"))
        #endif
        var components = try JSONDecoder().decode([Acknowledgement].self, from: Data(contentsOf: list))
        #if XENON_FEATURE_SYNC
        let sync = list.deletingLastPathComponent().appending(path: "SyncAcknowledgements.json")
        components += try JSONDecoder().decode([Acknowledgement].self, from: Data(contentsOf: sync))
        #expect(components.contains { $0.id == "libsodium" && $0.licenseFile != nil })
        #endif
        let easyList = try #require(components.first { $0.id == "easylist" })
        #expect(easyList.copyright == "© The EasyList authors")
        #expect(easyList.url.absoluteString == "https://easylist.to/")
        let license = try #require(easyList.licenseFile)
        #if SWIFT_PACKAGE
        let resources = list.deletingLastPathComponent().appending(path: "../../node_modules/spdx-license-list/licenses")
        let paragraphs = LicenseFile.paragraphs(at: URL(filePath: license).lastPathComponent, in: resources)
        #else
        let paragraphs = LicenseFile.paragraphs(at: license, in: try #require(Bundle.main.resourceURL))
        #endif
        #expect(paragraphs.contains("GNU GENERAL PUBLIC LICENSE Version 3, 29 June 2007"))
        #expect(Set(components.map(\.id)).count == components.count)
        for component in components {
            #expect(!component.name.isEmpty && !component.use.isEmpty && !component.license.isEmpty, "\(component.id)")
            #expect(component.url.scheme == "https", "\(component.id)")
            #if !SWIFT_PACKAGE
            // The package run has no built app; there `scripts/third-party.sh --check` looks for the same files.
            if let file = component.licenseFile {
                let resources = try #require(Bundle.main.resourceURL)
                #expect(!LicenseFile.paragraphs(at: file, in: resources).isEmpty, "\(component.id) ships without \(file)")
            }
            #endif
        }
    }
}
