import ImageIO
import PhotosUI
import SwiftUI
import XenonCore

/// A favorite's icon, name and address, the same for a new one and for one that is kept. A new one can be
/// filled in from what is open, visited most or bookmarked instead of being typed, and changed before it is
/// added.
struct FavoriteEditor: View {
    @Environment(\.browserAnimation) private var motion
    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State var favorite: QuickLink
    @State var bookmark: Bookmark? = nil
    let tab: BrowserTab?
    private var isPrivate: Bool { tab?.isPrivate == true }
    @State private var loaded: (revision: Int, offers: [FavoriteOffers])?
    private var offers: [FavoriteOffers] {
        loaded?.revision == browser.library.suggestionRevision ? loaded?.offers ?? [] : []
    }
    @State private var photo: PhotosPickerItem?
    @State private var choosingPhoto = false
    /// Whether a chosen photo is still on its way, as one kept in iCloud can be for a while.
    @State var photos = FavoritePhoto()

    private var isNew: Bool { bookmark == nil && !browser.profile.shortcuts.contains { $0.id == favorite.id } }

    var body: some View {
        NavigationStack {
            Form {
                if bookmark != nil {
                    Section { fields }
                    Picker("Folder", selection: Binding(get: { bookmark?.path ?? [] }, set: { bookmark?.path = $0 })) {
                        Text("Bookmarks").tag(Bookmark.Path())
                        ForEach(browser.profile.folders, id: \.self) { path in
                            Text(path.map(\.label).joined(separator: " › ")).tag(path)
                        }
                    }
                } else {
                    icon
                }
                ForEach(isNew ? offers : []) { offer in
                    Section(offer.title) {
                        ForEach(offer.pages) { page in
                            let isChosen = favorite.address == page.url.absoluteString
                            LibraryRow(title: page.title, url: page.url,
                                       accessory: isChosen ? "checkmark.circle.fill" : "arrow.up.left.circle") { _ in
                                favorite.title = page.title
                                favorite.address = page.url.absoluteString
                                // Letters chosen before there was a name start from this one.
                                if case .mark("", let colour) = favorite.icon {
                                    favorite.icon = .mark(String(page.title.prefix(1)).uppercased(), colour: colour)
                                }
                            }
                            .environment(\.libraryTint, BrowserSheet.favorites.libraryTint)
                            .animation(motion, value: isChosen)
                            .accessibilityAddTraits(isChosen ? .isSelected : [])
                            .accessibilityHint("Fills in the name and address")
                        }
                    }
                }
                if !isNew, bookmark == nil {
                    Button("Remove from Favorites", systemImage: "star.slash", role: .destructive) {
                        browser.library.removeShortcut(favorite)
                        dismiss()
                    }
                    .labelStyle(.titleAndIcon)
                }
            }
            .settingsPage(bookmark != nil ? "Edit Bookmark" : isNew ? "Add favorite" : "Edit Favorite")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Add" : "Save", action: keep).disabled(kept == nil || photos.loading || (bookmark != nil && destination == nil))
                }
            }
        }
        .presentationDetents(isNew && offers.isEmpty ? [.medium, .large] : [.large])
        .task(id: browser.profile.libraryRevision) {
            if bookmark != nil { await browser.profile.prepareBookmarkIndex() }
        }
        .task(id: browser.library.suggestionRevision) {
            guard isNew, let tab else { return }
            let revision = browser.library.suggestionRevision
            let result = await browser.library.favoriteOffers(in: tab)
            if !Task.isCancelled { loaded = (revision, result) }
        }
        .onReceive(browser.profile.folderRenamed) { renamed in
            if let path = bookmark?.path { bookmark?.path = renamed(path) }
        }
        .onDisappear { photos.reset() }
    }

    private var photoSelection: Binding<PhotosPickerItem?> {
        Binding { photo } set: { chosen in
            photo = chosen
            guard let chosen else { photos.reset(); return }
            photos.load { try? await chosen.loadTransferable(type: Data.self) } apply: { favorite.icon = $0 }
        }
    }

    /// The favorite as it would be kept: trimmed, and without a picture that was never chosen. `nil` while it
    /// lacks a name or an address.
    private var kept: QuickLink? {
        var kept = favorite
        kept.title = kept.title.trimmingCharacters(in: .whitespacesAndNewlines)
        kept.address = kept.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .mark(let mark, _) = kept.icon, mark.isEmpty { kept.icon = nil }
        return kept.title.isEmpty || kept.address.isEmpty ? nil : kept
    }

    private func keep() {
        guard let kept else { return }
        if var page = bookmark {
            guard let destination else { return }
            page.title = kept.title
            page.url = destination
            browser.library.keepBookmark(page)
        } else {
            browser.library.keepShortcut(kept)
        }
        dismiss()
    }

    private var destination: URL? {
        guard let bookmark, let resolved = BrowserAddressResolver(savedLink: true).resolveDetailed(favorite.address),
              resolved.kind == .direct,
              resolved.url.isHTTPOrHTTPS,
              browser.profile.canUse(resolved.url, forBookmark: bookmark.id) else { return nil }
        return resolved.url
    }

    private var fields: some View {
        VStack(spacing: 10) {
            TextField("Name", text: $favorite.title)
            Divider()
            TextField("URL", text: $favorite.address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
        }
    }

    // Selecting the Photo tab must not replace the saved icon before a new picture is ready.
    private var showsPhoto: Bool {
        if case .picture = favorite.icon { return true }
        return choosingPhoto
    }

    /// The icon as it will show beside the name and address, over the choice of what it is: the site's own, a
    /// mark on a colour or a photo.
    @ViewBuilder
    private var icon: some View {
        Section {
            HStack(spacing: 14) {
                FavoriteIcon(favorite: favorite, fetches: !isPrivate, size: 64)
                fields
            }
            Picker("Icon", selection: Binding {
                showsPhoto ? 2 : (favorite.icon == nil ? 0 : 1)
            } set: { kind in
                photoSelection.wrappedValue = nil
                withAnimation(motion) {
                    choosingPhoto = kind == 2
                    if !choosingPhoto {
                        favorite.icon = kind == 0 ? nil : .mark(String(favorite.title.prefix(1)).uppercased(), colour: 0)
                    }
                }
            }) {
                Text("Site Icon").tag(0)
                Text("Letters").tag(1)
                Text("Photo").tag(2)
            }
            .pickerStyle(.segmented)
            if showsPhoto {
                PhotosPicker(selection: photoSelection, matching: .images) {
                    Label("Choose Photo", systemImage: "photo").labelStyle(.titleAndIcon)
                }
                photos.status
            } else if case .mark(let mark, let colour) = favorite.icon {
                TextField("Emoji or letters", text: Binding { mark } set: {
                    favorite.icon = .mark(String($0.prefix(2)), colour: colour)
                })
                .autocorrectionDisabled()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], spacing: 4) {
                    ForEach(Array(FavoriteIcon.colours.enumerated()), id: \.offset) { place, choice in
                        Button { withAnimation(motion) { favorite.icon = .mark(mark, colour: place) } } label: {
                            Circle().fill(choice.colour.gradient).frame(width: 26, height: 26)
                                .padding(3)
                                .overlay { if place == colour { Circle().strokeBorder(.primary, lineWidth: 2) } }
                        }
                        .buttonStyle(BrowserIconButtonStyle())
                        .accessibilityLabel(choice.name)
                        .accessibilityAddTraits(place == colour ? .isSelected : [])
                    }
                }
            }
        }
        .animation(motion, value: photos.failed)
    }
}

