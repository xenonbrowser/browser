#if XENON_FEATURE_SYNC
import CryptoKit
import Foundation

/// Everything the hosted service stores for an account, opened on this device. The same file the extension writes.
/// It holds no key, verifier or wrap, and says so where something could not be opened.
extension SyncAccount {
    private static let unreadable = ["unreadable": true]

    public func export() async throws -> Data {
        let started = try device().deviceId
        let state: VaultState = try await call(.query, "vault:state")
        let devices = try await overview().devices
        let points = try await object(.query, "points:list")["points"] as? [[String: Any]] ?? []
        let operations = try await table("operations"), snapshots = try await table("snapshots")
        let earlierLayers = try await table("earlierLayers")
        var texts: [Data?] = []
        for point in points { texts.append(try await contents(of: point["id"] as? String ?? "")) }
        // Read last: a call above may have picked up changed keys.
        let device = try device()
        guard device.deviceId == started else { throw SyncProblem.superseded }
        let exported: [String: Any] = [
            "exportedAt": now().formatted(.iso8601),
            "service": hosted.accounts.absoluteString,
            "accountId": device.accountId,
            "recoveryKit": state.kit.map { ["confirmed": $0.confirmed] } as Any? ?? NSNull(),
            "devices": devices.map { ["deviceId": $0.id, "name": $0.name as Any? ?? NSNull(), "self": $0.isThis] },
            "restorePoints": zip(points, texts).map { point, text in
                point.merging(["content": Self.point(point, text, device) ?? Self.unreadable]) { $1 }
            },
            "operations": operations.map { Self.open($0, device) },
            "snapshots": snapshots.map { row in
                row.merging(["layers": (row["layers"] as? [[String: Any]] ?? []).map { Self.open($0, device) }]) { $1 }
            },
            "earlierLayers": earlierLayers.map { row in
                row.merging(["entry": Self.open(row["entry"] as? [String: Any] ?? [:], device)]) { $1 }
            },
        ]
        return try JSONSerialization.data(withJSONObject: exported, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// An answer whose shape belongs to the file, not to this app.
    private struct Raw: Decodable {
        let object: Data

        init(from decoder: any Decoder) throws {
            object = try JSONEncoder().encode(try JSONTree(from: decoder))
        }
    }

    private func object(_ kind: Function, _ path: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
        let raw: Raw = try await call(kind, path) { _ in args }
        return try JSONSerialization.jsonObject(with: raw.object) as? [String: Any] ?? [:]
    }

    private func table(_ name: String) async throws -> [[String: Any]] {
        var rows: [[String: Any]] = [], cursor: Any = NSNull()
        while true {
            let page = try await object(.query, "archive:read", ["table": name, "cursor": cursor])
            rows += page["rows"] as? [[String: Any]] ?? []
            guard page["done"] as? Bool != true else { return rows }
            guard let next = page["cursor"] as? String, next != cursor as? String else {
                throw SyncProblem.refused(status: 502, code: "")
            }
            cursor = next
        }
    }

    private enum Chunk: Decodable {
        struct Part: Decodable { let bytes: String; let chunks: Int; let sha256: String }
        case part(Part), missing

        init(from decoder: any Decoder) throws {
            self = (try? decoder.singleValueContainer().decode(String.self)) != nil ? .missing : .part(try Part(from: decoder))
        }
    }

    /// A restore point's sealed text. Nil if it was deleted meanwhile or is damaged.
    private func contents(of id: String) async throws -> Data? {
        var text = Data(), index = 0
        while true {
            let chunk: Chunk = try await call(.action, "points:read") { _ in ["id": id, "index": index] }
            guard case .part(let part) = chunk, let bytes = Data(base64Encoded: part.bytes) else { return nil }
            text += bytes
            index += 1
            guard index >= part.chunks else { continue }
            let digest = SHA256.hash(data: text).map { String(format: "%02x", $0) }.joined()
            return digest == part.sha256 ? text : nil
        }
    }

    private static func open(_ sealed: Any?, _ device: SyncDevice, context: Data) -> Data? {
        guard let sealed, JSONSerialization.isValidJSONObject(sealed),
              let envelope = try? JSONDecoder().decode(SyncCrypto.Envelope.self, from: JSONSerialization.data(withJSONObject: sealed))
        else { return nil }
        return try? device.open(envelope, context: context)
    }

    private static func open(_ row: [String: Any], _ device: SyncDevice) -> [String: Any] {
        let id = row["objectId"] as? String ?? ""
        let context = (row["revision"] as? Int).map { SyncCrypto.context("syncRuleset", id, $0) }
            ?? SyncCrypto.context(row["objectType"] as? String ?? "", id, row["operationType"] as? String ?? "")
        let content = open(row["payload"], device, context: context)
            .flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        return row.merging(["payload": content ?? unreadable]) { $1 }
    }

    private static func point(_ point: [String: Any], _ text: Data?, _ device: SyncDevice) -> Any? {
        let context = SyncCrypto.context("bookmarkRestorePoint", point["id"] as? String ?? "", "snapshot")
        guard let text, let sealed = try? JSONSerialization.jsonObject(with: text),
              var plain = open(sealed, device, context: context) else { return nil }
        if point["codec"] as? String == "deflate-raw" {
            // Foundation's zlib is the bare deflate stream.
            guard let inflated = try? (plain as NSData).decompressed(using: .zlib) else { return nil }
            plain = inflated as Data
        }
        guard let content = try? JSONSerialization.jsonObject(with: plain) as? [String: Any], content["v"] as? Int == 1
        else { return nil }
        return content
    }
}

/// Any JSON value, kept as it came.
private indirect enum JSONTree: Codable {
    case null, flag(Bool), number(Decimal), text(String), list([JSONTree]), object([String: JSONTree])

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let flag = try? value.decode(Bool.self) { self = .flag(flag) }
        else if let number = try? value.decode(Decimal.self) { self = .number(number) }
        else if let text = try? value.decode(String.self) { self = .text(text) }
        else if let list = try? value.decode([JSONTree].self) { self = .list(list) }
        else { self = .object(try value.decode([String: JSONTree].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .flag(let flag): try value.encode(flag)
        case .number(let number): try value.encode(number)
        case .text(let text): try value.encode(text)
        case .list(let list): try value.encode(list)
        case .object(let object): try value.encode(object)
        }
    }
}
#endif
