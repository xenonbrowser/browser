import Crypto
import CryptoExtras
import Foundation
import Network
import Security
import SwiftASN1
import X509

/// What the Connection panel shows about one certificate, read from its DER encoding.
public struct CertificateSummary: Sendable, Hashable, Identifiable {
    /// A distinguished name's common name and organisation, either of which a certificate may leave out.
    public struct Name: Sendable, Hashable {
        public let commonName: String?
        public let organization: String?

        /// The common name, or the organisation for a certificate without one.
        public var title: String? { commonName ?? organization }
        /// The common name followed by its organisation, so an authority's terse name still says who it is.
        public var summary: String? {
            guard let commonName, let organization, organization != commonName else { return title }
            return "\(commonName) (\(organization))"
        }
    }

    public let subject: Name
    public let issuer: Name
    public let notBefore: Date
    public let notAfter: Date
    /// DNS names and IP literals, in the order they appear in Subject Alternative Names.
    public let dnsNames: [String]
    /// Upper-case hex bytes separated by colons, as browsers show a serial number.
    public let serialNumber: String
    public let publicKeyAlgorithm: String
    public let publicKeySize: Int
    public let signatureAlgorithm: String
    public let sha256Fingerprint: String
    public let sha1Fingerprint: String
    public let pem: String

    public var id: String { sha256Fingerprint }

    /// Nil when `der` is not a certificate X509 can read, including one with an unknown key type.
    public init?(der: Data) {
        let bytes = [UInt8](der)
        guard let certificate = try? Certificate(derEncoded: bytes) else { return nil }
        subject = Name(certificate.subject)
        issuer = Name(certificate.issuer)
        notBefore = certificate.notValidBefore
        notAfter = certificate.notValidAfter
        dnsNames = ((try? certificate.extensions.subjectAlternativeNames) ?? nil)?.compactMap {
            switch $0 {
            case .dnsName(let name): return name
            case .ipAddress(let address):
                switch address.bytes.count {
                case 4: return IPv4Address(Data(address.bytes))?.debugDescription
                case 16: return IPv6Address(Data(address.bytes))?.debugDescription
                default: return nil
                }
            default: return nil
            }
        } ?? []
        serialNumber = Self.hex(certificate.serialNumber.bytes)
        (publicKeyAlgorithm, publicKeySize) = Self.describe(certificate.publicKey)
        signatureAlgorithm = Self.describe(certificate.signatureAlgorithm)
        sha256Fingerprint = Self.hex(SHA256.hash(data: bytes))
        sha1Fingerprint = Self.hex(Insecure.SHA1.hash(data: bytes))
        pem = PEMDocument(type: "CERTIFICATE", derBytes: bytes).pemString
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    private static func describe(_ key: Certificate.PublicKey) -> (String, Int) {
        if P256.Signing.PublicKey(key) != nil { return ("ECDSA P-256", 256) }
        if P384.Signing.PublicKey(key) != nil { return ("ECDSA P-384", 384) }
        if P521.Signing.PublicKey(key) != nil { return ("ECDSA P-521", 521) }
        if let rsa = _RSA.Signing.PublicKey(key) { return ("RSA", rsa.keySizeInBits) }
        if Curve25519.Signing.PublicKey(key) != nil { return ("Ed25519", 256) }
        return (String(describing: key), 0)
    }

    private static func describe(_ algorithm: Certificate.SignatureAlgorithm) -> String {
        switch algorithm {
        case .ecdsaWithSHA256: "ECDSA with SHA-256"
        case .ecdsaWithSHA384: "ECDSA with SHA-384"
        case .ecdsaWithSHA512: "ECDSA with SHA-512"
        case .sha1WithRSAEncryption: "RSA with SHA-1"
        case .sha256WithRSAEncryption: "RSA with SHA-256"
        case .sha384WithRSAEncryption: "RSA with SHA-384"
        case .sha512WithRSAEncryption: "RSA with SHA-512"
        case .ed25519: "Ed25519"
        default: String(describing: algorithm)
        }
    }
}

private extension CertificateSummary.Name {
    init(_ name: DistinguishedName) {
        func first(_ type: ASN1ObjectIdentifier) -> String? {
            name.lazy.flatMap { $0 }.first { $0.type == type }.flatMap { String($0.value) }
        }
        self.init(commonName: first(.RDNAttributeType.commonName),
                  organization: first(.RDNAttributeType.organizationName))
    }
}

/// The certificates a page was served with, leaf first, and whether the system trusts them.
public struct ServerCertificates: Sendable, Equatable {
    public let chain: [CertificateSummary]
    /// Nil when the system trusts the chain for the page's host; otherwise the reason it does not.
    public let trustError: String?

    /// Evaluates a copy of a page's trust, so WebKit's own object is never changed. It is synchronous and may
    /// take a while, so run it off the main actor. Nil when the trust holds a certificate Xenon cannot read.
    public static func evaluate(_ served: SecTrust) -> ServerCertificates? {
        guard let certificates = SecTrustCopyCertificateChain(served) as? [SecCertificate], !certificates.isEmpty
        else { return nil }
        // A certificate left out would shift the chain and name another as the site's, so all of it reads or none.
        let chain = certificates.compactMap { CertificateSummary(der: SecCertificateCopyData($0) as Data) }
        guard chain.count == certificates.count else { return nil }
        var policies: CFArray?
        SecTrustCopyPolicies(served, &policies)
        var copy: SecTrust?
        var trustError: String? = "The certificate could not be checked."
        if SecTrustCreateWithCertificates(certificates as CFArray, policies, &copy) == errSecSuccess, let copy {
            // WebKit already fetched what the chain needed; checking it again never waits on the network.
            SecTrustSetNetworkFetchAllowed(copy, false)
            var error: CFError?
            trustError = SecTrustEvaluateWithError(copy, &error) ? nil
                : error.map { CFErrorCopyDescription($0) as String } ?? "The certificate is not trusted."
        }
        return ServerCertificates(chain: chain, trustError: trustError)
    }
}

public extension Sequence<UInt8> {
    /// Two lowercase hex digits for each byte, as digests and tokens are written.
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
