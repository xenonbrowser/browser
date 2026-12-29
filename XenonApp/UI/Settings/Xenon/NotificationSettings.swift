import SwiftUI
import XenonCore

/// Settings and What’s New edit the same duration.
struct BannerDurationPicker: View {
    @AppStorage(NoticeKind.durationKey) private var seconds = NoticeKind.defaultSeconds

    var body: some View {
        Picker(NoticeKind.durationTitle, selection: $seconds) {
            Self.options
        }
        .accessibilityIdentifier(NoticeKind.durationTitle)
        .accessibilityValue("\(seconds) seconds")
    }

    static var options: some View {
        ForEach(NoticeKind.durations, id: \.self) { Text("\($0) seconds").tag($0) }
    }
}

struct NotificationSettings: View {
    var following = false
    var focus: String?

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section("System Notifications") {
                    SystemAlertToggle(reports: false)
                    if following { SettingsPage.notifications.childLinks }
                }
                Section {
                    BannerDurationPicker()
                        .settingHelp(NoticeKind.durationTitle, picker: true,
                                     "Banners set to Default use this duration. Keep leaves a banner on screen until you dismiss it or its task ends.")
                }
                ForEach(NoticeKind.Group.allCases, id: \.self) { group in
                    Section(group.rawValue) {
                        ForEach(NoticeKind.allCases.filter { $0.bannerGroup == group }) { kind in
                            NotificationRow(kind: kind).id(kind)
                        }
                    }
                }
            }
            .onAppear {
                if let kind = NoticeKind.allCases.first(where: { $0.title == focus && $0.bannerGroup != nil }) {
                    proxy.scrollTo(kind, anchor: .center)
                }
            }
        }
    }
}

struct NotificationRow: View {
    let kind: NoticeKind
    @AppStorage private var enabled: Bool
    @AppStorage private var seconds: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    init(kind: NoticeKind) {
        self.kind = kind
        _enabled = AppStorage(wrappedValue: true, kind.key)
        _seconds = AppStorage(wrappedValue: kind.initialDuration, kind.durationKey)
    }

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                  : AnyLayout(HStackLayout())
        layout {
            if kind == .popUps {
                SettingHelpLabel(title: kind.title, explanation: "Turning this off hides the banner. Xenon still blocks pop-ups. Tap the connection icon in the address bar to see them.")
            } else {
                Text(kind.title).accessibilityHidden(true)
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            HStack {
                if enabled {
                    Picker("\(kind.title) duration", selection: $seconds) {
                        Text("Default").tag(0)
                        BannerDurationPicker.options
                        Text("Keep").tag(-1)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
                Toggle(kind.title, isOn: $enabled)
                    .labelsHidden()
                    .accessibilityIdentifier(kind.title)
            }
        }
    }
}
