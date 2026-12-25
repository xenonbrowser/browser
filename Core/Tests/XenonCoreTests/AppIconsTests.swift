import Foundation
import Testing
@testable import XenonCore

@Suite("App icon catalog")
struct AppIconsTests {
    private let sampleJSON = Data("""
    {
      "categories": [
        {
          "id": "primary",
          "title": "Primary",
          "icons": [
            { "id": "MainIcon", "title": "Main", "subtitle": "Default look", "primary": true }
          ]
        },
        {
          "id": "empty",
          "title": "Empty",
          "icons": []
        },
        {
          "id": "themes",
          "title": "Themes",
          "icons": [
            { "id": "SunsetIcon", "title": "Sunset" },
            { "id": "OceanIcon", "title": "Ocean", "subtitle": "Deep blue" }
          ]
        }
      ]
    }
    """.utf8)

    @Test func catalogDecodesCategoriesAndResolvesSelectionAcrossThem() throws {
        let catalog = try JSONDecoder().decode(AppIconCatalog.self, from: sampleJSON)
        #expect(catalog.nonEmptyCategories.map(\.id) == ["primary", "themes"])

        let primary = try #require(catalog.primaryIcon)
        #expect(primary.id == "MainIcon")
        #expect(primary.alternateIconName == nil)
        #expect(primary.previewAsset == "MainIconPreview")

        let sunset = try #require(catalog.selectedIcon(for: "SunsetIcon"))
        #expect(sunset.id == "SunsetIcon")
        #expect(sunset.alternateIconName == "SunsetIcon")
        #expect(sunset.previewAsset == "SunsetIconPreview")

        // Nil and unknown/removed alternate icon names both fall back to the primary icon.
        #expect(catalog.selectedIcon(for: nil)?.id == "MainIcon")
        #expect(catalog.selectedIcon(for: "RemovedIcon")?.id == "MainIcon")
    }
}
