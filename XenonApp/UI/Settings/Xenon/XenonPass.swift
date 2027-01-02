import StoreKit
import SwiftUI
import XenonCore

/// The two faces share a size, so flipping a pass never moves the rest of About.
struct XenonPass: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var flipped = false
    @State private var totals: BrowsingTotals.Summary?
    @State private var acquired: Date?
    // A local nickname for this profile, independent of any account or device identifier.
    @AppStorage("xenon.about.callsign") private var callsign = ""
    let fromPrivate: Bool

    @Environment(\.colorScheme) private var scheme
    @State private var cardSize = CGSize.zero
    @State private var share: PassShare?
    @State private var renderFailed = false

    private static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    private static let website = URL(string: "https://xenonbrowser.com/")!
    private var visible: Bool { !fromPrivate && !browser.privacy.historyLocked && browser.profile.countsTotals }

    var body: some View {
        PassTurn(progress: flipped ? 1 : 0, front: face(front, reverse: false), back: face(back, reverse: true))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { cardSize = $0 }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .sheet(item: $share) { sheet in sheet.nestedSheet() }
            .alert("Couldn’t create the pass image", isPresented: $renderFailed) {
                Button("OK", role: .cancel) {}
            }
            .onChange(of: visible) { _, allowed in
                if !allowed { share = nil }
            }
            .task(id: visible ? browser.profile.totalsRevision : nil) {
                totals = nil
                guard visible else { return }
                if callsign.isEmpty {
                    let name = ["Orion", "Vega", "Luna", "Nova", "Lyra", "Cosmo", "Atlas", "Sirius"].randomElement() ?? "Nova"
                    callsign = "\(name) · \(Int.random(in: 1000...9999))"
                }
                totals = await browser.profile.browsingSummary()
            }
            .task {
                #if !XENON_DEV
                if !fromPrivate, let result = try? await AppTransaction.shared,
                   case .verified(let purchase) = result, purchase.environment == .production,
                   purchase.bundleID == Bundle.main.bundleIdentifier {
                    acquired = purchase.originalPurchaseDate
                }
                #endif
            }
    }

    /// Keep each control on its own face, outside the artwork that gets exported.
    private func face(_ artwork: some View, reverse: Bool) -> some View {
        Button(action: browser.haptics.action {
            withAnimation(motion?.speed(0.58)) { flipped.toggle() }
        }) {
            artwork
                .contentShape(Rectangle())
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(theme.tint)
                        .frame(width: 44, height: 44)
                        .padding(4)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(reverse ? "Show version information" : "Turn over to see your Xenon Pass")
        .help("Flip Xenon Pass")
        .overlay(alignment: .bottomLeading) {
            if reverse, visible, totals != nil {
                BrowserControl(title: "Share Xenon Pass image and website", symbol: "square.and.arrow.up", action: shareCard)
                    .foregroundStyle(theme.tint)
                    .padding(4)
            }
        }
        .privacySensitive(reverse)
    }

    private var front: some View {
        VStack(spacing: 0) {
            theme.headerMark(size: 86)
                .frame(maxWidth: .infinity, minHeight: 152, maxHeight: .infinity)
                .background { theme.horizon(markSize: 86) }
            VStack(spacing: 6) {
                Text("Xenon Browser")
                    .font(.system(.title, design: .rounded, weight: .heavy))
                Text("Version \(BrowserStore.version)" + (Self.build.map { " · Build " + $0 } ?? ""))
                    .font(.subheadline.monospacedDigit()).foregroundStyle(theme.ink.opacity(0.76))
            }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 38)
            .padding(.bottom, 22)
        }
        .foregroundStyle(theme.ink)
        .background(theme.canvas)
    }

    private var back: some View {
        VStack(spacing: 0) {
            masthead
            if fromPrivate {
                unavailable("Open About outside Private Browsing to see your stats.")
            } else if browser.privacy.historyLocked {
                unavailable("Unlock History to see your stats.")
            } else if !browser.profile.countsTotals {
                unavailable("\(SettingsPage.Control.browsingTotals) is off.")
            } else if let totals {
                metrics(totals)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 90)
            }
            Divider().padding(.horizontal, 20)
            Text(verbatim: Self.website.host() ?? "")
                .font(.system(.footnote, design: .rounded, weight: .semibold))
                .foregroundStyle(theme.tint)
                .lineLimit(1).minimumScaleFactor(0.7)
                .padding(.horizontal, 52)
                .frame(minHeight: 52)
        }
        .foregroundStyle(theme.ink)
        .background(theme.canvas)
    }

    private var masthead: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(SettingsPage.Control.pass.uppercased())
                .font(.caption.bold()).tracking(2).foregroundStyle(theme.tint)
            if visible {
                Text(callsign)
                    .font(.system(.title, design: .rounded, weight: .heavy))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                if let date = acquired ?? totals?.first {
                    Text((acquired == nil ? "Stats since " : "First download · ") + date.formatted(date: .abbreviated, time: .omitted))
                        .font(.footnote.weight(.medium)).foregroundStyle(theme.ink.opacity(0.8))
                }
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.leading, 20)
        .padding(.trailing, typeSize.isAccessibilitySize ? 16 : 100)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .leading)
        .background {
            GeometryReader { proxy in
                let width = proxy.size.width
                let mark = min(70, width * 0.18)
                theme.horizon(markSize: mark)
                    .overlay { theme.headerMark(size: mark) }
                    .frame(width: width * 0.7, height: proxy.size.height)
                    .position(x: width * 0.79, y: proxy.size.height / 2)
                    .frame(width: width, height: proxy.size.height)
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0.44),
                                                 .init(color: .black, location: 0.71)],
                                         startPoint: .leading, endPoint: .trailing))
                    .opacity(typeSize.isAccessibilitySize ? 0.14 : 1)
            }
        }
    }

    private func unavailable(_ reason: String) -> some View {
        Text(reason)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, minHeight: 90, maxHeight: .infinity)
    }

    /// Eager cells give both the sheet and ImageRenderer the same intrinsic measurements.
    private func metrics(_ totals: BrowsingTotals.Summary) -> some View {
        let days = stat(totals.days, "Active days", "sun.max")
        let pages = stat(totals.pages, "Pages visited", "globe")
        let tabs = stat(totals.tabs, "Tabs opened", "square.on.square")
        let blocked = stat(totals.popUpsBlocked, "Pop-ups blocked", "hand.raised")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                days
                pages
                tabs
                blocked
            }
            Grid(horizontalSpacing: 14, verticalSpacing: 16) {
                GridRow { days; pages }
                GridRow { tabs; blocked }
            }
            VStack(spacing: 16) { days; pages; tabs; blocked }
        }
    }

    private func stat(_ count: Int, _ label: String, _ symbol: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(theme.tint)
                .accessibilityHidden(true)
            Text(count.formatted())
                .font(.system(.title, design: .rounded, weight: .bold))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.55)
            Text(label).font(.caption.weight(.medium)).foregroundStyle(theme.ink.opacity(0.82))
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    /// Render only on request. No navigation chrome, buttons, intermediate rotation or other screen content.
    private func shareCard() {
        guard visible, flipped, totals != nil, cardSize.width > 0, cardSize.height > 0 else { return }
        let artwork = back
            .frame(width: cardSize.width, height: cardSize.height)
            .passBorder()
            .environment(\.colorScheme, scheme)
            .environment(\.dynamicTypeSize, typeSize)
        let renderer = ImageRenderer(content: artwork)
        renderer.scale = min(4, 2048 / max(cardSize.width, cardSize.height))
        guard let image = renderer.uiImage else {
            renderFailed = true
            return
        }
        share = PassShare(image: image, website: Self.website)
    }
}

