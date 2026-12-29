import SwiftUI
import XenonCore

struct ToolbarButtonSettings: View {
    var editingOverflow = false
    private var toolbarButtons = ToolbarButtonPreferences()

    var body: some View {
        let order = toolbarButtons.order
        let shown = editingOverflow ? order.more : order.pinned
        let choices = editingOverflow
            ? ToolbarButton.overflow(order.choices, excluding: order.pinned)
            : order.choices.filter { !order.more.contains($0) }

        ShownItemsEditor(shown: shown, rest: "More Buttons", choices: choices,
                         locked: editingOverflow ? nil : order.locked, unlimited: editingOverflow, canAdd: order.canPin,
                         usage: editingOverflow ? nil : "\(order.used) of \(order.capacity)", save: { updated in
            toolbarButtons.order = editingOverflow
                ? order.replacingMore(updated)
                : order.replacingToolbar(updated)
        }) {
            Section {
                if editingOverflow {
                    Button("Reset More Toolbar Buttons") {
                        toolbarButtons.order = ToolbarButton.Order(order.toolbarValue, testFlight: order.locked != nil,
                                                                  feedbackIndex: order.feedbackIndex)
                    }
                    .disabled(order.more.isEmpty)
                } else {
                    Button("Reset Toolbar Buttons") {
                        toolbarButtons.resetToolbar()
                    }
                    .disabled(order.toolbarValue == toolbarButtons.standard && order.feedbackIndex == nil)
                }
            }
        }
    }
}
