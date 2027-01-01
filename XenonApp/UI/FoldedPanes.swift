import SwiftUI
import XenonCore

extension GeometryProxy {
    /// The halves a fold leaves of this space. `division` is in the window's coordinates. `height` measures past the
    /// safe area, so a keyboard does not hide the lower half from the answer.
    func halves(around division: CGRect?, height: CGFloat? = nil) -> (first: CGRect, second: CGRect)? {
        let size = CGSize(width: size.width, height: height ?? size.height)
        let local = division.map { gap in
            let origin = frame(in: .global).origin
            return gap.offsetBy(dx: -origin.x, dy: -origin.y).intersection(CGRect(origin: .zero, size: size))
        }
        return BrowserLayout(size: size, division: local, split: false).regions
    }
}

/// Whether Settings and the Library fill the window of a half-open Duo. The window owns it, so both halves of a swap
/// between the sheet and the panes agree.
@MainActor @Observable
final class PaneFold {
    private(set) var isFolded = false
    @ObservationIgnored private var halfOpen = false
    @ObservationIgnored private var holds = 0

    func update(_ division: CGRect?) {
        halfOpen = division != nil
        settle()
    }

    /// An editor over the panes keeps its draft only while the presentation under it stays, so the swap waits for it.
    func hold(_ holding: Bool) {
        holds += holding ? 1 : -1
        settle()
    }

    private func settle() {
        guard holds == 0, isFolded != halfOpen else { return }
        withTransaction(\.disablesAnimations, true) { isFolded = halfOpen }
    }
}

extension EnvironmentValues {
    @Entry var paneFold: PaneFold?
    /// Closes the presentation from every page of its stack.
    @Entry var pageClose: (() -> Void)?
    /// The first page beside a list has nothing to go back to.
    @Entry var isPaneRoot = false
}

@MainActor private let beganTyping = NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)
    .merge(with: NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification))

/// A list in one half of a half-open Duo and the page chosen from it in the other. Like a book the list comes first,
/// like a laptop it stands above the fold.
struct FoldedPanes<Choices: View, Page: View>: View {
    @Environment(\.browserWindow) private var window
    @Environment(\.browserTheme) private var theme
    /// Whether the keyboard types into the page rather than the list.
    @State private var typesOnPage = false
    let close: () -> Void
    @ViewBuilder let list: () -> Choices
    @ViewBuilder let page: () -> Page

