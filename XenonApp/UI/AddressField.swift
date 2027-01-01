import SwiftUI
import XenonCore

/// Where the caret stands in the address. UIKit reports each move before the letter that caused it. In SwiftUI's state
/// that report queued a redraw of its own, which on a busy main thread put an older draft back over letters typed since.
@MainActor private final class Caret {
    // A letter that replaces a selection reports its caret twice, with the same place but another affinity.
    var selection: TextSelection? { didSet { if selection?.indices != oldValue?.indices { replaced = oldValue } } }
    /// What stood selected before the last move, and so what the letter that caused it replaces.
    private(set) var replaced: TextSelection?
    /// The text view that has the keyboard, as SwiftUI does not say which letters are still marked.
    weak var input: UITextView?
    /// Whether the keyboard still holds an unfinished word, as Chinese, Japanese and Korean ones do.
    var isComposing: Bool { input?.markedTextRange != nil }
    /// Whether Down has no line of a wrapped address left to move to.
    var isOnLastLine: Bool {
        guard let input, let place = input.selectedTextRange?.end else { return true }
        return input.caretRect(for: place).maxY > input.caretRect(for: input.endOfDocument).midY
    }
}

/// Shared by the editable field and the static examples in the Bangs lesson.
struct AddressBar<Content: View>: View {
    @Environment(\.browserTheme) private var theme
    let onStartPage: Bool
    let isPrivate: Bool
    let insertBang: (() -> Void)?
    let clear: (() -> Void)?
    let cancel: (() -> Void)?
    @ViewBuilder let content: () -> Content

    var body: some View {
        let outline = RoundedRectangle(cornerRadius: BrowserLayout.addressHeight / 2)
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                if let insertBang {
                    BrowserControl(title: "Insert bang", symbol: BrowserControl.bangSymbol,
                                   feedback: .actionOwned, symbolSize: 22, action: insertBang)
                        .foregroundStyle(theme.tint)
                        .overlay(alignment: .trailing) {
                            Rectangle().fill(theme.tint.opacity(0.25))
                                .frame(width: 1, height: 22)
                                .allowsHitTesting(false)
                        }
                        .padding(.trailing, 7)
                } else if cancel != nil {
                    Image(systemName: isPrivate ? "hand.raised.fill" : "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(isPrivate ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .frame(width: isPrivate ? 34 : 40)
                        .accessibilityHidden(true)
                }
                content()
                if cancel != nil, let clear {
                    BrowserControl(dismissing: "Clear address", symbol: "xmark.circle.fill", action: clear)
                }
            }
            .padding(.horizontal, 2)
            .frame(minHeight: BrowserLayout.addressHeight)
            .background {
                if onStartPage { outline.fill(theme.panel(opacity: 0.72)) }
                if isPrivate && insertBang != nil {
                    outline.fill(theme.tint.opacity(0.09))
                    outline.strokeBorder(theme.tint.opacity(0.22), lineWidth: 1)
                }
            }
            .floatingBrowserControl(in: outline)
            .geometryGroup()
            if let cancel {
                BrowserControl(dismissing: "Cancel", action: cancel)
                    .floatingBrowserControl()
            }
        }
    }
}

