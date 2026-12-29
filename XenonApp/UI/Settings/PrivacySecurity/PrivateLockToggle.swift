import SwiftUI
import XenonCore

struct PrivateLockToggle: View {
    enum Kind { case privateTabs, unrecordedSites, history }
    @Environment(BrowserStore.self) private var browser
    @AppStorage private var locks: Bool
    private let kind: Kind

    init(_ kind: Kind = .privateTabs) {
        self.kind = kind
        let key = switch kind {
        case .privateTabs: PrivacyController.privateLockKey
        case .unrecordedSites: PrivacyController.unrecordedSitesLockKey
        case .history: PrivacyController.historyLockKey
        }
        _locks = AppStorage(wrappedValue: false, key)
    }

    var body: some View {
        let title = switch kind {
        case .privateTabs: SettingsPage.Control.lockPrivateTabs + " with "
        case .unrecordedSites: "Lock with "
        case .history: SettingsPage.Control.lockHistory + " with "
        }
        Toggle(title + PrivateLock.method.name, isOn: Binding { locks } set: { on in
            Task {
                switch kind {
                case .privateTabs: await browser.privacy.setPrivateLock(on)
                case .unrecordedSites: await browser.privacy.setUnrecordedSitesLock(on)
                case .history: await browser.privacy.setHistoryLock(on)
                }
            }
        })
    }
}
