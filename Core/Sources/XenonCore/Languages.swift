import Foundation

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
