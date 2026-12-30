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

    private static let english = "The path follows the river from the bridge, past the old mill, and into the hills. "
    private static let french = "Le chemin suit la rivière depuis le pont, passe devant le vieux moulin et monte vers les collines. "
    private static let german = "Der Weg folgt dem Fluss von der Brücke, vorbei an der alten Mühle und in die Hügel. "
    private static let japanese = "道は橋から川に沿って進み、古い水車小屋を過ぎて丘へと続きます。"

    private static let articles: [(text: String, page: String, expected: String)] = [
        (french, "en", "fr"),
        (german, "en", "de"),
        ("\(japanese)\(japanese)", "", "ja"),
        // A quotation leaves the article in its own language.
        ("\(english)\(english)\(english)\(english)\(french)", "fr", "en-GB"),
        // Too little to tell, then two languages in equal parts: the page's own word, then the device's.
        ("Menu", "fr-CA", "fr-CA"),
        ("Menu", "", "en-GB"),
        ("\(french)\(english)", "de", "de"),
        ("\(french)\(english)", "und", "en-GB")
    ]

    @Test(arguments: articles)
    func anArticleIsReadInTheLanguageOfItsText(text: String, page: String, expected: String) {
        let language = Locale.Language.ofArticle(text, page: page, preferred: ["en-GB", "ja-JP"])
        #expect(Locale.Language(identifier: language.minimalIdentifier) == Locale.Language(identifier: expected))
    }

    @Test func languagesAreListedByTheNamesShown() {
        let listed = Locale.Language.sortedByName(["ar", "de", "en-GB", "es", "ja", "zh"], in: Locale(identifier: "en_US"))
        // Arabic, Chinese, English (UK), German, Japanese, Spanish.
        #expect(listed == ["ar", "zh", "en-GB", "de", "ja", "es"])
    }
}
