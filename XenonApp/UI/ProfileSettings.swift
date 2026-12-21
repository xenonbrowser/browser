import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import XenonCore

struct ProfileSettings: View {
    @EnvironmentObject private var browser: BrowserStore
    @EnvironmentObject private var profiles: BrowserProfiles
    @EnvironmentObject private var scene: BrowserScene
    @Environment(\.scenePhase) private var phase
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.profileThemePreview) private var themePreview
    @State private var editing: BrowserProfiles.Identity?
    @State private var otherTheme: XenonTheme.Collection?

    var body: some View {
        Form {
            Section {
                ForEach(profiles.choices) { item in
                    let active = item.id == browser.profile.id
                    HStack(spacing: 8) {
                        ProfileRow(item: item, active: active) {
                            Task {
                                guard phase == .active, !scene.didDisconnect, scene.browser === browser else { return }
                                await scene.select(item.id)
                            }
                        }
                        BrowserControl(title: "Edit " + item.name, symbol: "pencil") { editing = item }
                    }
                }
            }
            if let cleanup = profiles.cleanup {
                Section {
                    PendingRemoval(working: cleanup == .erasing ? "Erasing Removed Profile" : nil,
                                   failed: "Removed Profile Data Remains", symbol: "trash", retry: "Erase again") {
                        Task { if await profiles.retryRemovals().value { browser.haptics.play(.discard) } }
                    }
                    .accessibilityIdentifier("Profile cleanup")
                }
            }
            // The lock already applies in Xenon. Say so until the widget and Spotlight copies are gone.
            if let copies = profiles.original.systemCopies, copies != .withdrawn {
                Section {
                    PendingRemoval(working: copies == .withdrawing ? "Removing Saved Pages from Widgets and Search" : nil,
                                   failed: "Saved Pages May Still Appear in Widgets or Search",
                                   symbol: "eye.slash", retry: "Remove again") {
                        let owner = profiles.original
                        owner.refreshSystemLibrary()
                        // Acknowledge only a confirmed removal, as the profile erasure retry does.
                        Task { await owner.indexing?.value; if owner.systemCopies == .withdrawn { browser.haptics.play(.discard) } }
                    }
                    .accessibilityIdentifier("Profile system copies")
                }
            }
            Section {
                Toggle("Show Profile Icon in Address Bar", isOn: $profiles.showsIcon)
            }
            if profiles.hasAlternatives {
                Section {
                    LabeledContent("Focus", value: profiles.focus?.name ?? "Off")
                    ForEach(profiles.websites.keys.sorted(), id: \.self) { host in
                        NavigationLink {
                            Form { WebsiteProfilePicker(host: host) }
                                .settingsPage(host)
                        } label: {
                            LabeledContent(host, value: profiles.websites[host].flatMap {
                                profiles.resolve($0.profile)?.name
                            } ?? "Unavailable")
                        }
                    }
                } header: {
                    SettingHelpLabel(title: "New Browsing",
                                     explanation: "Choose Xenon in Settings → Focus → Focus Filters. Assign websites in Website Settings. A website’s profile takes priority over Focus.")
                }
            }
        }
        .animation(motion, value: profiles.choices)
        .animation(motion, value: profiles.cleanup)
        .animation(motion, value: profiles.original.systemCopies)
        .animation(motion, value: browser.profile.id)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                BrowserControl(title: "Add profile", symbol: "plus") {
                    editing = .init(id: UUID(), name: "")
                }
            }
        }
        .onChange(of: phase) { if phase == .background { editing = nil } }
        .sheet(item: $editing, onDismiss: {
            // Includes Cancel, an interactive dismissal and leaving the app.
            themePreview.wrappedValue = nil
            otherTheme = nil
        }) { item in
            ProfileEditor(draft: item, original: item.name.isEmpty ? nil : item,
                          suggestion: profiles.suggestedName,
                          chosenTheme: item.id == browser.profile.id ? themePreview : $otherTheme)
                .browserPalette(theme)
        }
    }
}

