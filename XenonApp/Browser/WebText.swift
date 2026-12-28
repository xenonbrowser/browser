import Foundation

extension URLResponse {
    /// A byte-order mark wins over the HTTP charset, then the document's own declaration.
    func decodedWebText(_ data: Data) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if data.starts(with: [0xFE, 0xFF]) || data.starts(with: [0xFF, 0xFE]) {
            return String(data: data, encoding: .utf16) ?? String(decoding: data, as: UTF8.self)
        }
        if let charset = textEncodingName ?? declaredCharset(in: data) {
            var encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            // Older pages often declare Latin-1 but use Windows punctuation and the euro sign.
            if mimeType != "text/css", encoding == CFStringBuiltInEncodings.isoLatin1.rawValue {
                encoding = CFStringBuiltInEncodings.windowsLatin1.rawValue
            }
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return text
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func declaredCharset(in data: Data) -> String? {
        let prefix = String(decoding: data.prefix(1024), as: UTF8.self)
        if mimeType == "text/css" {
            return prefix.hasPrefix("@charset \"") ? prefix.dropFirst(10).components(separatedBy: "\";").first : nil
        }
        guard mimeType == "text/html" || mimeType == "application/xhtml+xml" else { return nil }

        // Consume comments, raw text and complete quoted attributes so examples of <meta> don't count.
        let tags = #/
            (?is)
              <!-- .*? (?: --> | \z )
            | <(script|style|title|textarea)\b [^>]*> .*? (?: <\/\1\s*> | \z )
            | <(?<name>[\w:-]+) (?<attributes>\s (?: [^"'<>] | "[^"]*" | '[^']*' )*) >
            /#
        let attribute = /\s+([^\s=]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/
        for tag in prefix.matches(of: tags) {
            guard tag.name?.lowercased() == "meta", let attributes = tag.attributes else { continue }
            var contentType = false
            var content: Substring?
            for field in attributes.matches(of: attribute) {
                guard let value = field.2 ?? field.3 ?? field.4 else { continue }
                switch field.1.lowercased() {
                case "charset": return value.trimmingCharacters(in: .whitespacesAndNewlines)
                case "http-equiv": contentType = value.lowercased() == "content-type"
                case "content": content = value
                default: break
                }
            }
            if contentType, let match = content?.firstMatch(of: /(?i)(?:^|;)\s*charset\s*=\s*["']?([^\s;"']+)/) {
                return String(match.1)
            }
        }
        return nil
    }
}
