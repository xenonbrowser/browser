import SwiftUI
import WebKit
import XenonCore

/// SecTrust is safe to read from any thread; Security serialises access to it.
private struct ServedTrust: @unchecked Sendable { let trust: SecTrust }

extension BrowserTab {
    /// The certificates for the page on screen, evaluated and parsed in a detached task. Nil for a page without
    /// TLS, for one that has not arrived (WebKit still holds the trust of the page it replaces), and for a page the
    /// tab has left by the time they are ready.
    func serverCertificates() async -> ServerCertificates? {
        let document = documents
        guard connection.hasCertificate, let trust = loadedWebView?.serverTrust else { return nil }
        let served = ServedTrust(trust: trust)
        let result = await Task.detached(priority: .userInitiated) { ServerCertificates.evaluate(served.trust) }.value
        return documents == document ? result : nil
    }

    /// The tab's own data store, a private tab's included. Nil before the tab has a page.
    private var dataStore: WKWebsiteDataStore? { loadedWebView?.configuration.websiteDataStore }

    fileprivate struct SiteDataPage: Equatable {
        let tab: UUID
        let document: Int
        let host: String?
    }

    /// A load handler can still write cookies after commit. Take the panel's one automatic
    /// reading when loading ends, independently of changes to the certificate.
    fileprivate var siteDataPage: SiteDataPage? {
        guard !isLoading else { return nil }
        return SiteDataPage(tab: id, document: documents, host: shownAddress?.host(percentEncoded: false))
    }

    /// Nil while loading or if the tab leaves the page during the read.
    func siteDataRecords() async -> [WKWebsiteDataRecord]? {
        guard let page = siteDataPage else { return nil }
        guard let host = page.host, let store = dataStore else { return [] }
        let records = await store.records().filter { host.isHost(within: $0.displayName) }
        return siteDataPage == page ? records : nil
    }

    @discardableResult
    func removeSiteData(_ records: [WKWebsiteDataRecord]) async -> Bool {
        guard let dataStore, !records.isEmpty else { return false }
        await dataStore.remove(records)
        return true
    }
}

