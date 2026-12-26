import Combine

/// One part of a tab. Views watch the tab, so what its parts publish redraws them as well.
@MainActor
class TabController: ObservableObject {
    /// A task can hold a part for longer than its tab lives.
    private(set) weak var tab: BrowserTab?
    private var changes: AnyCancellable?

    init(_ tab: BrowserTab) {
        self.tab = tab
        changes = objectWillChange.sink { [weak tab] in tab?.objectWillChange.send() }
    }
}
