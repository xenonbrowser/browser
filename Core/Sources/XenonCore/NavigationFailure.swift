import Foundation

/// High-level category for a page navigation failure.
public enum PageErrorKind: String, Sendable, Equatable, CaseIterable {
    case offline
    case notFound
    case certificate
    case timedOut
    case crashed
    case general
}

/// Classified navigation failure for a browser tab, carrying plain-language copy,
/// sanitized technical details, and context-appropriate recovery capabilities.
public struct PageError: Sendable, Equatable {
    public struct Detail: Sendable, Equatable {
        public let label: String
        public let value: String

        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    public let kind: PageErrorKind
    public let domain: String
    public let code: Int
    public let rawMessage: String
    public let destination: URL?
    public let host: String?
    public let searchQuery: String?
    public let allowsRetry: Bool
    public let allowsMiniGame: Bool

    public init(
        kind: PageErrorKind,
        domain: String,
        code: Int,
        rawMessage: String,
        destination: URL?,
        host: String?,
        searchQuery: String?,
        allowsRetry: Bool,
        allowsMiniGame: Bool
    ) {
        self.kind = kind
        self.domain = domain
        self.code = code
        self.rawMessage = rawMessage
        self.destination = destination
        self.host = host
        self.searchQuery = searchQuery
        self.allowsRetry = allowsRetry
        self.allowsMiniGame = allowsMiniGame
    }

    public var title: String {
        switch kind {
        case .offline: "You’re Offline"
        case .notFound: "Server Not Found"
        case .certificate: "Connection Not Private"
        case .timedOut: "Connection Timed Out"
        case .crashed: "Page Stopped Responding"
        case .general: "Couldn’t Open Page"
        }
    }

    public var badge: String {
        switch kind {
        case .offline: "Xe-54 · OFFLINE"
        case .notFound: "Xe-54 · DNS"
        case .certificate: "Xe-54 · TLS"
        case .timedOut: "Xe-54 · TIMEOUT"
        case .crashed: "Xe-54 · PROCESS"
        case .general: "Xe-54 · ERROR"
        }
    }

    public var reason: String {
        switch kind {
        case .offline:
            return "No internet connection"
        case .notFound:
            if domain == NSURLErrorDomain, [NSURLErrorBadURL, NSURLErrorUnsupportedURL].contains(code) {
                return "That address couldn’t be opened"
            }
            return "Check the address or search instead"
        case .certificate:
            switch code {
            case NSURLErrorServerCertificateHasBadDate:
                return "This site’s certificate has expired"
            case NSURLErrorServerCertificateNotYetValid:
                return "This site’s certificate isn’t valid yet"
            case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot:
                return "This site’s certificate isn’t trusted"
            default:
                return "Couldn’t verify a secure connection"
            }
        case .timedOut:
            return "The server stopped responding"
        case .crashed:
            return "Web content process ended unexpectedly"
        case .general:
            let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "The page couldn’t be loaded" : trimmed
        }
    }

    public var errorName: String {
        if domain == "WKErrorDomain", code == 2 {
            return "WKErrorWebContentProcessTerminated"
        }
        if domain == "WebKitErrorDomain" {
            switch code {
            case 101: return "WebKitErrorCannotShowURL"
            case 103: return "WebKitErrorCannotUseRestrictedPort"
            default: return domain
            }
        }
        if domain == NSURLErrorDomain {
            switch code {
            case NSURLErrorNotConnectedToInternet: return "NSURLErrorNotConnectedToInternet"
            case NSURLErrorNetworkConnectionLost: return "NSURLErrorNetworkConnectionLost"
            case NSURLErrorDataNotAllowed: return "NSURLErrorDataNotAllowed"
            case NSURLErrorInternationalRoamingOff: return "NSURLErrorInternationalRoamingOff"
            case NSURLErrorCannotFindHost: return "NSURLErrorCannotFindHost"
            case NSURLErrorDNSLookupFailed: return "NSURLErrorDNSLookupFailed"
            case NSURLErrorBadURL: return "NSURLErrorBadURL"
            case NSURLErrorUnsupportedURL: return "NSURLErrorUnsupportedURL"
            case NSURLErrorServerCertificateHasBadDate: return "NSURLErrorServerCertificateHasBadDate"
            case NSURLErrorServerCertificateUntrusted: return "NSURLErrorServerCertificateUntrusted"
            case NSURLErrorServerCertificateHasUnknownRoot: return "NSURLErrorServerCertificateHasUnknownRoot"
            case NSURLErrorServerCertificateNotYetValid: return "NSURLErrorServerCertificateNotYetValid"
            case NSURLErrorSecureConnectionFailed: return "NSURLErrorSecureConnectionFailed"
            case NSURLErrorClientCertificateRejected: return "NSURLErrorClientCertificateRejected"
            case NSURLErrorClientCertificateRequired: return "NSURLErrorClientCertificateRequired"
            case NSURLErrorTimedOut: return "NSURLErrorTimedOut"
            case NSURLErrorCannotConnectToHost: return "NSURLErrorCannotConnectToHost"
            default: return domain
            }
        }
        return domain
    }

