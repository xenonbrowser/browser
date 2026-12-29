import LocalAuthentication
import SwiftUI
import XenonCore

/// Covers protected content until the device owner unlocks it.
struct PrivateLock: View {
    @Environment(\.privateBrowserTheme) private var privateTheme
    @Environment(\.browserTheme) private var currentTheme
    var title = "Private Browsing Is Locked"
    var unlock: (() async -> Void)?
    private var theme: XenonTheme { unlock == nil ? privateTheme : currentTheme }
    @Environment(BrowserStore.self) private var browser
    /// The way out to the other tabs, where the lock covers a page and its controls.
    var showTabs: (() -> Void)?
    var margins = EdgeInsets()
    var showsProfileMenu = false

    /// What the device asks with, for the setting's name and the unlock button.
    private static let probe = AsyncResource<(name: String, symbol: String)>()
    static var method: (name: String, symbol: String) { probe.current ?? ("Passcode", "lock.open") }

    static func refreshMethod() {
        probe.loadDetached {
            let context = LAContext()
            _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
            switch context.biometryType {
            case .touchID: return ("Touch ID", "touchid")
            case .faceID: return ("Face ID", "faceid")
            case .opticID: return ("Optic ID", "opticid")
            default: return ("Passcode", "lock.open")
            }
        }
    }

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "lock")
        } actions: {
            HStack(spacing: 16) {
                BrowserControl(title: "Unlock with " + Self.method.name, symbol: Self.method.symbol, feedback: .silent) {
                    Task {
                        if let unlock { await unlock() } else { await browser.privacy.unlockPrivate() }
                    }
                }
                .frame(width: 52, height: 52)
                .floatingBrowserControl()
                if let showTabs {
                    BrowserControl(title: ToolbarButton.tabs.title, symbol: ToolbarButton.tabs.symbol, action: showTabs)
                        .frame(width: 52, height: 52)
                        .floatingBrowserControl()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(margins)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showsProfileMenu { ProfileMenu().padding() }
        }
        .background { theme.settingsCanvas }
        .browserPalette(theme)
    }
}
