import Foundation
import XenonCore

// Use the app's catalog, including dynamically expanded entries such as notification kinds.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let args = Array(CommandLine.arguments.dropFirst())
let usage = """
pnpm settings list
pnpm settings find "tab previews"
pnpm settings add PAGE SCOPE controlName "Visible label"    (prints a draft only)
"""
let entries = SettingsPage.groups.flatMap(\.entries)
var parents: [SettingsPage: SettingsPage] = [:]
var registered = Set<SettingsPage>()
for entry in entries {
    guard registered.insert(entry.page).inserted else { fail("Duplicate route \(entry.page.rawValue)") }
    parents[entry.page] = entry.parent
}
for page in SettingsPage.allCases {
    var path = Set<SettingsPage>()
    var next: SettingsPage? = page
    while let current = next {
        guard registered.contains(current) else { fail("Missing route \(current.rawValue)") }
        guard path.insert(current).inserted else { fail("Navigation cycle at \(current.rawValue)") }
        next = parents[current]
    }
}
for page in registered {
    let names = page.controls.map { $0.title.lowercased() }
    guard Set(names).count == names.count else { fail("Duplicate control on \(page.location)") }
}

func show(_ page: SettingsPage, _ label: String) {
    let group = SettingsPage.groups.first { $0.entries.contains { $0.page == page } }!
    let folder = group.title.replacingOccurrences(of: " & ", with: "")
    let path = page.title == label ? page.location : page.location + " › " + label
    print("\(group.title) › \(path)  [.\(page.rawValue)]  Settings/\(folder).swift")
}

func find(_ query: String) {
    for match in SettingsPage.search(query, christmasWeek: true, following: true, defaultBrowser: true) {
        show(match.page, match.control)
    }
}

switch args.first {
case "list":
    for entry in entries {
        for control in entry.page.controls { show(entry.page, control.title) }
    }
case "find" where args.count > 1:
    find(args.dropFirst().joined(separator: " "))
case "add" where args.count == 5:
    guard let page = SettingsPage(rawValue: args[1]), ["profile", "device", "private", "site", "layout", "record"].contains(args[2]),
          args[3].wholeMatch(of: /[a-z][a-zA-Z0-9]*/) != nil, !args[4].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { fail(usage) }
    let name = args[3], title = args[4]
    find(title)
    let declarations = try String(contentsOfFile: "Core/Sources/XenonCore/Settings/SettingsPage.swift", encoding: .utf8)
    guard !declarations.contains("let \(name) ="),
          !page.controls.contains(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) else {
        fail("An ID or label already exists. Reuse the existing control or choose a distinct name.")
    }
    show(page, title)
    print("""
    Draft for \(args[2]) scope. Check the existing matches first.
    SettingsPage.Control
        public static let \(name) = \(String(reflecting: title))
    Catalog controls on .\(page.rawValue)
        (Control.\(name), [])
    SwiftUI example in the owning screen
        Toggle(SettingsPage.Control.\(name), isOn: <#existing binding#>)
    """)
default: fail(usage)
}
