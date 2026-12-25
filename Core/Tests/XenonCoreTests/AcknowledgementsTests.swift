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
        let components = try JSONDecoder().decode([Acknowledgement].self, from: Data(contentsOf: list))
        #expect(!components.isEmpty)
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