/// Work that finishes after its setting already applies: in progress, or failed with a retry.
private struct PendingRemoval: View {
    let working: String?
    let failed: String
    let symbol: String
    let retry: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let working {
                Label(working, systemImage: symbol)
                Spacer()
                ProgressView()
            } else {
                Label {
                    Text(failed)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                }
                Spacer()
                BrowserControl(title: retry, symbol: "arrow.clockwise", feedback: .actionOwned, action: action)
            }
        }
    }
}

struct WebsiteProfilePicker: View {
    @EnvironmentObject private var profiles: BrowserProfiles
    @EnvironmentObject private var browser: BrowserStore
    @Environment(\.browserAnimation) private var motion
    let host: String

    var body: some View {
        let rule = profiles.websites[host]
        let fallback = profiles.preferred(for: host, in: browser.profileScene, excludingExact: true)
        Picker(selection: Binding {
            rule?.profile
        } set: { value in
            withAnimation(motion) {
                profiles.setWebsite(host, profile: value, subdomains: rule?.subdomains ?? false)
            }
        }) {
            Text("Automatic (\(fallback.name))").tag(String?.none)
            ForEach(profiles.choices) { item in
                Text(item.name).tag(Optional(item.routingID))
            }
        } label: { Label("Open in Profile", systemImage: "person.crop.circle") }
        .accessibilityIdentifier("Open in Profile")
        if let rule {
            Toggle(isOn: Binding {
                rule.subdomains
            } set: { enabled in
                profiles.setWebsite(host, profile: rule.profile, subdomains: enabled)
            }) { Label("Include Subdomains", systemImage: "network") }
        }
    }
}

/// Shared with the local example in What’s New. The caller owns selection.
struct ProfileRow: View {
    @Environment(\.browserTheme) private var theme
    let item: BrowserProfiles.Identity
    let active: Bool
    let select: () -> Void

    var body: some View {
        let label = HStack {
            ProfileIcon(item: item, size: 32).accessibilityHidden(true)
            Text(item.name).fontWeight(active ? .semibold : .regular)
            if item.locked { Image(systemName: "lock.fill").foregroundStyle(.secondary) }
            Spacer(minLength: 0)
            if active { Image(systemName: "checkmark").foregroundStyle(theme.tint) }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        if active {
            label.accessibilityElement(children: .ignore)
                .accessibilityLabel(item.name)
                .accessibilityValue(item.locked ? "Locked" : "")
                .accessibilityAddTraits(.isSelected)
        } else {
            Button(action: select) { label }
                .buttonStyle(.plain)
                .accessibilityLabel("Switch to " + item.name)
                .accessibilityValue(item.locked ? "Locked" : "")
        }
    }
}

private struct ProfileEditor: View {
    @EnvironmentObject private var browser: BrowserStore
    @EnvironmentObject private var profiles: BrowserProfiles
    @EnvironmentObject private var scene: BrowserScene
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserAnimation) private var motion
    @State var draft: BrowserProfiles.Identity
    let original: BrowserProfiles.Identity?
    let suggestion: String
    @State private var savedTheme = XenonTheme.Collection.standard
    @Binding var chosenTheme: XenonTheme.Collection?
    @State private var removing = false
    @State private var removalFailed = false
    @State private var photo: PhotosPickerItem?
    @State private var photos = FavoritePhoto()
    @State private var importing = false
    @State private var failed = false
    @State private var saving: Task<Void, Never>?