struct AddressField<Leading: View, Tools: View>: View {
    @Environment(\.addressProfile) private var addressProfile
    @Environment(\.tabOverviewPresented) private var overview
    @Environment(\.layoutDirection) private var direction
    @Environment(\.browserAnimation) private var motion
    @Environment(\.browserWindow) private var window
    @Environment(\.keyboardElsewhere) private var keyboardElsewhere
    @EnvironmentObject private var scene: BrowserScene
    @Environment(BrowserStore.self) private var browser
    @ObservedObject var tab: BrowserTab
    @Binding var isEditing: Bool
    /// What the user typed, without an ending Xenon filled in.
    @Binding var typed: String
    /// A suggestion to show in place of what was typed; taken, then cleared.
    @Binding var refill: String?
    let choice: SuggestionChoice
    @Binding var handoffInset: CGFloat?
    let safeBottom: CGFloat
    let restingWidth: CGFloat
    let profileSettings: () -> Void
    @ViewBuilder let pageTools: () -> Tools
    @ViewBuilder let leading: () -> Leading
    @FocusState private var isFocused: Bool
    @State private var resizedDuringHandoff = false
    @State private var text = ""
    /// Changed only along with the text or `isEditing`, whose redraw then shows it.
    @State private var caret = Caret()
    /// The text as Xenon last set it, so its own changes are not read as typing.
    @State private var filled: String?
    @State private var completionURL: URL?
    /// What was typed before the unfinished word.
    @State private var confirmed: String?
    @AppStorage(ToolbarOptions.fillInKey) private var fillIn = true
    @AppStorage(ToolbarOptions.showBangButtonKey) private var showBangButton = true
    @AppStorage(ToolbarOptions.standardKeyboardKey) private var standardKeyboard = false

    private var bar: some View {
        let showsProfile = addressProfile != nil && restingWidth >= 240
        let insert: (() -> Void)? = isEditing && showBangButton ? { insertBang() } : nil
        let clear: (() -> Void)? = isEditing && !text.isEmpty ? { text = "" } : nil
        let cancel: (() -> Void)? = isEditing ? { cancelEditing() } : nil
        return AddressBar(onStartPage: onStartPage, isPrivate: tab.isPrivate,
                          insertBang: insert, clear: clear, cancel: cancel) {
            if !isEditing {
                leading()
                    .labelStyle(.iconOnly)
                    .buttonStyle(BrowserIconButtonStyle())
                    .frame(width: 44)
                if showsProfile, let addressProfile {
                    ProfileMenu(quickSettings: profileSettings, addressIcon: addressProfile)
                }
            }
            editor.padding(.vertical, isEditing ? 6 : 0)
            if !isEditing {
                if !onStartPage {
                    if let url = tab.continuationURL {
                        connectionControl.draggable(url)
                    } else { connectionControl }
                }
                // Balance the menu on the empty page even when there is nothing to reload.
                Group {
                    if onStartPage {
                        Color.clear
                    } else {
                        let reload = tab.reloadControl
                        BrowserControl(title: reload.title, symbol: reload.symbol, feedback: .silent, action: reload.action)
                    }
                }
                .frame(width: onStartPage && showsProfile ? 88 : 44)
            }
        }
    }

