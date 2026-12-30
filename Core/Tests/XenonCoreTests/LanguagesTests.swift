import Foundation
import Testing
@testable import XenonCore

@Suite struct LanguagesTests {
    private let supported = ["ar-AE", "de", "en-GB", "en-US", "es", "fr", "ja", "pt-BR", "zh-CN", "zh-TW"]
        .map(Locale.Language.init(identifier:))

    @Test(arguments: [
        ("", ["de-DE", "en-US"], "de"),
        ("", ["ja-JP"], "ja"),
        ("", ["en-GB", "de-DE"], "en-GB"),
        // English in a region without its own translation, and Chinese as Hong Kong writes it.
        ("", ["en-DE"], "en"),
        ("", ["zh-Hant-HK"], "zh-TW"),
        ("", ["is-IS", "fr-FR"], "fr"),
        ("", ["is-IS"], "en"),
        ("ja", ["de-DE"], "ja")
    ])
    func pagesAreTranslatedIntoTheFirstSupportedDeviceLanguage(stored: String, preferred: [String], expected: String) {
        let target = Locale.Language.translationTarget(stored, supported: supported, preferred: preferred)
        #expect(target.minimalIdentifier == expected)
    }
}
