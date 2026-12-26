import Foundation

/// Where a profile's account lives: Xenon's own service, or a Xenon Sync server someone runs.
public enum SyncService: Codable, Hashable, Sendable {
    case hosted(Hosted)
    case custom(URL)

    /// The managed service. Its three addresses belong together, so nothing can choose one without the others.
    public enum Hosted: String, Codable, CaseIterable, Identifiable, Sendable {
        case production
        #if DEBUG || XENON_DEV
        case staging
        /// A service inside the app (`SyncPreview`). Nothing leaves the device.
        case simulated
        #endif

        public var id: Self { self }
        public var title: String { rawValue.capitalized }

        private func host(_ name: String) -> String {
            switch self {
            case .production: name + ".xenonbrowser.com"
            #if DEBUG || XENON_DEV
            case .staging: name + "-staging.xenonbrowser.com"
            case .simulated: name + ".simulated.invalid"
            #endif
            }
        }

        /// Sign-in and account changes.
        public var accounts: URL { URL(string: "https://" + host("auth"))! }
        /// Everything a connected device asks for.
        public var deployment: URL { URL(string: "https://" + host("sync"))! }
        /// Whom passkeys and sign-in pages belong to.
        public var relyingParty: String { host("account") }
        private static let key = "browser.syncService.v1"
        /// The service that every profile of this installation uses. Released apps only know one.
        public static func saved(in defaults: UserDefaults) -> Self {
            defaults.string(forKey: key).flatMap(Self.init) ?? .production
        }
        #if DEBUG || XENON_DEV
        public func save(in defaults: UserDefaults) { defaults.set(rawValue, forKey: Self.key) }
        #endif

        public var callback: URL { URL(string: "https://\(relyingParty)/oauth/app")! }
    }

    /// Whether this build shows Xenon Accounts at all (`XENON_ACCOUNTS`). Without it nothing here ever runs.
    public static let isOffered = Bundle.main.object(forInfoDictionaryKey: "XenonAccounts") as? String == "YES"

    public enum AddressProblem: Error, Equatable {
        /// Plain HTTP, over which anyone on the network could read the sign-in.
        case insecure
        case invalid
    }

    /// The server address in what was typed. Only this device itself may be reached without HTTPS.
    public static func custom(typed: String) throws(AddressProblem) -> SyncService {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasSuffix("/") { text.removeLast() }
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased(), !host.isEmpty, ["http", "https"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil, let url = parts.url
        else { throw .invalid }
        guard scheme == "https" || ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host) else { throw .insecure }
        return .custom(url)
    }

    /// Asked before anything secret is sent.
    public var version: URL {
        switch self {
        case .hosted(let service): service.deployment.appending(path: "api/query")
        case .custom(let url): url.appending(path: "api/xenon/v1/version")
        }
    }

    private static let descriptor = ["protocol", "capabilitiesVersion", "profile", "transport", "envelopeVersion", "history"]

    /// Whether `offer`, a service's own description, is the kind the person chose and speaks this version. The
    /// reply never changes what was chosen.
    public func accepts(_ offer: Any?) -> Bool {
        guard let offer = offer as? [String: Any], offer["apiVersion"] as? String == "v1",
              Self.number(offer["protocolVersion"]) == 1, Self.number(offer["minimumSupportedProtocolVersion"]) == 1
        else { return false }
        let hosted = if case .hosted = self { true } else { false }
        // A custom server from before profiles leaves all six out. One that leaves out only some is not that server.
        if !hosted && Self.descriptor.allSatisfy({ offer[$0] == nil }) { return true }
        let history = hosted ? Self.flag(offer["history"]) == false : offer["history"] == nil || Self.flag(offer["history"]) != nil
        return offer["protocol"] as? String == "xenon-sync" && Self.number(offer["capabilitiesVersion"]) == 1
            && offer["profile"] as? String == (hosted ? "hosted" : "custom")
            && offer["transport"] as? String == (hosted ? "subscription" : "websocket")
            && Self.number(offer["envelopeVersion"]) == 2 && history
    }

    // Foundation reads JSON's true as the number 1, and 1 as true.
    private static func isFlag(_ value: Any?) -> Bool {
        (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
    }
    private static func number(_ value: Any?) -> Double? { isFlag(value) ? nil : (value as? NSNumber)?.doubleValue }
    private static func flag(_ value: Any?) -> Bool? { isFlag(value) ? value as? Bool : nil }
}
