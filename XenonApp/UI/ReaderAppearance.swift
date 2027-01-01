import SwiftUI
import XenonCore

/// The paper and ink belong to the article. The controls keep the current browser palette.
struct ReaderAppearance: View {
    enum Paper: String, CaseIterable {
        case auto, white, sepia, black, rose, lavender, sky, sage

        var colors: (paper: Int, ink: Int)? {
            switch self {
            case .auto: nil
            case .white: (0xffffff, 0x202124)
            case .sepia: (0xf7ecd6, 0x483621)
            case .black: (0x090909, 0xeeeeee)
            case .rose: (0xfbe7e8, 0x442931)
            case .lavender: (0xeee8fa, 0x332b47)
            case .sky: (0xe4f1fc, 0x21384a)
            case .sage: (0xe4f0e4, 0x243d30)
            }
        }

        func sample(motion: Animation?, article: Bool = false, font: Font? = nil) -> some View {
            let headline = Text("Along the winter tide").font(font?.bold() ?? .system(.title2, design: .serif, weight: .bold))
            let story = Text("Low tide leaves ribbons of silver in the sand.").font(font ?? .system(.body, design: .serif))
            return Group {
                if article { Text("\(headline)\n\(story)").lineSpacing(4) } else { headline }
            }
            .foregroundStyle(colors.map { Color(uiColor: XenonTheme.rgb($0.ink)) } ?? Color(uiColor: .label))
            .frame(maxWidth: .infinity)
            .padding(12)
            .background(colors.map { Color(uiColor: XenonTheme.rgb($0.paper)) } ?? Color(uiColor: .systemBackground),
                        in: .rect(cornerRadius: 12))
            .animation(motion, value: self)
        }
    }

    enum Face: String, CaseIterable {
        case serif = "New York", sans = "San Francisco", georgia = "Georgia", charter = "Charter", mono = "Mono"

        var css: String {
            switch self {
            case .serif: "ui-serif, Georgia, serif"
            case .sans: "system-ui, sans-serif"
            case .georgia: "Georgia, serif"
            case .charter: "Charter, serif"
            case .mono: "ui-monospace, monospace"
            }
        }
    }

    private static let paperKey = "xenon.reader.theme"
    private static let faceKey = "xenon.reader.font"
    private static let scaleKey = "xenon.reader.scale"
    private static let sizes = 75...200

    // Keep the original preset values distinct from installed families with the same name.
    private static let familyPrefix = "family:"

    struct Selection: Equatable {
        let paper: Paper
        let font: String?
        let scale: Int

        @MainActor init(_ defaults: UserDefaults) {
            paper = defaults.string(forKey: paperKey).flatMap(Paper.init(rawValue:)) ?? .auto
            font = defaults.string(forKey: faceKey)
            let percent = defaults.integer(forKey: scaleKey)
            scale = sizes.contains(percent) ? percent : 100
        }
    }

    static func installedFamily(in defaults: UserDefaults) -> String? {
        guard let choice = defaults.string(forKey: faceKey), choice.hasPrefix(familyPrefix) else { return nil }
        let family = String(choice.dropFirst(familyPrefix.count))
        return family.isEmpty ? nil : family
    }

    static func preferences(_ defaults: UserDefaults, traits: UITraitCollection, family: String?) -> [String: Any] {
        let selection = Selection(defaults)
        let face = selection.font.flatMap(Face.init(rawValue:)) ?? .serif
        let base = UIFontMetrics(forTextStyle: .body).scaledValue(for: 19, compatibleWith: traits)
        var values: [String: Any] = ["face": face.css, "size": base * CGFloat(selection.scale) / 100]
        if let family, family == installedFamily(in: defaults) { values["family"] = family }
        if let colors = selection.paper.colors {
            values["paper"] = String(format: "#%06x", colors.paper)
            values["ink"] = String(format: "#%06x", colors.ink)
        }
        return values
    }

    @AppStorage(faceKey) private var face = Face.serif.rawValue
    @Environment(BrowserStore.self) private var browser
    @State private var choosingFont = false
    @AppStorage(scaleKey) private var scale = 100
    @Environment(\.browserAnimation) private var motion
    @AppStorage(paperKey) private var paper = Paper.auto
    @ScaledMetric(relativeTo: .body) private var sampleSize: CGFloat = 19
    @State private var availableFamily: String?
    private let articleFamily: String?
    private let hide: (() -> Void)?

    init(family: String? = nil, hide: (() -> Void)? = nil) {
        articleFamily = family
        self.hide = hide
    }

    private var family: String? { hide == nil ? availableFamily : articleFamily }

    private var sampleFont: Font {
        let size = sampleSize * CGFloat(scale) / 100
        if let family { return .custom(family, fixedSize: size) }
        switch preset {
        case .serif: return .system(size: size, design: .serif)
        case .sans: return .system(size: size)
        case .mono: return .system(size: size, design: .monospaced)
        case .georgia, .charter: return .custom(preset.rawValue, fixedSize: size)
        }
    }