private extension View {
    func passBorder() -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return clipShape(shape)
            .overlay {
                shape.strokeBorder(.linearGradient(colors: [.white.opacity(0.45), .clear, .white.opacity(0.15)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing))
                    .allowsHitTesting(false)
            }
    }
}

/// One interpolated value picks the visible side and turns the whole surface. Independent face
/// animations can disagree about the midpoint, especially when reversing a turn in progress.
private nonisolated struct PassTurn<Front: View, Back: View>: View, Animatable {
    var progress: Double
    let front: Front
    let back: Back

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    @MainActor var body: some View {
        let reverse = progress >= 0.5
        let angle = (reverse ? progress - 1 : progress) * 180
        let lift = sin(progress * .pi)
        ZStack {
            front.opacity(reverse ? 0 : 1).allowsHitTesting(!reverse).accessibilityHidden(reverse)
            back.opacity(reverse ? 1 : 0).allowsHitTesting(reverse).accessibilityHidden(!reverse)
        }
        .passBorder()
        .geometryGroup()
        .compositingGroup()
        .scaleEffect(1 - 0.065 * lift)
        .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.16)
        .transaction { $0.animation = nil }
    }
}

/// Keep the picture and the clickable link as separate activity items.
private struct PassShare: UIViewControllerRepresentable, Identifiable {
    let id = UUID()
    let image: UIImage
    let website: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image, website], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