/// Whether the page's connection is secure, its certificates, its site data and the ways to its tools and Website Settings.
/// The lock in the address field and the page menu's Connection item both open it.
struct ConnectionPanel<Tools: View>: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.showSheet) private var showSheet
    @ObservedObject var tab: BrowserTab
    @ViewBuilder let pageTools: () -> Tools
    @State private var certificates: ServerCertificates?
    @State private var checkedCertificates = false
    @State private var siteData: [WKWebsiteDataRecord]?
    @State private var removing = false
    /// Run once the panel has gone, so the next sheet does not meet it on the way out.
    @State private var afterDismissal: (() -> Void)?

    var body: some View {
        let connection = tab.connection
        NavigationStack(path: $tab.connectionPath) {
            Form {
                Section {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(connection.title).font(.headline)
                            Text(connection.detail).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: connection.symbol)
                            .foregroundStyle(connection == .https ? AnyShapeStyle(.tint) : AnyShapeStyle(.orange))
                    }
                    .accessibilityElement(children: .combine)
                } header: {
                    Text(tab.displayHost ?? "")
                }
                if tab.popUps.blockedPopUps.count > 0 {
                    Section {
                        NavigationLink(value: BrowserTab.ConnectionPage.blockedPopUps) {
                            LabeledContent {
                                Text(tab.popUps.blockedPopUps.count.formatted()).contentTransition(.numericText())
                            } label: {
                                Label("Blocked Pop-ups", systemImage: "rectangle.on.rectangle")
                            }
                        }
                        .accessibilityLabel("Blocked Pop-ups")
                        .accessibilityValue(tab.popUps.blockedPopUps.count.formatted())
                    }
                }
                if tab.url != nil {
                    Section {
                        // On iOS 18 a menu in a form row never opens unless it is in a group.
                        ControlGroup {
                            Menu {
                                pageTools().buttonStyle(PanelToolStyle(run: leave))
                            } label: {
                                Label(PageMenuItem.pageTools.title, systemImage: PageMenuItem.pageTools.moreSymbol)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(.rect)
                            }
                            .menuOrder(.fixed)
                        }
                    }
                }
                if connection.hasCertificate { certificateSection }
                Section { siteDataRows }
                Section {
                    Button {
                        leave { showSheet(.shields, tab) }
                    } label: {
                        Label("Website Settings", systemImage: "globe")
                    }
                }
            }
            .settingsPage("Connection")
            // The banner can take the user straight to the same page as the Connection row.
            .navigationDestination(for: BrowserTab.ConnectionPage.self) { page in
                switch page {
                case .blockedPopUps: blockedPopUpList
                }
            }
            .animation(motion, value: tab.popUps.blockedPopUps.count)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    BrowserControl(dismissing: "Close") { dismiss() }
                }
            }
        }
        .environmentObject(tab)
        // A page has no trust of its own until it commits, so look again at commit, at the end of loading and when its
        // security changes.
        .task(id: PageState(url: tab.shownAddress, committed: tab.committed, isLoading: tab.isLoading, connection: connection)) {
            let checked = await tab.serverCertificates()
            guard !Task.isCancelled else { return }
            // Until the new page commits, the last page is still on screen and its certificate still describes it.
            if checked != nil || tab.committed || !tab.isLoading { certificates = checked }
            checkedCertificates = !tab.isLoading
        }
        .task(id: tab.siteDataPage) {
            siteData = nil
            let records = await tab.siteDataRecords()
            if !Task.isCancelled { siteData = records }
        }
        // The moment a new page commits, the last page's certificate no longer describes what is on screen.
        .onChange(of: tab.committed) { _, committed in
            if committed {
                certificates = nil
                checkedCertificates = false
            }
        }
        .onDisappear {
            tab.connectionPath = []
            let next = afterDismissal
            afterDismissal = nil
            next?()
        }
    }

    private func leave(then action: @escaping () -> Void) {
        afterDismissal = action
        dismiss()
    }

    private var blockedPopUpList: some View {
        Form {
            Section {
                ForEach(tab.popUps.blockedPopUps.recent, id: \.id) { item in
                    LibraryRow(title: Text(item.url.host ?? ""), detail: item.url.path.isEmpty ? "/" : item.url.path,
                               symbol: "arrow.up.forward.square") {
                        leave {
                            Task {
                                if await tab.popUps.openPopUp(item.id) { browser.haptics.play(.open) }
                            }
                        }
                    }
                }
            } footer: {
                if tab.popUps.blockedPopUps.count > tab.popUps.blockedPopUps.recent.count {
                    Text("Showing the most recent \(tab.popUps.blockedPopUps.recent.count) pop-ups.")
                }
            }
        }
        .settingsPage("Blocked Pop-ups")
        .animation(motion, value: tab.popUps.blockedPopUps.count)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                BrowserControl(dismissing: "Close") { dismiss() }
            }
        }
    }

    private struct PageState: Hashable {
        let url: URL?
        let committed: Bool
        let isLoading: Bool
        let connection: BrowserTab.Connection
    }

    @ViewBuilder private var certificateSection: some View {
        Section("Certificate") {
            if let certificates, let leaf = certificates.chain.first {
                Label(certificates.trustError ?? "Certificate is valid",
                      systemImage: certificates.trustError == nil ? "checkmark.seal" : "exclamationmark.triangle")
                    .foregroundStyle(certificates.trustError == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.red))
                LabeledContent("Issued to", value: leaf.subject.summary ?? "Not named")
                LabeledContent("Issued by", value: leaf.issuer.summary ?? "Not named")
                LabeledContent("Valid until", value: leaf.notAfter.formatted(date: .abbreviated, time: .omitted))
                NavigationLink("Certificate Chain") { CertificateChain(chain: certificates.chain) }
            } else if checkedCertificates {
                Text("This page’s certificate is not available.").foregroundStyle(.secondary)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private var siteDataRows: some View {
        let count = siteData?.count
        LabeledContent("Cookies and site data") {
            if let count {
                Text(count == 0 ? "None" : count == 1 ? "1 site" : "\(count) sites")
            } else {
                ProgressView()
            }
        }
        Button("Remove Cookies and Site Data", systemImage: "trash", role: .destructive) {
            guard !removing, let records = siteData, let origin = tab.siteDataPage else { return }
            removing = true
            Task {
                defer { removing = false }
                let removed = await tab.removeSiteData(records)
                if removed, !tab.isPrivate { browser.profile.forgetTabHistories(of: records) }
                if tab.siteDataPage == origin, let remaining = await tab.siteDataRecords() {
                    siteData = remaining
                }
                if removed { browser.haptics.play(.discard) }
            }
        }
        .disabled((count ?? 0) == 0 || removing)
    }
}

/// Hands every choice of the panel's menu to `run`, so no tool can start before the panel has gone.
private struct PanelToolStyle: PrimitiveButtonStyle {
    let run: (@escaping () -> Void) -> Void

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            run(configuration.trigger)
        } label: {
            configuration.label
        }
    }
}