    var body: some View {
        // The pill's buttons fade in and out with the keyboard.
        bar
        .animation(motion, value: isEditing)
        // A sideways swipe moves between tabs, and past the last one opens a new tab.
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { drag in
            let offset = drag.translation
            let tabs = browser.tabManager.siblings(of: tab)
            guard !isEditing, browser.tabManager.selectedTabID == tab.id,
                  abs(offset.width) >= 50, abs(offset.width) > 2 * abs(offset.height),
                  let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
            let movesBack = (offset.width > 0) == (direction == .leftToRight)
            let adjacent = index + (movesBack ? -1 : 1)
            if tabs.indices.contains(adjacent) {
                browser.tabManager.select(tabs[adjacent])
                browser.haptics.play(.tap)
            } else if adjacent == tabs.count {
                browser.tabManager.newTab(isPrivate: tab.isPrivate)
            }
        })
        .onChange(of: displayedAddress, initial: true) { _, value in
            if !isEditing { text = value }
        }
        .onChange(of: refill) { _, wanted in
            guard let wanted else { return }
            refill = nil
            replaceDraft(wanted, caret: wanted.endIndex)
        }
        // Let the expanding page reach the window before the keyboard changes its geometry.
        .onChange(of: tab.wantsAddressFocus && overview != nil, initial: true) { _, wanted in
            guard wanted else { return }
            tab.wantsAddressFocus = false
            Task { @MainActor in isFocused = true }
        }
        .onChange(of: isEditing) { _, editing in
            handoffInset = nil
            tab.editingAddress = editing
            if !editing { isFocused = false }
            if editing { tab.controls = .shown }
            browser.library.endSuggestions(in: tab)
            choice.clear()
            completionURL = nil
            confirmed = nil
            typed = ""
            text = editing ? tab.editableAddress : displayedAddress
            filled = text
            // Select the initial address once, in the same update as the text. A later
            // tap belongs to the editor, even if the user hasn't typed anything yet.
            caret.selection = editing && !text.isEmpty ? TextSelection(range: text.startIndex..<text.endIndex) : nil
        }
        // Both a tap in the other app and a divider drag take focus before
        // UIKit reports a resize. Hold the keyboard edge through that gap.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { note in
            if isFocused, isEditing,
               note.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool == false,
               note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect == .zero {
                resizedDuringHandoff = false
                handoffInset = safeBottom
            }
        }
        .onChange(of: window.size) {
            if handoffInset != nil { resizedDuringHandoff = true }
        }
        .task(id: handoffInset != nil && !isFocused) {
            guard handoffInset != nil, !isFocused else { return }
            // A slow drag can outlast the delay. Keep the hold until focus
            // returns if the window moved or the divider is still down.
            do { try await tab.clock.sleep(for: .milliseconds(350)) } catch { return }
            guard !Task.isCancelled, !resizedDuringHandoff, !isFocused, handoffInset != nil else { return }
            if #available(iOS 26, *), scene.windowScene?.effectiveGeometry.isInteractivelyResizing == true { return }
            withAnimation(motion) {
                keyboardElsewhere.wrappedValue = true
                handoffInset = nil
                if typed.isEmpty { isEditing = false }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            handoffInset = nil
        }
        .onChange(of: isFocused) { _, focused in
            if !focused && handoffInset != nil { return }
            if isEditing != focused { isEditing = focused }
        }
    }

    private func cancelEditing() {
        isEditing = false
        isFocused = false
    }

    private func insertBang() {
        // The initial URL is editable text. Only an inline completion adds a generated ending.
        let draft = text == filled && completionURL != nil ? typed : text
        var range = draft.endIndex..<draft.endIndex
        if case .selection(let selected) = caret.selection?.indices {
            range = selected.clamped(to: draft.startIndex..<draft.endIndex)
        }
        var before = draft[..<range.lowerBound]
        if range.isEmpty {
            let atEnd = range.lowerBound == draft.endIndex
            if atEnd {
                while before.last?.isWhitespace == true { before.removeLast() }
            }
            if before.last == "!", before.count == 1 || before.dropLast().last?.isWhitespace == true { return }
            if atEnd && !before.isEmpty { before.append(" ") }
        }
        let prefix = String(before) + "!"
        replaceDraft(prefix + draft[range.upperBound...], caret: prefix.endIndex)
        browser.haptics.play(.tap)
    }

    private func replaceDraft(_ value: String, caret: String.Index) {
        choice.clear()
        // Count this as typed without inviting a new completion over the edit.
        completionURL = nil
        filled = nil
        typed = value
        text = value
        self.caret.selection = TextSelection(insertionPoint: caret)
    }

    private func edited(_ new: String) -> Bool {
        guard isEditing, new != filled else { return false }
        choice.clear()
        // Confirming a word can shorten it: Pinyin shows "wi ki p" for wikip. Compare with what stood before it.
        let before = confirmed ?? typed
        let typedForward = new.count > before.count && new.hasPrefix(before) && !typed.hasPrefix(new)
        confirmed = caret.isComposing ? before : nil
        typed = new
        filled = nil
        completionURL = nil
        return typedForward && fillIn && new.count >= 2 && BangResolver.token(in: new) == nil
    }

    @Environment(\.browserTheme) private var theme

    private var onStartPage: Bool { tab.url == nil }

    private var editor: some View {
        FillingField(text: $text, filled: $filled, caret: caret, clock: tab.clock, editing: isEditing,
                     startPrompt: onStartPage, edited: edited, submit: submit) { prefix in
            guard isFocused, isEditing, typed == prefix, fillIn, choice.target == nil else { return nil }
            let work = browser.library.suggestions(for: prefix, in: tab)
            let result = await work.value
            guard !Task.isCancelled, !work.isCancelled, isEditing, isFocused, typed == prefix, choice.target == nil,
                  let match = result.completion else { return nil }
            completionURL = match.url
            return match.text
        }
        .accessibilityLabel(tab.isPrivate ? "Address, Private Browsing" : "Address")
        .font(isEditing ? .subheadline : .subheadline.weight(.medium))
        .multilineTextAlignment(isEditing ? .leading : .center)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(standardKeyboard ? .default : .webSearch)
        .submitLabel(.go)
        .focused($isFocused)
        .onSubmit(submit)
        .onKeyPress(keys: [.downArrow, .upArrow, .escape], action: press)
        .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) { note in
            // Another window can be typing an address too.
            guard let input = note.object as? UITextView,
                  scene.windowScene == nil || input.window?.windowScene === scene.windowScene else { return }
            caret.input = input
        }
        .contextMenu {
            if !isEditing {
                if tab.url != nil {
                    Button("Copy URL", systemImage: "doc.on.doc") {
                        UIPasteboard.general.copyLink(tab.shareableURL, isPrivate: tab.isPrivate)
                    }
                    SharePageButton(tab: tab)
                }
                Button("Paste and Go", systemImage: "arrow.up.forward") {
                    if let pasted = pastedAddress { browser.navigate(pasted, in: tab) }
                }
                Button("Paste and Search", systemImage: "magnifyingglass") {
                    if let pasted = pastedAddress { browser.search(pasted, in: tab) }
                }
            }
        }
    }

    /// Down and Up move through the suggestions, and Escape goes back a step. Any other key stays the field's own.
    private func press(_ key: KeyPress) -> KeyPress.Result {
        // An unfinished word has these keys to itself.
        guard isEditing, !caret.isComposing, key.modifiers.isDisjoint(with: [.shift, .control, .option, .command]) else {
            return .ignored
        }
        if key.key == .escape {
            guard key.phase == .down else { return .handled }
            if choice.target == nil, completionURL == nil {
                cancelEditing()
            } else {
                choice.clear()
                if completionURL != nil { replaceDraft(typed, caret: typed.endIndex) }
            }
            return .handled
        }
        let down = key.key == .downArrow
        guard !typed.isEmpty, choice.target != nil || !down || caret.isOnLastLine else { return .ignored }
        return choice.move(down: down) ? .handled : .ignored
    }

    private func submit() {
        guard isEditing, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let target = choice.target {
            if case .fill(let draft) = target {
                // SwiftUI sends one Return twice, so the text can only change once the key is done.
                guard refill != draft else { return }
                refill = draft
                browser.haptics.play(.tap)
            } else {
                cancelEditing()
                browser.open(target, typed: typed, in: tab)
            }
            return
        }
        if text == filled, let completionURL { tab.load(completionURL) }
        else { browser.navigate(text, in: tab) }
        isEditing = false
        isFocused = false
    }

    private var pastedAddress: String? {
        let pasteboard = UIPasteboard.general
        return pasteboard.string ?? pasteboard.url?.absoluteString
    }

    private var connectionControl: some View {
        let connection = tab.connection
        return BrowserControl(title: connection.title, symbol: connection.symbol) { tab.showsConnection = true }
            .foregroundStyle(Color.primary)
            .popover(isPresented: $tab.showsConnection) {
                ConnectionPanel(tab: tab, pageTools: pageTools)
                    .frame(idealWidth: 380, idealHeight: 680)
                    .browserPalette(theme)
                    .sheetPlacement()
                    .sheetDetents([.medium, .large])
                    .presentationCompactAdaptation(.sheet)
            }
    }

    private var displayedAddress: String {
        tab.displayHost ?? ""
    }
}

