import SwiftUI
import XenonCore

extension View {
    /// The sky scrolls with the mark. Its last seam ends before the first row.
    @ViewBuilder func kintsugiSky(_ theme: XenonTheme, center: CGFloat, size: CGFloat, height: CGFloat) -> some View {
        if theme.collection == .kintsugi {
            mask(alignment: .top) {
                LinearGradient(colors: [.black, .clear],
                               startPoint: UnitPoint(x: 0.5, y: (center + size / 4) / height),
                               endPoint: .bottom)
                    .frame(height: height)
            }
        } else {
            self
        }
    }
}

extension XenonTheme {
    func statusBarGlaze(inset: CGFloat) -> some View {
        LinearGradient(stops: [
            .init(color: paper.opacity(0.90), location: 0),
            .init(color: paper.opacity(0.79), location: 0.46),
            .init(color: paper.opacity(0.26), location: 0.78),
            .init(color: .clear, location: 1)
        ], startPoint: .top, endPoint: .bottom)
        .frame(height: inset + 28)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
