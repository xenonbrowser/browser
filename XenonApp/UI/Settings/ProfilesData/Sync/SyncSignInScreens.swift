#if XENON_FEATURE_SYNC
import AuthenticationServices
import SwiftUI
import VisionKit
import XenonCore

/// The system's passkey sheet and sign-in page, as an account asks for them.
@MainActor
struct SyncSignInScreens {
    let passkeys: AuthorizationController
    let pages: WebAuthenticationSession

    var signIn: SyncSignIn {
        SyncSignIn(passkey: { @MainActor options in
            let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: options.relyingParty)
            let request: ASAuthorizationRequest
            if let user = options.user {
                let creation = provider.createCredentialRegistrationRequest(challenge: options.challenge, name: user.name,
                                                                            userID: user.id)
                creation.excludedCredentials = options.credentials.map { .init(credentialID: $0) }
                request = creation
            } else {
                let assertion = provider.createCredentialAssertionRequest(challenge: options.challenge)
                assertion.allowedCredentials = options.credentials.map { .init(credentialID: $0) }
                request = assertion
            }
            do {
                switch try await passkeys.performRequest(request) {
                case .passkeyRegistration(let made):
                    guard let attestation = made.rawAttestationObject else { throw SyncProblem.passkeyUnavailable }
                    return SyncPasskeyCredential(id: made.credentialID, clientData: made.rawClientDataJSON,
                                                 proof: .created(attestation: attestation))
                case .passkeyAssertion(let used):
                    return SyncPasskeyCredential(id: used.credentialID, clientData: used.rawClientDataJSON,
                                                 proof: .signedIn(authenticatorData: used.rawAuthenticatorData,
                                                                  signature: used.signature, user: used.userID))
                default: throw SyncProblem.passkeyUnavailable
                }
            } catch let error as ASAuthorizationError {
                if error.code == .canceled { throw CancellationError() }
                throw SyncProblem.passkeyUnavailable
            }
        }, page: { @MainActor start, callback in
            do {
                return try await pages.authenticate(using: start, callback: .https(host: callback.host() ?? "", path: callback.path()),
                                                    preferredBrowserSession: .ephemeral, additionalHeaderFields: [:])
            } catch let error as ASWebAuthenticationSessionError {
                if error.code == .canceledLogin { throw CancellationError() }
                throw SyncProblem.signInPage("oauth_error")
            }
        })
    }
}

#if DEBUG || XENON_DEV
/// Stands in for the system's screens with the simulated service, whose people are made up.
@MainActor @Observable
final class SimulatedSignIn {
    private var answer: CheckedContinuation<String?, Never>?
    private(set) var isAsking = false

    func signIn(using preview: SyncPreview?) -> SyncSignIn {
        SyncSignIn(passkey: { options in
            try await (preview ?? .shared).signIn(as: await self.person()).passkey(options)
        }, page: { start, callback in
            try await (preview ?? .shared).signIn(as: await self.person()).page(start, callback)
        })
    }

    private func person() async -> String? {
        choose(nil)
        return await withCheckedContinuation {
            answer = $0
            isAsking = true
        }
    }

    func choose(_ person: String?) {
        isAsking = false
        answer?.resume(returning: person)
        answer = nil
    }
}

extension View {
    func simulatedSignIn(_ system: SimulatedSignIn) -> some View {
        alert("Simulated Sign-In", isPresented: Binding(get: { system.isAsking }, set: { if !$0 { system.choose(nil) } })) {
            Button("New Person") { system.choose(SyncPreview.person) }
            Button("Alex Rivera") { system.choose(SyncPreview.owner) }
            Button("Decline") { system.choose("declines") }
            Button("Cancel", role: .cancel) { system.choose(nil) }
        }
    }
}
#endif

/// Reads the code of a device that asks to join. Only where the device has a camera that can.
struct SyncScanner: UIViewControllerRepresentable {
    static var isSupported: Bool { DataScannerViewController.isSupported }
    let found: @MainActor (String) -> Void
    let failed: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        scanner.delegate = context.coordinator
        Task { do { try scanner.startScanning() } catch { failed() } }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) { scanner.stopScanning() }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private var found: (@MainActor (String) -> Void)?
        init(found: @escaping @MainActor (String) -> Void) { self.found = found }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in items {
                guard let text = code.payloadStringValue, text.hasPrefix("xenon-pair:") else { continue }
                found?(text)
                found = nil
            }
        }
    }
}
#endif
