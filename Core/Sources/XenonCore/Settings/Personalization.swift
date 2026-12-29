extension SettingsPage {
    static let personalization = Group(title: "Personalization", entries: [
        Entry(.browserTheme, "Browser Theme", "paintpalette", aliases: ["appearance", "colors", "colours"]),
        Entry(.appearance, "Appearance", "circle.lefthalf.filled", aliases: ["light", "dark", "automatic"]),
        Entry(.appIcon, "App Icon", "app"),
        Entry(.toolbars, "Toolbars & Menus", "dock.rectangle", controls: [
            (Control.toolbarButtons, ["pill", "toolbar"]),
            (Control.moreToolbarButtons, ["overflow"]),
            (Control.contextualButtons, ["show contextual buttons", "temporary", "smart", "listen", "playback", "pause", "stop", "reader appearance", "hide reader", "move aside", "put back", "translate", "show original"]),
            (Control.pageMenu, ["toolbar"]),
            (Control.toolbarPosition, ["toolbar", "left", "right", "bottom", "layout", "preview"]),
            (Control.address, ["toolbar", "top", "bottom", "status bar", "clock", "battery"]),
            (Control.hideToolbars, ["toolbar", "scrolling"]),
            (Control.hiddenToolbars, ["edge tab", "address pill"]),
            (Control.edgeTabWidth, ["toolbar"]),
            (Control.edgeTabHeight, ["toolbar"]),
            (Control.moveButtonsClearOfCamera, ["toolbar"]),
            (Control.hideStatusBar, ["clock", "battery"]),
            (Control.addressBeside, [])
        ]),
        Entry(.haptics, "Haptics", "waveform", controls: [
            (Control.hapticStrength, ["vibration"]),
            (Control.tryHaptics, [])
        ]),
    ])
}