    var body: some View {
        GeometryReader { space in
            let size = CGSize(width: space.size.width, height: space.size.height + space.safeAreaInsets.bottom)
            // An editor can hold the panes open after the Duo lies flat.
            let halves = space.halves(around: window.division, height: size.height) ?? Self.even(size)
            let beside = halves.second.minX > 0
            // The keyboard covers the lower half. A field on the page then needs the upper one.
            let lifted = !beside && typesOnPage && space.size.height - halves.second.minY < 200
            let layout = beside ? AnyLayout(HStackLayout(spacing: halves.second.minX - halves.first.maxX))
                                : AnyLayout(VStackLayout(spacing: lifted ? 0 : halves.second.minY - halves.first.maxY))
            layout {
                list()
                    .frame(width: beside ? halves.first.width : nil, height: beside ? nil : halves.first.height)
                    // Covered, not resized, so its field keeps the keyboard while focus moves between the halves.
                    .frame(height: lifted ? 0 : nil, alignment: .top)
                    .opacity(lifted ? 0 : 1)
                    .accessibilityHidden(lifted)
                    .accessibilityElement(children: .contain)
                    .accessibilitySortPriority(1)
                page()
                    .environment(\.pageClose, close)
                    .frame(height: lifted ? halves.first.height : nil)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .accessibilityElement(children: .contain)
            }
            // SwiftUI reports no focus for the list's field, which is in its bar.
            .onReceive(beganTyping) { note in
                // Once lifted the page is all there is to type in.
                guard !lifted, let field = note.object as? UIView else { return }
                typesOnPage = field.convert(field.bounds, to: nil).midY > space.frame(in: .global).minY + halves.second.minY
            }
        }
        .background {
            theme.surfaceCanvas.ignoresSafeArea()
            // A shortcut on a control in the bar never fires.
            Button(action: close) { Color.clear }
                .frame(width: 1, height: 1)
                .keyboardShortcut(.cancelAction)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityAction(.escape, close)
    }

    private static func even(_ size: CGSize) -> (first: CGRect, second: CGRect) {
        let halves = CGRect(origin: .zero, size: size)
            .divided(atDistance: max(size.width, size.height) / 2, from: size.width > size.height ? .minXEdge : .minYEdge)
        return (halves.slice, halves.remainder)
    }
}

/// A row that shows its page in the other half and stays marked while that page is up.
struct PaneRow<Label: View>: View {
    @Environment(\.browserTheme) private var theme
    let selected: Bool
    let choose: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button {
            // The keyboard would cover the page below a fold.
            UIApplication.shared.hideKeyboard()
            choose()
        } label: {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(selected ? theme.primary.opacity(0.28) : theme.panel)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PanePresenter<Item: Identifiable, Panel: View>: ViewModifier {
    @Binding var item: Item?
    let fold: PaneFold?
    let folds: (Item) -> Bool
    let onDismiss: () -> Void
    @ViewBuilder let panel: (Item, Bool) -> Panel

    func body(content: Content) -> some View {
        content
            .sheet(item: side(folded: false), onDismiss: dismissed) { panel($0, false) }
            .fullScreenCover(item: side(folded: true), onDismiss: dismissed) { panel($0, true) }
    }

    private func isFolded(_ item: Item) -> Bool { fold?.isFolded == true && folds(item) }

    /// One presentation leaves as the other arrives. The one that leaves must not close the item they share.
    private func side(folded: Bool) -> Binding<Item?> {
        Binding {
            item.flatMap { isFolded($0) == folded ? $0 : nil }
        } set: { value in
            if let item, isFolded(item) == folded { self.item = value }
        }
    }

    private func dismissed() {
        if item == nil { onDismiss() }
    }
}

extension View {
    /// A sheet that fills both halves of a half-open Duo while `folds` allows it. `panel` is told which it is in.
    func paneSheet<Item: Identifiable, Panel: View>(
        item: Binding<Item?>, fold: PaneFold?, folds: @escaping (Item) -> Bool = { _ in true },
        onDismiss: @escaping () -> Void = {}, @ViewBuilder panel: @escaping (Item, Bool) -> Panel
    ) -> some View {
        modifier(PanePresenter(item: item, fold: fold, folds: folds, onDismiss: onDismiss, panel: panel))
    }

    /// Puts a sheet on the half of a book that the browser's buttons leave free.
    func sheetPlacement() -> some View { modifier(SheetPlacement()) }

    /// How tall a sheet can stand. Like a laptop, a Duo leaves it the lower half.
    func sheetDetents(_ detents: Set<PresentationDetent> = [.large]) -> some View {
        modifier(SheetDetents(detents: detents))
    }

    /// An editor or picker that opens over Settings, the Library or a page. It keeps its own way back and close.
    func nestedSheet(_ detents: Set<PresentationDetent> = [.large]) -> some View {
        nestedCover().sheetPlacement().sheetDetents(detents)
    }

    /// The same for one that covers the window.
    func nestedCover() -> some View { modifier(NestedPresentation()) }
}

private struct SheetPlacement: ViewModifier {
    @Environment(\.browserWindow) private var window
    @Environment(\.layoutDirection) private var direction
    @AppStorage(ToolbarOptions.rightKey) private var onRight = true

    func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            let book = window.division.map { $0.height > $0.width } == true
            content.presentationPlacement(!book ? .automatic : onRight == (direction == .leftToRight) ? .leading : .trailing)
        } else {
            content
        }
    }
}

private struct SheetDetents: ViewModifier {
    @Environment(\.browserWindow) private var window
    let detents: Set<PresentationDetent>

    func body(content: Content) -> some View {
        content.presentationDetents(window.lowerHalf.map { [$0] } ?? detents)
    }
}

private struct NestedPresentation: ViewModifier {
    @Environment(\.paneFold) private var fold

    func body(content: Content) -> some View {
        content
            .environment(\.pageClose, nil)
            .environment(\.isPaneRoot, false)
            .environment(\.routesSettings, false)
            .onAppear { fold?.hold(true) }
            .onDisappear { fold?.hold(false) }
    }
}
