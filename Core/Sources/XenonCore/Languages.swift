import Foundation
import NaturalLanguage

extension Locale.Language {
    /// The language pages are translated into: the `stored` choice, or the first of the device's languages that
    /// the translation system supports.
    public static func translationTarget(_ stored: String, supported: [Locale.Language],
                                         preferred: [String] = Locale.preferredLanguages) -> Locale.Language {
        guard stored.isEmpty else { return Locale.Language(identifier: stored) }
        for language in preferred.map(Locale.Language.init(identifier:)) {
            if let match = language.closest(in: supported.filter(language.isWritten(like:)), by: \.self) { return match }
        }
        return Locale.Language(identifier: "en")
    }

    /// The language to read an article in: its text's, else the one the page names, else the device's. The accent is
    /// the reader's own where one of the device's languages matches, else the page's.
    public static func ofArticle(_ text: String, page: String?,
                                 preferred: [String] = Locale.preferredLanguages) -> Locale.Language {
        let device = preferred.map(Locale.Language.init(identifier:))
        let named = page.map(Locale.Language.init(identifier:)).flatMap { named in
            named.languageCode.map { $0.isISOLanguage && $0 != .unidentified } == true ? named : nil
        }
        guard let language = written(text) ?? named ?? device.first else { return Locale.Language(identifier: "en") }
        return (device + [named].compactMap(\.self)).first(where: language.isWritten(like:)) ?? language
    }

    /// The language most of a text is in, found on the device. Nil when the text is short or no language has a clear
    /// majority: the recognizer is just as sure of a text in two languages, so each sentence counts for itself.
    private static func written(_ text: String) -> Locale.Language? {
        let sample = String(text.prefix(10_000))
        let recognizer = NLLanguageRecognizer()
        var shares: [NLLanguage: Double] = [:]
        var total = 0.0
        sample.enumerateSubstrings(in: sample.startIndex..., options: .bySentences) { sentence, _, _, _ in
            guard let sentence else { return }
            recognizer.reset()
            recognizer.processString(sentence)
            let length = Double(sentence.count)
            total += length
            for (language, confidence) in recognizer.languageHypotheses(withMaximum: 3) {
                shares[language, default: 0] += confidence * length
            }
        }
        guard total >= 40, let top = shares.max(by: { $0.value < $1.value }), top.value >= total * 0.7 else { return nil }
        return Locale.Language(identifier: top.key.rawValue)
    }

    /// Whether one voice can read both. Hong Kong and Macao read Chinese in Cantonese, everywhere else in Mandarin.
    public func isSpoken(like other: Locale.Language) -> Bool {
        spokenCode != nil && spokenCode == other.spokenCode
    }

    private var spokenCode: String? {
        languageCode == .chinese && ["HK", "MO"].contains(region?.identifier) ? "yue" : languageCode?.identifier
    }

    /// Language identifiers in the order of the names people see.
    public static func sortedByName(_ identifiers: [String], in locale: Locale = .current) -> [String] {
        identifiers.map { ($0, locale.localizedString(forIdentifier: $0) ?? $0) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }.map(\.0)
    }

    func isWritten(like other: Locale.Language) -> Bool {
        languageCode != nil && languageCode == other.languageCode && script == other.script
    }

    /// The option from this language's region, else from the region the language is most used in, else the first.
    public func closest<Option>(in options: [Option], by language: (Option) -> Locale.Language) -> Option? {
        func region(_ language: Locale.Language) -> Locale.Region? {
            Locale.Language(identifier: language.maximalIdentifier).region
        }
        let usual = region(Locale.Language(languageCode: languageCode, script: script))
        return options.first { region(language($0)) == region(self) }
            ?? options.first { region(language($0)) == usual } ?? options.first
    }
}
