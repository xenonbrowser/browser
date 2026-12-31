import CryptoKit
import FeedbackIntakeClient
import Foundation

/// Only ReportArchive touches these slots. Neither one belongs to a report,
/// a profile, My Reports sync or a Xenon account.
struct ContributorVault: Sendable {
    typealias Channel = FeedbackMilestone.Release.Channel
    let pins: [String: Data]
    let identity: @Sendable () -> Data?
    let read: @Sendable (_ cloud: Bool, _ slot: String) throws -> Data?
    let write: @Sendable (_ cloud: Bool, _ slot: String, _ value: Data) throws -> Void

    private static func item(_ cloud: Bool, _ slot: String) -> KeychainItem {
        let service = "dev.kil.xenon.contributor.v1"
        return cloud ? KeychainItem(synchronizing: service, account: slot)
                     : KeychainItem(service: service, account: slot)
    }

    static func device(pins: [String: Data]) -> Self {
        Self(pins: pins, identity: {
            guard let token = FileManager.default.ubiquityIdentityToken else { return nil }
            return try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: false)
        }, read: { try item($0, $1).read() }, write: { try item($0, $1).replace(with: $2) })
    }

    // A retry is bound to this exact proof and the original device's iCloud
    // identity. Neither the token nor the retry marker goes into iCloud.
    private struct Local: Codable {
        let proof: String
        var retry: Data?
        // Only a live award sets this device-only marker. Restored copies are silent.
        var reveal: Bool?

        func binding(_ token: Data?) -> Data? {
            token.map { Data(SHA256.hash(data: Data(proof.utf8) + $0)) }
        }
    }

    private func verifiedChannels(_ proof: String) -> Set<Channel> {
        Set(FeedbackContributorGrant(restoring: proof, pins: pins)?.channels ?? [])
    }

    /// An empty or locked cloud slot cannot revoke access. A restored copy is
    /// never a source for uploads, even after signing in to a different account.
    func restore(on channel: Channel, acknowledging: Bool = false) throws -> (channels: Set<Channel>, reveal: Bool) {
        // A grant earned on one channel can cover the other too. Check the
        // signed channels, never infer eligibility from a slot name.
        let slots: [Channel] = [channel, channel == .store ? .testflight : .store]
        for source in slots {
            guard let data = try read(false, source.rawValue),
                  var local = try? JSONDecoder().decode(Local.self, from: data) else { continue }
            let channels = verifiedChannels(local.proof)
            guard channels.contains(channel) else { continue }
            if acknowledging, local.reveal == true {
                local.reveal = nil
                try write(false, source.rawValue, JSONEncoder().encode(local))
            }
            if let pending = local.retry, pending == local.binding(identity()) {
                try? publish(local, on: source, channels: channels)
            }
            return (channels, local.reveal == true)
        }
        let account = identity()
        for source in slots {
            guard let data = try? read(true, source.rawValue), let proof = String(data: data, encoding: .utf8) else { continue }
            let channels = verifiedChannels(proof)
            guard channels.contains(channel), identity() == account else { continue }
            try write(false, channel.rawValue, JSONEncoder().encode(Local(proof: proof)))
            return (channels, false)
        }
        return ([], false)
    }

    /// Commit locally first so interruption or Forget cannot lose the award.
    /// The OS owns Keychain delivery. Without an identity token we may submit
    /// the live grant once, but can never safely retry from a cached copy.
    func accept(_ grant: FeedbackContributorGrant, on channel: Channel, account: Data?) throws {
        let channels = Set(grant.channels)
        guard channels.contains(channel) else { return }
        let previous = try restore(on: channel)
        guard !previous.channels.isSuperset(of: channels) else { return }
        // A broader grant keeps the original pending or acknowledged state.
        var local = Local(proof: grant.proof, reveal: previous.channels.isEmpty || previous.reveal)
        local.retry = local.binding(account)
        try write(false, channel.rawValue, JSONEncoder().encode(local))
        if identity() == account { try? publish(local, on: channel, channels: channels) }
    }

    private func publish(_ local: Local, on channel: Channel, channels: Set<Channel>) throws {
        let slot = channel.rawValue
        let bytes = Data(local.proof.utf8)
        let existing = try read(true, slot)
        if existing.map({ verifiedChannels(String(decoding: $0, as: UTF8.self)).isSuperset(of: channels) }) != true {
            guard local.retry == local.binding(identity()) else { return }
            try write(true, slot, bytes)
            guard try read(true, slot) == bytes else { return }
        }
        if local.retry != nil {
            var published = local
            published.retry = nil
            try write(false, slot, JSONEncoder().encode(published))
        }
    }
}

extension FeedbackReports {
    #if XENON_DEV && XENON_PREVIEW_FEEDBACK
    /// Disposable rehearsal only. The in-process publisher and both slots
    /// expire with this process and never read or write a real award.
    public func previewContributor(pin: Data) {
        let memory = InMemoryFeedbackReceiptStore()
        contributorVault = ContributorVault(pins: ["preview": pin], identity: { nil }, read: { cloud, slot in
            try cloud ? nil : memory.read(slot)
        }, write: { cloud, slot, data in
            guard !cloud else { return }
            try memory.remove(slot)
            try memory.insertIfAbsent(data, for: slot)
        })
    }
    #endif

    /// The signed app supplies the verification keys. Never consult defaults,
    /// links or a preview publisher for them.
    public func enableContributor() {
        guard let pins = Bundle.main.object(forInfoDictionaryKey: "XenonContributorPins") as? [String: Data],
              !pins.isEmpty else { return }
        contributorVault = .device(pins: pins)
    }
}

extension ReportArchive {
    func restoreContributor(_ vault: ContributorVault, on channel: ContributorVault.Channel,
                            acknowledging: Bool = false) -> (earned: Bool, reveal: Bool)? {
        // A live receipt can gain another channel after this device has earned access.
        contributorVault = vault
        guard let result = try? vault.restore(on: channel, acknowledging: acknowledging) else { return nil }
        return (result.channels.contains(channel), result.reveal)
    }
}