    private var preset: Face { Face(rawValue: face) ?? .serif }
    private var fontName: String { family ?? preset.rawValue }

    var body: some View {
        Group {
            if hide != nil {
                BrowserPopover { controls.padding(16) }
            } else {
                controls
                    .buttonStyle(.borderless)
                    .task(id: face) {
                        availableFamily = nil
                        guard let name = Self.installedFamily(in: browser.profile.defaults),
                              await InstalledFontPicker.available(name), !Task.isCancelled else { return }
                        availableFamily = name
                    }
            }
        }
        .sheet(isPresented: $choosingFont) {
            InstalledFontPicker { name in
                let choice = Self.familyPrefix + name
                guard face != choice else { return }
                face = choice
                browser.haptics.play(.tap)
            }
            .nestedSheet()
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if hide == nil {
                paper.sample(motion: motion, article: true, font: sampleFont)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
            HStack {
                Menu {
                    Picker("Font", selection: Binding {
                        family.map { Self.familyPrefix + $0 } ?? preset.rawValue
                    } set: { face = $0 }) {
                        ForEach(Face.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                        if let family { Text(family).tag(Self.familyPrefix + family) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 4) {
                        Text(fontName).lineLimit(1).truncationMode(.tail)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Font")
                .accessibilityValue(fontName)
                .help("Font")
                .animation(motion, value: fontName)
                BrowserControl(title: "Installed Fonts", symbol: "textformat", feedback: .actionOwned) {
                    choosingFont = true
                }
                .accessibilityValue(family ?? "")
                if let hide {
                    BrowserControl(title: "Hide Reader", symbol: "doc.plaintext", feedback: .actionOwned, action: hide)
                }
            }
            Divider()
            PaperPicker()
            Divider()
            HStack {
                BrowserControl(title: "Decrease text size", symbol: "textformat.size.smaller") { scale -= 5 }
                    .disabled(scale <= Self.sizes.lowerBound)
                Spacer()
                Text("\(scale)%").monospacedDigit().contentTransition(.numericText())
                    .animation(motion, value: scale)
                Spacer()
                BrowserControl(title: "Increase text size", symbol: "textformat.size.larger") { scale += 5 }
                    .disabled(scale >= Self.sizes.upperBound)
            }
        }
    }

    struct PaperPicker: View {
        @AppStorage(ReaderAppearance.paperKey) private var paper = Paper.auto
        @Environment(BrowserStore.self) private var browser
        @Environment(\.browserAnimation) private var motion
        var showsSample = false

        var body: some View {
            if showsSample {
                paper.sample(motion: motion).accessibilityHidden(true)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4)) {
                ForEach(Paper.allCases, id: \.self) { option in
                    AppearanceChoice(title: option.rawValue.capitalized, selected: paper == option,
                                     locked: false, tipTier: nil, compact: true, choose: {
                        guard paper != option else { return }
                        paper = option
                        browser.haptics.play(.tap)
                    }) {
                        if let colors = option.colors {
                            Circle().fill(Color(uiColor: XenonTheme.rgb(colors.paper)))
                                .overlay(Circle().stroke(.secondary.opacity(0.4)))
                        } else {
                            Image(systemName: "circle.lefthalf.filled").font(.largeTitle)
                                .opacity(paper == .auto ? 0.25 : 1)
                        }
                    }
                    .foregroundStyle(option == .black ? Color.white : option == .auto ? Color.primary : Color.black)
                    .help(option.rawValue.capitalized)
                }
            }
        }
    }
}

/// System selection includes provider fonts that iOS omits from the enumerable family list.
struct InstalledFontPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let select: (String) -> Void

    nonisolated static func available(_ name: String) async -> Bool {
        await Task.detached {
            if UIFont.familyNames.contains(name) { return true }
            let descriptor = UIFontDescriptor(fontAttributes: [.family: name])
            return UIFont(descriptor: descriptor, size: 17).familyName == name
        }.value
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIFontPickerViewController {
        let picker = UIFontPickerViewController(configuration: UIFontPickerViewController.Configuration())
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIFontPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIFontPickerViewControllerDelegate {
        private let owner: InstalledFontPicker

        init(_ owner: InstalledFontPicker) { self.owner = owner }

        func fontPickerViewControllerDidCancel(_ viewController: UIFontPickerViewController) {
            owner.dismiss()
        }

        func fontPickerViewControllerDidPickFont(_ viewController: UIFontPickerViewController) {
            defer { owner.dismiss() }
            guard let descriptor = viewController.selectedFontDescriptor else { return }
            owner.select(UIFont(descriptor: descriptor, size: 17).familyName)
        }
    }
}
