import Foundation

extension BangShortcut {
    public enum Problem: String, Error {
        case key = "Enter a shortcut without spaces or !."
        case name = "Enter a name."
        case address = "Enter an https:// address with {query} where the search goes."
    }

    public static func custom(key: String, name: String, template: String) throws(Problem) -> Self {
        guard !key.isEmpty, !key.contains(where: { $0.isWhitespace || $0 == "!" }) else { throw .key }
        guard SearchEngine.acceptsName(name) else { throw .name }
        let template = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard template.lowercased().hasPrefix("https://"), template.contains("{query}"), !template.contains("%s"),
              !template.contains(where: \.isWhitespace), let home = SearchEngine.origin(template, for: .suggestions),
              home.user == nil, home.password == nil else { throw .address }
        return Self(key: key, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                    destinationTemplate: template, homepage: home)
    }

    static let searchFields: Set<String> = ["q", "query", "s", "search", "search_query", "term", "keywords"]

    /// Offer a replacement for a recognizable search field only. Preserve the rest of the pasted URL verbatim.
    public static func suggestion(for sample: String) -> (term: String, template: String)? {
        let text = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("{query}"), let parts = URLComponents(string: text),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.host?.isEmpty == false,
              let range = parts.rangeOfQuery, parts.string == text else { return nil }
        let fields = text[range].split(separator: "&").filter {
            let name = $0.prefix { $0 != "=" }.lowercased()
            return searchFields.contains(name)
        }
        guard fields.count == 1, let field = fields.first, let equal = field.firstIndex(of: "=") else { return nil }
        let value = field[field.index(after: equal)...]
        guard let term = value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding,
              !term.isEmpty, term != "{query}" else { return nil }
        return (term, text.replacingCharacters(in: value.startIndex..<value.endIndex, with: "{query}"))
    }

    public var host: String {
        URL(string: destinationTemplate.replacingOccurrences(of: "{query}", with: "search"))?.host ?? homepage.host ?? ""
    }
}

/// A profile owns only its edits. Copies share the dictionaries until the next edit.
public struct BangPreferences: Codable, Equatable, Sendable {
    public private(set) var custom: [BangShortcut] = []
    public private(set) var removed: Set<String> = []
    public private(set) var favorites: Set<String> = []
    private(set) var byKey: [String: BangShortcut] = [:]

    public init() {}

    private enum CodingKeys: CodingKey { case custom, removed, favorites }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        custom = try values.decodeIfPresent([BangShortcut].self, forKey: .custom) ?? []
        removed = try values.decodeIfPresent(Set<String>.self, forKey: .removed) ?? []
        favorites = try values.decodeIfPresent(Set<String>.self, forKey: .favorites) ?? []
        for bang in custom { byKey[bang.key] = bang }
    }

    public func isCustom(_ key: String) -> Bool { byKey[key] != nil }

    public mutating func save(_ shortcut: BangShortcut, replacing original: BangShortcut? = nil, table: BangTable = .shared) {
        if let original, original.key != shortcut.key, byKey[original.key] != nil { delete(original, table: table) }
        // Renaming doesn't change how this site reads spaces or what a bare bang opens.
        let bang: BangShortcut
        if let original, original.destinationTemplate == shortcut.destinationTemplate {
            bang = BangShortcut(key: shortcut.key, name: shortcut.name, destinationTemplate: shortcut.destinationTemplate,
                                homepage: original.homepage, format: original.format)
        } else {
            bang = shortcut
        }
        if let index = custom.firstIndex(where: { $0.key == bang.key }) { custom[index] = bang }
        else { custom.append(bang) }
        byKey[bang.key] = bang
    }

    public mutating func delete(_ bang: BangShortcut, table: BangTable = .shared) {
        if byKey.removeValue(forKey: bang.key) != nil {
            custom.removeAll { $0.key == bang.key }
        } else {
            removed.insert(bang.key)
        }
        // Deleting an override can reveal a listed shortcut under one of its aliases.
        if favorites.remove(bang.key) != nil { setFavorite(true, key: bang.key, table: table) }
    }

    public mutating func restore(_ bang: BangShortcut) { removed.remove(bang.key) }

    public mutating func setFavorite(_ favorite: Bool, key: String, table: BangTable = .shared) {
        guard let bang = BangResolver(table: table, bangs: self)[key] else { return }
        if favorite { favorites.insert(bang.key) } else { favorites.remove(bang.key) }
    }

    /// Merge only the keys touched before this profile finished loading.
    mutating func applyEdit(from before: Self, to after: Self) {
        for key in before.byKey.keys where after.byKey[key] == nil {
            byKey[key] = nil
            custom.removeAll { $0.key == key }
        }
        for bang in after.custom where before.byKey[bang.key] != bang { save(bang) }
        removed.subtract(before.removed.subtracting(after.removed))
        removed.formUnion(after.removed.subtracting(before.removed))
        favorites.subtract(before.favorites.subtracting(after.favorites))
        favorites.formUnion(after.favorites.subtracting(before.favorites))
        favorites.subtract(removed.filter { byKey[$0] == nil })
    }
}