    public var details: [Detail] {
        var rows = [
            Detail(label: "Error", value: errorName),
            Detail(label: "Code", value: String(code)),
        ]
        if let host, !host.isEmpty {
            rows.append(Detail(label: "Host", value: host))
        }
        return rows
    }

    /// Plain-text summary of sanitized error details for clipboard export.
    public var formattedDetails: String {
        details.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
    }

    /// Classify a WebKit / Foundation navigation error into a sanitized `PageError`.
    public static func classify(
        domain: String,
        code: Int,
        localizedDescription: String,
        destination: URL?,
        addressInput: String? = nil,
        explicitSearchQuery: String? = nil,
        canKeepPage: Bool = true
    ) -> PageError {
        let sanitizedDestination = destination.map(sanitizeURL)
        let host = sanitizedDestination?.host(percentEncoded: false)
        let sanitizedMessage = sanitizeMessage(localizedDescription)

        let invalidAddress = domain == NSURLErrorDomain
            && [NSURLErrorBadURL, NSURLErrorUnsupportedURL].contains(code)
        // WebKit cannot show this URL (101) or rejects its network port (103).
        let blockedAddress = domain == "WebKitErrorDomain" && [101, 103].contains(code)
        let allowsRetry = sanitizedDestination != nil && !invalidAddress && !blockedAddress && canKeepPage

        let kind: PageErrorKind
        if domain == "WKErrorDomain", code == 2 {
            kind = .crashed
        } else if domain == NSURLErrorDomain {
            switch code {
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorDataNotAllowed,
                 NSURLErrorInternationalRoamingOff:
                kind = .offline
            case NSURLErrorCannotFindHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorBadURL,
                 NSURLErrorUnsupportedURL:
                kind = .notFound
            case NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorSecureConnectionFailed,
                 NSURLErrorClientCertificateRejected,
                 NSURLErrorClientCertificateRequired:
                kind = .certificate
            case NSURLErrorTimedOut,
                 NSURLErrorCannotConnectToHost:
                kind = .timedOut
            default:
                kind = .general
            }
        } else {
            kind = .general
        }

        let searchQuery = kind == .notFound
            ? deriveSearchQuery(explicitSearchQuery: explicitSearchQuery, addressInput: addressInput, host: host)
            : nil

        return PageError(
            kind: kind,
            domain: domain,
            code: code,
            rawMessage: sanitizedMessage,
            destination: sanitizedDestination,
            host: host,
            searchQuery: searchQuery,
            allowsRetry: allowsRetry,
            allowsMiniGame: kind == .offline || kind == .timedOut
        )
    }

    /// Strip Kagi session tokens and embedded userinfo credentials from a URL before display.
    public static func sanitizeURL(_ url: URL) -> URL {
        let publicURL = Kagi.withoutToken(ReleaseNotes.publicURL(for: url))
        guard var components = URLComponents(url: publicURL, resolvingAgainstBaseURL: false) else {
            return publicURL
        }
        if components.user != nil || components.password != nil {
            components.user = nil
            components.password = nil
        }
        return components.url ?? publicURL
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private static func sanitizeMessage(_ message: String) -> String {
        guard !message.isEmpty else { return message }
        // Redact any embedded URL with Kagi tokens or userinfo credentials inside Foundation error strings.
        guard let detector = linkDetector else {
            return message
        }
        let ns = message as NSString
        let matches = detector.matches(in: message, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return message }
        var output = message
        for match in matches.reversed() {
            guard let url = match.url, let range = Range(match.range, in: output) else { continue }
            let clean = sanitizeURL(url)
            if clean.absoluteString != url.absoluteString {
                output.replaceSubrange(range, with: clean.absoluteString)
            }
        }
        return output
    }

    private static func deriveSearchQuery(explicitSearchQuery: String?, addressInput: String?, host: String?) -> String? {
        // When the address resolver already classified this navigation as a search, keep that exact query.
        if let query = explicitSearchQuery?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty {
            return query
        }
        // Otherwise prefer the sanitized destination host so host:port inputs stay searchable without sending
        // URL paths, query parameters, or credentials to the search provider.
        if let host, !host.isEmpty {
            return host
        }
        guard let rawInput = addressInput?.trimmingCharacters(in: .whitespacesAndNewlines), !rawInput.isEmpty else {
            return nil
        }
        if let url = URL(string: rawInput), url.scheme != nil {
            let clean = sanitizeURL(url)
            if let cleanHost = clean.host(percentEncoded: false), !cleanHost.isEmpty {
                return cleanHost
            }
            return nil
        }
        if let atIndex = rawInput.firstIndex(of: "@") {
            let afterAt = String(rawInput[rawInput.index(after: atIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return afterAt.isEmpty ? nil : afterAt
        }
        return rawInput
    }
}