    private var name: String {
        let value = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return original == nil && value.isEmpty ? suggestion : value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        ProfileIcon(item: draft, size: 46).accessibilityHidden(true)
                        TextField("Profile name", text: $draft.name, prompt: Text(original == nil ? suggestion : "Profile name"))
                            .accessibilityIdentifier(original == nil ? "New profile name" : "Profile name")
                            .autocorrectionDisabled()
                    }
                    if saving == nil, !name.isEmpty, !profiles.available(name, excluding: original) {
                        Text("That name is already in use.").foregroundStyle(.red)
                    }
                }
                Section {
                    let shown = (chosenTheme ?? savedTheme).available
                    NavigationLink {
                        ThemeSettings(selection: Binding(get: { chosenTheme ?? savedTheme },
                                                         set: { chosenTheme = $0 }),
                                      pickingForProfile: true)
                            .settingsPage(SettingsPage.browserTheme.title)
                    } label: {
                        LabeledContent {
                            Text(shown.rawValue)
                        } label: {
                            Label { Text(SettingsPage.browserTheme.title) } icon: {
                                shown.palette.swatch.animation(motion, value: shown)
                            }
                        }
                    }
                    .accessibilityIdentifier("Profile browser theme")
                    .accessibilityLabel(SettingsPage.browserTheme.title)
                    .accessibilityValue(shown.rawValue)
                }
                Section("Profile Icon") {
                    NavigationLink {
                        ProfileSymbols { symbol in
                            photos.reset()
                            photo = nil
                            draft.picture = nil
                            draft.symbol = symbol
                        }
                    } label: {
                        Label("Choose symbol", systemImage: "square.grid.3x3")
                    }
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label("Choose Photo", systemImage: "photo")
                    }
                    Button("Import from Files", systemImage: "folder") { importing = true }
                    if photos.loading { ProgressView("Preparing icon") }
                    if photos.failed { Text("Choose another image. This one couldn’t be opened.").foregroundStyle(.red) }
                }
                Section {
                    settingToggle("Lock Profile", isOn: $draft.locked,
                                  "Require device authentication after switching profiles or leaving Xenon. Other windows using this profile lock immediately.")
                }
            }
            .settingsPage(original == nil ? "New Profile" : "Edit Profile")
            .toolbar {
                if let original, original.id != nil, original.id != browser.profile.id {
                    ToolbarItem(placement: .bottomBar) {
                        BrowserControl(confirming: "Remove " + original.name) { removing = true }
                            .foregroundStyle(.red)
                            .disabled(saving != nil)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(dismissing: "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    BrowserControl(title: original == nil ? "Create profile" : "Save profile",
                                   symbol: "checkmark", feedback: .actionOwned, action: save)
                        .disabled(photos.loading || saving != nil || !profiles.available(name, excluding: original))
                }
            }
            .task {
                if let original { savedTheme = profiles.theme(for: original.id) }
                await profiles.original.support.loadTipIcons()
            }
            .onChange(of: photo) { _, item in
                if let item { load { try? await item.loadTransferable(type: Data.self) } }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.image]) { result in
                guard let url = try? result.get() else { return }
                photo = nil
                load {
                    await Task.detached(priority: .userInitiated) {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil as Data? }
                        defer { try? handle.close() }
                        let limit = 32 * 1024 * 1024
                        guard let bytes = try? handle.read(upToCount: limit + 1), bytes.count <= limit else { return nil }
                        return bytes
                    }.value
                }
            }
            .confirmationDialog("Remove this profile?", isPresented: $removing, presenting: original) { item in
                Button("Remove from This Device", role: .destructive) {
                    guard let id = item.id, let session = scene.sessionID else { return }
                    Task {
                        if await profiles.delete(id, from: session) != .refused {
                            browser.haptics.play(.discard)
                            dismiss()
                        } else { removalFailed = true }
                    }
                }
            } message: { item in
                Text("This removes \(item.name)’s tabs, sign-ins and downloads from this device and cancels its transfers. Synced data stays on the server.")
            }
            .alert("Profile Not Removed", isPresented: $removalFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Switch other windows away from this profile and unlock it if asked.")
            }
            .alert("Profile Not Saved", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the name and confirm your identity if asked. If another window changed the profile, reopen it.")
            }
        }
        .onDisappear { photos.reset(); saving?.cancel() }
    }

    private func load(_ data: @escaping @MainActor () async -> Data?) {
        photos.load(data) { icon in
            if case .picture(let bytes) = icon { draft.picture = bytes }
        }
    }

    private func save() {
        guard let session = scene.sessionID, saving == nil else { return }
        var value = draft
        value.name = name
        saving = Task {
            // A successful save adds the name to the catalog before the sheet
            // finishes closing. Only resume validation when the editor stays open.
            guard await profiles.save(value, replacing: original, in: session, theme: chosenTheme) else {
                saving = nil
                if !Task.isCancelled { failed = true }
                return
            }
            browser.haptics.play(.tap)
            dismiss()
        }
    }
}

extension BrowserProfiles.Identity {
    var iconDescription: String {
        picture == nil ? symbol.replacingOccurrences(of: ".", with: " ") : "custom image"
    }
}