extension Binding where Value == String {
    // A vertical field can deliver Return as a replacement anywhere in the text,
    // including over a selected completion. Submit the address before that edit.
    @MainActor func submittingAddress(selection: @autoclosure @escaping () -> TextSelection?,
                                      _ submit: @escaping () -> Void) -> Self {
        Binding { wrappedValue } set: { value in
            guard let newline = value.firstIndex(where: \.isNewline) else {
                wrappedValue = value
                return
            }
            // A paste may have the same prefix and suffix as the old query.
            // Only submit when the entire edit is a single Return.
            var previous = wrappedValue
            var proposed = value
            if case .selection(let range) = selection()?.indices, !range.isEmpty,
               range.upperBound <= previous.endIndex {
                previous.replaceSubrange(range, with: "\n")
            } else {
                proposed.remove(at: newline)
            }
            if proposed == previous {
                submit()
            } else {
                // Pasted lines form a single query. Keeping the field free of
                // embedded breaks lets the next Return submit from any line.
                wrappedValue = String(value.map { $0.isNewline ? " " : $0 })
            }
        }
    }
}

/// The address text field with a filled-in ending kept selected, so typing on replaces it.
private struct FillingField: View {
    @Environment(\.browserTheme) private var theme
    @Binding var text: String
    @Binding var filled: String?
    let caret: Caret
    let clock: any Clock<Duration>
    let editing: Bool
    let startPrompt: Bool
    let edited: (String) -> Bool
    let submit: () -> Void
    let completion: (String) async -> String?
    @State private var prefix: String?

