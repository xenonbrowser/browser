import SwiftUI

/// Active filters carry their value so they can be removed without reopening the editor.
func filterChip(_ text: String, remove: @escaping () -> Void) -> some View {
    Button(action: remove) { Label(text, systemImage: "xmark.circle.fill").lineLimit(1).labelStyle(.titleAndIcon) }
        .buttonStyle(.bordered).buttonBorderShape(.capsule)
        .frame(minHeight: 44)
        .accessibilityLabel("Remove filter \(text)").help("Remove filter")
}

private struct ListFilter<Pickers: View, Chips: View>: ViewModifier {
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @State private var showing = false
    let prompt: String
    @Binding var query: String
    let pickers: Pickers
    let chips: Chips
    let hasChoices: Bool

    init(prompt: String, query: Binding<String>, pickers: Pickers, chips: Chips, hasChoices: Bool) {
        self.prompt = prompt
        _query = query
        self.pickers = pickers
        self.chips = chips
        self.hasChoices = hasChoices
    }

    func body(content: Content) -> some View {
        content
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    BrowserControl(title: "Filter", symbol: "line.3.horizontal.decrease.circle") { showing = true }
                        .popover(isPresented: $showing) {
                            BrowserPopover(width: 320, header: {
                                HStack(spacing: 4) {
                                    SheetSearchField(prompt: prompt, query: $query) { showing = false }
                                    BrowserControl(dismissing: "Close filter") { showing = false }
                                }
                                .padding(10)
                            }) {
                                VStack { pickers }.pickerStyle(.menu).padding(.horizontal).padding(.bottom, 10)
                            }
                            .browserPalette(theme)
                        }
                }
            }
            .safeAreaInset(edge: .top) {
                if hasChoices || !query.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            if !query.isEmpty { filterChip(query) { query = "" } }
                            chips
                        }
                        .padding(.horizontal)
                    }
                    .scrollIndicators(.hidden)
                }
            }
            .animation(motion, value: hasChoices)
    }
}

extension View {
    func listFilter(_ prompt: String, query: Binding<String>, hasChoices: Bool = false,
                    @ViewBuilder pickers: () -> some View = { EmptyView() },
                    @ViewBuilder chips: () -> some View = { EmptyView() }) -> some View {
        modifier(ListFilter(prompt: prompt, query: query, pickers: pickers(), chips: chips(), hasChoices: hasChoices))
    }
}
