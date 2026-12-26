import SwiftUI

/// One page of a guided tour: artwork on the theme's horizon, and the lesson under it. Where the height is short the
/// two stand side by side. `BrowserWalkthrough` and `SyncGuide` are made of these.
struct WalkthroughPage<Art: View, Behind: View, Lesson: View>: View {
    @Environment(\.browserTheme) private var theme
    let size: CGSize
    let compact: Bool
    /// The safe area above the page, which the horizon fills.
    let top: CGFloat
    let artHeight: CGFloat
    @ViewBuilder let art: (CGSize) -> Art
    /// Stands behind the artwork and the lesson, where taps that miss a control land.
    @ViewBuilder let behind: () -> Behind
    @ViewBuilder let lesson: () -> Lesson

    var body: some View {
        let width = compact ? size.width * 0.36 : size.width
        let height = compact ? size.height : artHeight
        let layout = compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            art(CGSize(width: width, height: height))
                .frame(width: width, height: height)
                .background {
                    theme.horizon(markSize: StartPageMark.side, centerY: height / 2 + top)
                        .frame(width: width, height: height + top + 26)
                        .mask(LinearGradient(colors: [.black, .black, compact ? .clear : .black],
                                             startPoint: .leading, endPoint: .trailing))
                        .offset(y: (26 - top) / 2)
                        .allowsHitTesting(false)
                }
                .background { behind() }
            ScrollView {
                lesson()
                    .frame(maxWidth: .infinity, minHeight: compact ? size.height - 48 : size.height - height, alignment: .top)
                    .background { behind() }
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.top, compact ? 48 : 0)
        }
    }
}

/// Whether a tour's pages put the artwork beside the lesson, for want of height.
extension Axis {
    static func walkthrough(in space: CGSize, below limit: CGFloat = 470) -> Axis {
        space.height < limit && space.width > 540 ? .horizontal : .vertical
    }
}

/// The name of a page and what it says.
struct WalkthroughHeading: View {
    @Environment(\.browserTheme) private var theme
    let title: String
    let detail: String
    var style = Font.TextStyle.largeTitle

    var body: some View {
        Text(title)
            .font(.system(style, design: .rounded, weight: .bold))
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
        Text(detail)
            .font(.body).lineSpacing(3)
            .foregroundStyle(theme.ink.opacity(0.8))
    }
}

/// The symbol a page without a drawing of its own stands under.
struct WalkthroughSymbol: View {
    @Environment(\.browserAnimation) private var motion
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 46, weight: .semibold, design: .rounded))
            .contentTransition(motion == nil ? .identity : .symbolEffect(.replace))
            .frame(width: 100, height: 100)
            .floatingBrowserControl(in: Circle())
            .accessibilityHidden(true)
    }
}

/// Back, a dot for every page and Next.
struct WalkthroughNavigation<Leading: View>: View {
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.layoutDirection) private var direction
    let index: Int
    let count: Int
    var hidesBack = false
    var spacing: CGFloat?
    /// The last page's button, or nil where the page itself holds what comes next.
    let finish: (title: String, action: () -> Void)?
    let move: (Int) -> Void
    @ViewBuilder let leading: () -> Leading

    var body: some View {
        let final = index == count - 1
        HStack(spacing: spacing) {
            leading()
            BrowserControl(title: "Back", symbol: "chevron.backward", feedback: .actionOwned) { move(-1) }
                .floatingBrowserControl(in: Circle())
                .padding(6)
                .opacity(hidesBack ? 0 : 1)
                .disabled(hidesBack)
                .accessibilityHidden(hidesBack)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { item in
                    Capsule().fill(item == index ? theme.tint : theme.ink.opacity(0.25))
                        .frame(width: item == index ? 20 : 7, height: 7)
                        .frame(maxWidth: 26, minHeight: 44)
                }
            }
            .animation(motion, value: index)
            .contentShape(Rectangle())
            .overlay {
                GeometryReader { area in
                    Color.clear.contentShape(Rectangle()).onTapGesture { point in
                        let x = direction == .rightToLeft ? area.size.width - point.x : point.x
                        move(Int(x * CGFloat(count) / area.size.width) - index)
                    }
                }
            }
            .accessibilityElement()
            .accessibilityLabel("Step \(index + 1) of \(count)")
            .accessibilityAdjustableAction { move($0 == .increment ? 1 : -1) }
            Spacer(minLength: 0)
            let hidesNext = final && finish == nil
            BrowserControl(title: final ? finish?.title ?? "Next" : "Next", symbol: final && !hidesNext ? "checkmark" : "arrow.forward",
                           feedback: final ? .automatic : .actionOwned) {
                if final { finish?.action() } else { move(1) }
            }
            .foregroundStyle(.white)
            .padding(6)
            .background(theme.badgeGradient(isPrivate: false), in: Circle())
            .opacity(hidesNext ? 0 : 1)
            .disabled(hidesNext)
            .accessibilityHidden(hidesNext)
        }
    }
}