/// The page's certificates in the order the site sent them, from its own to the authority that vouches for it.
private struct CertificateChain: View {
    let chain: [CertificateSummary]

    var body: some View {
        Form {
            Section {
                ForEach(chain) { certificate in
                    NavigationLink {
                        CertificateDetail(certificate: certificate)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(certificate.subject.title ?? "Not named")
                            Text("Issued by \(certificate.issuer.title ?? "an unnamed authority")")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                Text("The site’s own certificate comes first. Each one below it vouches for the one above.")
            }
        }
        .settingsPage("Certificate Chain")
    }
}

/// Everything Xenon reads from one certificate, with its fingerprints and PEM text to copy or share.
private struct CertificateDetail: View {
    let certificate: CertificateSummary

    var body: some View {
        Form {
            names("Issued To", certificate.subject)
            names("Issued By", certificate.issuer)
            Section("Validity") {
                LabeledContent("Valid from", value: certificate.notBefore.formatted(date: .long, time: .shortened))
                LabeledContent("Valid until", value: certificate.notAfter.formatted(date: .long, time: .shortened))
            }
            if !certificate.dnsNames.isEmpty {
                Section("Names Covered") {
                    ForEach(certificate.dnsNames, id: \.self) { Text($0) }
                }
            }
            Section("Details") {
                ExportableValue(title: "Serial number", value: certificate.serialNumber)
                LabeledContent("Public key", value: certificate.publicKeySize == 0 ? certificate.publicKeyAlgorithm
                               : "\(certificate.publicKeyAlgorithm), \(certificate.publicKeySize) bits")
                LabeledContent("Signature", value: certificate.signatureAlgorithm)
            }
            Section("Fingerprints") {
                ExportableValue(title: "SHA-256", value: certificate.sha256Fingerprint)
                ExportableValue(title: "SHA-1", value: certificate.sha1Fingerprint)
            }
            Section("PEM") {
                ExportableValue(title: "Certificate", value: certificate.pem, lines: 4)
            }
        }
        .settingsPage(certificate.subject.title ?? "Certificate")
    }

    @ViewBuilder private func names(_ title: String, _ name: CertificateSummary.Name) -> some View {
        Section(title) {
            LabeledContent("Common name", value: name.commonName ?? "Not named")
            if let organization = name.organization { LabeledContent("Organization", value: organization) }
        }
    }
}

/// A long value in monospaced text, with icon buttons that copy and share it.
private struct ExportableValue: View {
    @EnvironmentObject private var tab: BrowserTab
    let title: String
    let value: String
    var lines: Int?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                let field = Text(value).font(.footnote.monospaced()).lineLimit(lines)
                // The system selection menu would bypass the private Copy action.
                if tab.isPrivate { field } else { field.textSelection(.enabled) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            BrowserControl(title: "Copy \(title)", symbol: "doc.on.doc") {
                UIPasteboard.general.copyText(value, isPrivate: tab.isPrivate)
            }
            ShareLink(item: value) {
                Label("Share \(title)", systemImage: "square.and.arrow.up")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(BrowserIconButtonStyle())
            .help("Share \(title)")
        }
        .buttonStyle(.borderless)
    }
}