struct ProfileIcon: View {
    let item: BrowserProfiles.Identity
    let size: CGFloat
    @Environment(\.profileIcons) private var icons
    @Environment(\.browserTheme) private var theme

    var body: some View {
        Group {
            if let data = item.picture {
                ObservingIcons(icons: icons ?? .shared) { icons in
                    FavoriteIcon.picture(data, title: item.name, size: size, icons: icons)
                }
                .clipShape(RoundedRectangle(cornerRadius: size * 0.23))
            } else {
                Image(systemName: item.symbol)
                    .resizable().scaledToFit()
                    .foregroundStyle(theme.tint)
                    .frame(width: size, height: size)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(item.name + ", " + item.iconDescription)
    }
}

/// Symbols are grouped by meaning as well as name, so "work" finds a
/// briefcase and "travel" finds an airplane. No user data leaves the device.
private struct ProfileSymbols: View {
    let choose: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserTheme) private var theme
    @State private var query = ""

    private static let groups = [
        ("People", "person.crop.circle person.fill person.2 person.3 person.3.fill person.and.background.dotted person.text.rectangle person.badge.plus person.wave.2 person.crop.square person.crop.rectangle person.bust person.2.circle person.2.wave.2 person.line.dotted.person person.crop.circle.badge.checkmark face.smiling eyes eye mustache mouth nose ear hand.wave hand.thumbsup hand.raised hands.clap hands.sparkles figure.stand figure.roll figure.2.and.child.holdinghands"),
        ("Work", "briefcase briefcase.fill building building.2 building.columns building.2.crop.circle chart.bar chart.pie chart.line.uptrend.xyaxis chart.xyaxis.line arrow.triangle.branch folder folder.fill folder.badge.plus tray tray.2 archivebox shippingbox doc doc.text doc.on.doc doc.richtext doc.plaintext doc.badge.plus list.bullet list.number checklist calendar calendar.badge.clock clock clock.arrow.circlepath timer stopwatch hourglass alarm deskclock paperclip pin flag bookmark tag envelope paperplane signature pencil pencil.and.ruler highlighter ruler scissors hammer wrench.and.screwdriver gearshape network globe"),
        ("School", "graduationcap studentdesk backpack books.vertical book book.closed book.fill text.book.closed character.book.closed bookmark.fill newspaper note note.text note.text.badge.plus doc.text.magnifyingglass magnifyingglass lightbulb brain brain.head.profile atom function sum percent number infinity plusminus divide multiply equal x.squareroot testtube.2 flask binoculars globe.americas globe.europe.africa globe.asia.australia globe.central.south.asia"),
        ("Travel", "airplane airplane.circle airplane.departure airplane.arrival car car.fill car.2 bus tram tram.fill train.side.front.car ferry sailboat bicycle scooter motorcycle truck.box box.truck cablecar lightrail car.side fuelpump ev.charger road.lanes steeringwheel suitcase suitcase.rolling map map.fill mappin mappin.and.ellipse location location.north signpost.right signpost.left arrow.triangle.turn.up.right.diamond tent tent.2 snowflake mountain.2 beach.umbrella binoculars.fill camera photo.on.rectangle compass.drawing"),
        ("Home", "house house.fill house.lodge house.and.flag building.columns.fill key key.fill lock lock.shield lock.open shield checkmark.shield door.left.hand.open sofa chair chair.lounge bed.double bathtub shower lamp.desk lamp.floor chandelier lightbulb.fill fan fanblades washer dryer refrigerator oven microwave fireplace sink powerplug trash basket gift balloon party.popper birthday.cake"),
        ("Food", "fork.knife cup.and.saucer mug wineglass waterbottle takeoutbag.and.cup.and.straw popcorn carrot birthday.cake.fill frying.pan cooktop"),
        ("Nature", "leaf leaf.fill leaf.circle tree tree.fill camera.macro rosette microbe ladybug ant bird fish lizard tortoise hare dog cat pawprint pawprint.fill fossil.shell sun.max sun.min sunrise sunset moon moon.stars sparkles star star.fill star.circle star.square staroflife rainbow cloud cloud.sun cloud.rain cloud.snow cloud.bolt cloud.moon cloud.fog wind tornado hurricane snow drop drop.fill flame flame.fill bolt bolt.fill water.waves wave.3.right umbrella thermometer.medium thermometer.sun"),
        ("Music & Art", "music.note music.note.list music.mic pianokeys tuningfork metronome hifispeaker headphones airpods mic radio waveform waveform.circle speaker.wave.3 play.circle pause.circle record.circle video film film.stack movieclapper tv ticket theatermasks photo photo.stack photo.artframe camera.fill camera.aperture camera.viewfinder paintpalette paintbrush paintbrush.pointed pencil.tip scribble scribble.variable crop lasso eyedropper circle.hexagongrid"),
        ("Sports & Games", "gamecontroller gamecontroller.fill dice dice.fill puzzlepiece puzzlepiece.extension checkerboard.rectangle suit.spade.fill suit.club.fill suit.heart.fill suit.diamond.fill trophy medal flag.checkered sportscourt soccerball basketball football baseball volleyball tennisball tennis.racket hockey.puck cricket.ball rugbyball surfboard dumbbell figure.walk figure.run figure.hiking figure.outdoor.cycle figure.pool.swim figure.yoga figure.dance figure.skiing.downhill figure.soccer figure.basketball figure.golf figure.tennis figure.boxing figure.climbing figure.cooldown"),
        ("Technology", "desktopcomputer display macbook laptopcomputer macpro.gen3 iphone ipad applewatch computermouse keyboard printer scanner externaldrive internaldrive opticaldisc server.rack memorychip cpu fanblades.fill desktopcomputer.and.arrow.down terminal chevron.left.forwardslash.chevron.right command option shift return delete.left at number.circle wifi antenna.radiowaves.left.and.right dot.radiowaves.left.and.right personalhotspot battery.100 flashlight.on.fill qrcode barcode web.camera video.fill message bubble.left bubble.left.and.bubble.right ellipsis.bubble bell phone phone.fill lock.rectangle.stack"),
        ("Shopping & Health", "cart cart.fill bag bag.fill handbag wallet.pass creditcard dollarsign.circle eurosign.circle banknote building.columns.circle suitcase.cart storefront gift.fill heart heart.fill heart.circle heart.text.square heart.slash cross cross.case stethoscope pill pills bandage syringe medical.thermometer lungs eye.fill eyeglasses sunglasses tshirt hanger shoe crown watchface.applewatch.case"),
        ("Shapes", "circle circle.fill circle.dotted circle.dashed circle.grid.2x2 square square.fill square.stack square.on.square square.grid.2x2 rectangle rectangle.fill capsule oval triangle triangle.fill diamond diamond.fill pentagon hexagon octagon seal seal.fill shield.fill rhombus plus.circle minus.circle checkmark.circle xmark.circle questionmark.circle exclamationmark.circle info.circle a.circle b.circle c.circle 1.circle 2.circle 3.circle arrow.up.circle arrow.down.circle arrow.left.circle arrow.right.circle arrow.triangle.2.circlepath target scope viewfinder smallcircle.filled.circle infinity.circle timelapse")
    ].map { (title: $0.0, symbols: $0.1.split(separator: " ").map(String.init)) }

    var body: some View {
        let matches = SettingsPage.matcher(for: query)
        let results = Self.groups.compactMap { group -> (title: String, symbols: [String])? in
            let symbols = group.symbols.filter { matches(group.title + " " + $0.replacingOccurrences(of: ".", with: " ")) }
            return symbols.isEmpty ? nil : (group.title, symbols)
        }
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 52))], spacing: 8) {
                ForEach(results, id: \.title) { group in
                    Section {
                        ForEach(group.symbols, id: \.self) { symbol in
                            BrowserControl(title: symbol.replacingOccurrences(of: ".", with: " "), symbol: symbol) {
                                choose(symbol)
                                dismiss()
                            }
                            .frame(minWidth: 48, minHeight: 48)
                            .background(theme.panel, in: RoundedRectangle(cornerRadius: 12))
                        }
                    } header: {
                        Text(group.title).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding()
        }
        .overlay {
            if results.isEmpty {
                ContentUnavailableView {
                    EmptyScene(symbol: "magnifyingglass")
                    Text("No matching symbols")
                }
            }
        }
        .settingsPage("Profile Icon")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search symbols")
    }
}
