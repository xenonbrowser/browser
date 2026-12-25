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

    private static func sanitizeMessage(_ message: String) -> String {
        guard !message.isEmpty else { return message }
        // Redact any embedded URL with Kagi tokens or userinfo credentials inside Foundation error strings.
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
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

/// Pure, deterministic game engine for the Ion Drift offline mini-game.
public struct IonDriftGame: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case playing
        case gameOver
    }

    public struct Gate: Sendable, Equatable {
        public var x: Double
        public var top: Double
        public var gap: Double
        public var width: Double
        public var passed: Bool

        public init(x: Double, top: Double, gap: Double, width: Double = 16, passed: Bool = false) {
            self.x = x
            self.top = top
            self.gap = gap
            self.width = width
            self.passed = passed
        }
    }

    public struct Photon: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var collected: Bool

        public init(x: Double, y: Double, collected: Bool = false) {
            self.x = x
            self.y = y
            self.collected = collected
        }
    }

    public struct Point: Sendable, Equatable {
        public var x: Double
        public var y: Double

        public init(x: Double, y: Double) {
            self.x = x
            self.y = y
        }
    }

    public struct SparkParticle: Sendable, Equatable {
        public var x: Double
        public var y: Double
        public var vx: Double
        public var vy: Double
        public var life: Double

        public init(x: Double, y: Double, vx: Double, vy: Double, life: Double) {
            self.x = x
            self.y = y
            self.vx = vx
            self.vy = vy
            self.life = life
        }
    }

    public static let playerX: Double = 82
    public static let playerRadius: Double = 11
    public static let defaultHeight: Double = 232

    public private(set) var phase: Phase = .idle
    public var playerY: Double
    public var velocityY: Double = 0
    public private(set) var score: Double = 0
    public var bestScore: Int
    public private(set) var speed: Double = 2.4
    public var gates: [Gate] = []
    public var photons: [Photon] = []
    public var trail: [Point] = []
    public var particles: [SparkParticle] = []
    private var rngState: UInt64

    public var displayScore: Int { Int(score) }

    public init(bestScore: Int = 0, seed: UInt64 = 0x54_58_45_4E_4F_4E, height: Double = defaultHeight) {
        self.bestScore = max(0, bestScore)
        self.playerY = height * 0.5
        self.rngState = seed == 0 ? 1 : seed
    }

    public mutating func resetToIdle(height: Double = defaultHeight) {
        phase = .idle
        playerY = height * 0.5
        velocityY = 0
        score = 0
        speed = 2.4
        gates.removeAll()
        photons.removeAll()
        trail.removeAll()
        particles.removeAll()
    }

    public mutating func start(width: Double, height: Double = defaultHeight) {
        resetToIdle(height: height)
        phase = .playing
        velocityY = -3.8
        let firstX = max(width + 24, 340)
        spawnGate(at: firstX, height: height)
        spawnGate(at: firstX + 162, height: height)
    }

    public mutating func tap(width: Double, height: Double = defaultHeight) {
        switch phase {
        case .idle, .gameOver:
            start(width: width, height: height)
        case .playing:
            velocityY = -4.25
            for _ in 0..<5 {
                particles.append(SparkParticle(
                    x: Self.playerX,
                    y: playerY + (nextUnit() * 6 - 3),
                    vx: -1.4 - nextUnit() * 2.0,
                    vy: nextUnit() * 2.2 - 1.1,
                    life: 1
                ))
            }
        }
    }

    /// Advance one fixed simulation step (~60 Hz, scaled by `dtScale = dt * 60`).
    /// Returns `true` if a new `bestScore` was recorded on game over.
    @discardableResult
    public mutating func step(dt: Double, width: Double, height: Double = defaultHeight) -> Bool {
        guard phase == .playing else { return false }
        let scale = min(max(dt * 60.0, 0.25), 2.0)

        velocityY += 0.21 * scale
        playerY += velocityY * scale
        speed = min(3.8, 2.4 + score * 0.012)
        score += 0.075 * scale

        trail.append(Point(x: Self.playerX, y: playerY))
        if trail.count > 22 { trail.removeFirst(trail.count - 22) }
        for index in trail.indices {
            trail[index].x -= speed * scale
        }

        if let last = gates.last {
            if last.x < width - 148 {
                spawnGate(at: width + 30, height: height)
            }
        } else {
            spawnGate(at: width + 30, height: height)
        }

        var crashed = false
        for index in gates.indices {
            gates[index].x -= speed * scale
            let gate = gates[index]
            if !gate.passed, gate.x + gate.width < Self.playerX {
                gates[index].passed = true
                score += 5
            }
            let hitX = Self.playerX + Self.playerRadius > gate.x
                && Self.playerX - Self.playerRadius < gate.x + gate.width
            if hitX, (playerY - Self.playerRadius < gate.top || playerY + Self.playerRadius > gate.top + gate.gap) {
                crashed = true
            }
        }
        gates.removeAll { $0.x + $0.width <= -24 }

        for index in photons.indices {
            photons[index].x -= speed * scale
            if !photons[index].collected {
                let dx = photons[index].x - Self.playerX
                let dy = photons[index].y - playerY
                if dx * dx + dy * dy < 18 * 18 {
                    photons[index].collected = true
                    score += 10
                    for k in 0..<8 {
                        let angle = (Double(k) / 8.0) * (.pi * 2)
                        particles.append(SparkParticle(
                            x: photons[index].x,
                            y: photons[index].y,
                            vx: cos(angle) * 2.2,
                            vy: sin(angle) * 2.2,
                            life: 1
                        ))
                    }
                }
            }
        }
        photons.removeAll { $0.collected || $0.x <= -12 }

        for index in particles.indices {
            particles[index].x += particles[index].vx * scale
            particles[index].y += particles[index].vy * scale
            particles[index].life -= 0.04 * scale
        }
        particles.removeAll { $0.life <= 0 }

        if playerY < 14 || playerY > height - 14 {
            crashed = true
        }

        if crashed {
            phase = .gameOver
            if displayScore > bestScore {
                bestScore = displayScore
                return true
            }
        }
        return false
    }

    private mutating func spawnGate(at x: Double, height: Double) {
        let gap: Double = 78
        let minTop: Double = 28
        let maxTop = max(minTop + 8, height - gap - 32)
        let top = minTop + nextUnit() * (maxTop - minTop)
        gates.append(Gate(x: x, top: top, gap: gap))
        if nextUnit() < 0.72 {
            photons.append(Photon(
                x: x + 8,
                y: top + gap * 0.5 + (nextUnit() * 18 - 9),
                collected: false
            ))
        }
    }

    private mutating func nextUnit() -> Double {
        // xorshift64* for deterministic, zero-dependency PRNG
        rngState ^= rngState >> 12
        rngState ^= rngState << 25
        rngState ^= rngState >> 27
        let value = rngState &* 2_685_821_657_736_338_717
        return Double(value >> 11) / Double(1 << 53)
    }
}