/// Only the latest photo selection can change the icon or enable saving again.
@MainActor @Observable
final class FavoritePhoto {
    private var current: UUID?
    var loading: Bool { current != nil }

    private(set) var failed = false

    @ViewBuilder var status: some View {
        if loading { ProgressView("Preparing icon") }
        if failed { Text("Choose another image. This one couldn’t be opened.").foregroundStyle(.red) }
    }

    func reset() {
        current = nil
        failed = false
    }

    @discardableResult
    func load(_ data: @escaping @MainActor () async -> Data?,
              apply: @escaping @MainActor (QuickLink.Icon) -> Void) -> Task<Void, Never> {
        let request = UUID()
        current = request
        failed = false
        return Task {
            defer { if current == request { current = nil } }
            let source = await data()
            guard current == request, !Task.isCancelled else { return }
            let thumbnail = await Task.detached(priority: .userInitiated) { () -> Data? in
                guard let source, let image = CGImageSourceCreateWithData(source as CFData, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 240
                ]
                guard let small = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary) else { return nil }
                // Only keep the visible square, with transparency but without source metadata.
                let side = min(small.width, small.height)
                let rect = CGRect(x: (small.width - side) / 2, y: (small.height - side) / 2, width: side, height: side)
                guard let square = small.cropping(to: rect) else { return nil }
                let cropped = UIImage(cgImage: square)
                let tile = side > 120 ? cropped.preparingThumbnail(of: CGSize(width: 120, height: 120)) : cropped
                return tile?.pngData()
            }.value
            guard current == request, !Task.isCancelled else { return }
            if let thumbnail { apply(.picture(thumbnail)) }
            else { failed = true }
        }
    }
}