    var body: some View {
        let prompt = Text("Search or enter website"), ink = theme.detailInk
        // At rest plain text stands in for the field's own, which UIKit moves out of the safe area: in the status
        // band that left the pill empty. A host too long for the band keeps its end, which names the site.
        // While editing it only sizes the field to the current width, as the native editor can keep the narrow
        // display's line count after unfolding.
        (!text.isEmpty ? Text(verbatim: text) : editing ? Text(verbatim: " ") : prompt)
            .foregroundStyle(text.isEmpty ? ink : .primary)
            .minimumScaleFactor(editing ? 1 : 0.75)
            .truncationMode(text.isEmpty ? .tail : .head)
            .opacity(editing ? 0 : 1)
            .accessibilityHidden(true)
            .frame(maxWidth: .infinity)
            .overlay {
                TextField("Search or enter website", text: $text.submittingAddress(selection: caret.replaced, submit),
                          selection: Binding { caret.selection } set: { caret.selection = $0 }.valid(in: text),
                          prompt: startPrompt ? prompt.foregroundColor(editing ? ink : .clear) : nil,
                          axis: .vertical)
                    .foregroundStyle(editing ? Color.primary : .clear)
            }
            .lineLimit(1...(editing ? 4 : 1))
            .onChange(of: text) { _, new in
                guard text == new else { return }
                prefix = edited(new) ? new : nil
            }
            // Update results on every edit, but never select a generated suffix in the middle
            // of a burst of keystrokes. The next edit cancels the previous completion.
            .task(id: prefix) {
                guard let prefix else { return }
                // Changing an unfinished word would lose or double it, so the wait starts over until the keyboard
                // confirms it. A word confirmed as it stands changes no text, and so sends no edit to wait for.
                var composing: Bool
                repeat {
                    composing = caret.isComposing
                    do { try await clock.sleep(for: .milliseconds(180)) } catch { return }
                } while composing || caret.isComposing
                guard !Task.isCancelled, text == prefix,
                      let whole = await completion(prefix), !Task.isCancelled, text == prefix, !caret.isComposing,
                      case .selection(let range) = caret.selection?.indices,
                      range.isEmpty, range.lowerBound == text.endIndex else { return }
                filled = whole
                text = whole
                caret.selection = TextSelection(range: whole.index(whole.startIndex, offsetBy: prefix.count)..<whole.endIndex)
            }
    }
}
