import CoreGraphics
import Testing
import XenonCore

@Suite("Browser window layout")
struct BrowserLayoutTests {
    @Test(arguments: [
        (CGFloat(350), 2), (415.5, 2), (629.0, 2), (659.5, 2), (660.0, 3), (720.0, 3)
    ])
    func startPageCardsFitTheAvailableWidth(width: CGFloat, columns: Int) {
        #expect(BrowserLayout.cardColumns(3, availableWidth: width, accessibilityText: false) == columns)
        #expect(BrowserLayout.cardColumns(3, availableWidth: width, accessibilityText: true) == columns - 1)
    }

    @Test func infoBubblesChooseAnEdgeInsideThePane() {
        let pane = CGSize(width: 360, height: 640)
        let button = CGRect(x: 205, y: 285, width: 44, height: 44)
        let above = BrowserLayout.infoPopover(in: pane, button: button, avoiding: [button], height: 112)
        #expect(above.vertical && above.frame.maxY <= button.minY)
        let top = button.offsetBy(dx: 0, dy: -250)
        let below = BrowserLayout.infoPopover(in: pane, button: top, avoiding: [top], height: 112)
        #expect(below.vertical && below.frame.minY >= top.maxY)
        let large = BrowserLayout.infoPopover(in: pane, button: top, avoiding: [top], height: 900)
        #expect(large.frame.maxY <= pane.height && large.frame.minY >= top.maxY)
        let crowded = BrowserLayout.infoPopover(in: CGSize(width: 720, height: 640), button: button,
            avoiding: [button.offsetBy(dx: 0, dy: -48), button.offsetBy(dx: 0, dy: 48)], height: 112)
        #expect(!crowded.vertical && crowded.frame.minX > button.maxX)

        // Wrapping at the side width makes the text taller and reaches the next column's button.
        let neighbor = button.offsetBy(dx: 160, dy: 80)
        let targets = [button.offsetBy(dx: 0, dy: -48), button.offsetBy(dx: 0, dy: 48), neighbor]
        for height: CGFloat in [112, 200] {
            let panel = BrowserLayout.infoPopover(in: CGSize(width: 720, height: 640), button: button,
                                                  avoiding: targets, height: height)
            #expect(panel.frame.width == BrowserLayout.popoverWidth)
            #expect(panel.frame.maxY <= neighbor.minY)
            #expect(panel.frame.minY < button.midY && panel.frame.maxY > button.midY)
        }
    }

    @Test func aStartPagePreviewBuildsOnlyTheFavoritesItsCardCanShow() {
        // An iPad Pro 11-inch card in portrait: the 700-point column less its margins, and the card's height below
        // the header. Its grid shows 8 tiles of at least 68 points a row, a row every 96 points: 11 rows in view.
        let card = BrowserLayout.previewFavorites(width: 660, below: 1_028, tile: 68, row: 80)
        #expect(card >= 8 * 11)
        #expect(card < 180, "A large library must not build every favorite in each card")
        // A page scrolled down shows rows further down its list.
        #expect(BrowserLayout.previewFavorites(width: 660, below: 1_028 + 400, tile: 68, row: 80) >= 8 * 15)
    }

    /// A window has no size before its first layout and can lose one side while it is resized.
    @Test(arguments: [CGSize.zero, CGSize(width: 390, height: 0), CGSize(width: 0, height: 844)])
    func aPageWithNoSizeYetStaysFiniteInItsCard(screen: CGSize) {
        let aspect = BrowserLayout.pageAspect(screen)
        #expect(aspect.isFinite && aspect > 0)
        let card = CGRect(x: 40, y: 90, width: 200, height: 400)
        #expect(BrowserLayout.flight(of: CGRect(origin: .zero, size: screen), onto: card, zoom: 0) == .identity)
    }

    @Test func aPageFliesBetweenItsCardAndTheScreen() {
        let screen = CGRect(x: 0, y: -60, width: 400, height: 800)
        let card = CGRect(x: 40, y: 90, width: 200, height: 400)
        let page = CGRect(origin: .zero, size: screen.size)
        #expect(page.applying(BrowserLayout.flight(of: screen, onto: card, zoom: 0)) == card)
        #expect(page.applying(BrowserLayout.flight(of: screen, onto: card, zoom: 1)) == screen)
    }

    @Test func tabPullBuildsFeedbackBeforeTheSnapWithoutBuzzingOnReversal() {
        var peak = BrowserLayout.PullStage.resting
        let stages = [0.05, 0.2, 0.5, 0.85, 0.85, 0.25, 1, 0.96].map { pull in
            peak = BrowserLayout.tabPullImpact(pull, after: peak)
            return peak
        }
        #expect(stages == [.resting, .first, .middle, .last, .last, .last, .armed, .armed])
    }

    @Test func flicksCarryAcrossTabsButOnlyADeliberatePullCanArmCloseAll() {
        let wide = BrowserLayout.tabStack(from: 1, count: 2, step: 620, drag: 130)
        #expect(wide.target == 0)
        let short = BrowserLayout.tabStack(from: 1, count: 2, step: 620, drag: 35)
        #expect(short.target == 1)
        let flick = BrowserLayout.tabStack(from: 3, count: 5, step: 200, drag: 160, velocity: 2_200)
        #expect(flick.target == 1)
        let first = BrowserLayout.tabStack(from: 1, count: 5, step: 200, drag: 240, velocity: 3_000)
        #expect(first.target == 0)
        #expect(first.pull < 1)
        let pull = BrowserLayout.tabStack(from: 1, count: 5, step: 200, drag: 400)
        #expect(pull.pull >= 1)
        #expect(pull.position > -1 && pull.position < 0)
        let last = BrowserLayout.tabStack(from: 4, count: 5, step: 200, drag: -500)
        #expect(last.target == 4 && last.pull == 0)
        #expect(last.position < 4.5)
    }

    @Test func sideBySideTabGridsClearTheSameStatusBand() {
        let screen = CGSize(width: 951, height: 669)
        let half = CGSize(width: 469, height: 669)
        let floating = CGSize(width: 469, height: 562)
        // Left alone, right alone, or the status area changing during a transition.
        for top: CGFloat in [0, 34, 82] {
            #expect(BrowserLayout.overviewTop(in: half, screen: screen, safeTop: top) == 82)
        }
        #expect(BrowserLayout.overviewTop(in: half, screen: screen, safeTop: 96) == 96)
        #expect(BrowserLayout.overviewTop(in: floating, screen: screen, safeTop: 0) == 0)
        #expect(BrowserLayout.overviewTop(in: screen, screen: screen, safeTop: 0) == 0)
        let heading = BrowserLayout.topToolbarLane(span: 0...469, width: 469, safeTop: 0,
                                                   exclusions: [], headerPadding: 82)
        #expect(heading == CGRect(x: 0, y: -68, width: 469, height: 68))
    }

    @Test(arguments: [(CGSize(width: 466, height: 678), true), (CGSize(width: 669, height: 951), false),
                      (CGSize(width: 385, height: 640), true), (CGSize(width: 834, height: 1210), false)])
    func rotatingTheWindowPreservesItsToolbarMode(_ window: CGSize, compact: Bool) {
        #expect(BrowserLayout.usesCompactToolbar(in: window) == compact)
        #expect(BrowserLayout.usesCompactToolbar(in: CGSize(width: window.height, height: window.width)) == compact)
    }

    @Test func addressLaneIsTheWidestFreeRunOfTheStatusBand() {
        let status = CGRect(x: 817, y: 0, width: 134, height: 82)
        func lane(_ span: ClosedRange<CGFloat>, width: CGFloat = 951, _ exclusions: [CGRect]) -> CGRect? {
            BrowserLayout.topToolbarLane(span: span, width: width, safeTop: 82, exclusions: exclusions)
        }
        #expect(lane(0...951, [status]) == CGRect(x: 0, y: -68, width: 817, height: 68))
        // Each pane of a split has the part of the band above it.
        #expect(lane(0...470, [status]) == CGRect(x: 0, y: -68, width: 470, height: 68))
        #expect(lane(481...951, [status]) == CGRect(x: 481, y: -68, width: 336, height: 68))
        // The cover reports its camera inside the status cluster.
        let camera = CGRect(x: 399.7, y: 29.3, width: 37, height: 37)
        #expect(lane(0...466, width: 466, [camera, CGRect(x: 276, y: 0, width: 190, height: 82)])
                == CGRect(x: 0, y: -68, width: 276, height: 68))
        // An iPhone Duo on iOS 27.3: the cover, the cover on its side with only the camera in the band, and unfolded.
        #expect(lane(0...466, width: 466, [camera, CGRect(x: 266, y: 0, width: 200, height: 82)])
                == CGRect(x: 0, y: -68, width: 266, height: 68))
        #expect(lane(0...678, width: 678, [CGRect(x: 0, y: 0, width: 84, height: 82)])
                == CGRect(x: 84, y: -68, width: 594, height: 68))
        #expect(lane(0...951, [CGRect(x: 807, y: 0, width: 144, height: 82)])
                == CGRect(x: 0, y: -68, width: 807, height: 68))
        // A centred island, a band with no cluster, and a run too narrow for the pill leave no lane.
        #expect(lane(0...393, width: 393, [CGRect(x: 133, y: 34, width: 126, height: 37)]) == nil)
        #expect(lane(0...951, []) == nil)
        #expect(lane(700...951, [status]) == nil)
    }

    @Test func aTopAddressStartsPastTheButtonsOfASmallWindow() {
        // An iPad window 413pt wide on iPadOS 27.3, 10pt of it above the pane, and one tiled to 600pt.
        let floating = CGSize(width: 413, height: 466), tiled = CGSize(width: 600, height: 669)
        func address(_ pane: CGSize, _ buttons: CGRect, editing: Bool = false) -> CGRect {
            let reach = BrowserLayout.windowControlsReach([buttons], pane: pane)
            return BrowserLayout.addressFrame(pane: pane, lane: nil, atTop: true, editing: editing, windowControls: reach)
        }
        let small = CGRect(x: 21.5, y: 11.5, width: 41, height: 22), large = CGRect(x: 21, y: 11, width: 41, height: 22)
        #expect(address(floating, small).minX == small.maxX + 8)
        #expect(address(floating, small, editing: true) == CGRect(x: 70.5, y: 8, width: 326.5, height: 46))
        #expect(address(tiled, large) == CGRect(x: 120, y: 8, width: 360, height: 46))
        // The status row covers the width of a pane, and is not a window button.
        #expect(BrowserLayout.windowControlsReach([CGRect(x: 0, y: -32, width: 834, height: 32)],
                                                  pane: CGSize(width: 834, height: 1158)) == 0)
    }

    @Test(arguments: [CGFloat(240), 320], [4, 8])
    func narrowAddressesKeepTheirOwnRowWhenMovedAside(width: CGFloat, slots: Int) {
        let pane = CGSize(width: width, height: 720)
        for top in [true, false] {
            func controls(aside: Bool) -> BrowserLayout.Controls {
                BrowserLayout.controls(pane: pane, lane: nil, addressAtTop: top, windowControls: 62,
                                       atBottom: false, beside: false, onRight: true, fraction: top ? 1 : 0,
                                       handle: true, aside: aside) { room, _ in min(room, slots) }
            }
            let home = controls(aside: false), moved = controls(aside: true)
            #expect(!moved.address.intersects(home.buttons))
            #expect(!moved.address.intersects(home.address))
            #expect(moved.address.width >= 220)
            #expect(moved.address.minX >= 0 && moved.address.maxX <= width)
            #expect(!moved.address.intersects(moved.buttons))
            #expect(!moved.address.intersects(CGRect(x: 21, y: 11, width: 41, height: 22)))
        }
        let blocked = BrowserLayout.addressFrame(pane: pane, lane: nil, atTop: true, windowControls: width)
        #expect(blocked.size.width >= 0 && !blocked.isNull)
    }

    @Test func addressPillSitsInTheLaneOrFloatsInsideThePane() {
        let cover = CGSize(width: 466, height: 562)
        let lane = CGRect(x: 0, y: -68, width: 276, height: 68)
        #expect(BrowserLayout.addressFrame(pane: cover, lane: lane, atTop: true)
                == CGRect(x: 16, y: -57, width: 244, height: 46))
        // A wide lane centres the pill on the pane.
        let open = BrowserLayout.addressFrame(pane: CGSize(width: 951, height: 553),
                                              lane: CGRect(x: 0, y: -68, width: 817, height: 68), atTop: true)
        #expect(open == CGRect(x: 295.5, y: -57, width: 360, height: 46))
        let bottom = BrowserLayout.addressFrame(pane: cover, lane: lane, atTop: false)
        #expect(bottom.maxY == cover.height - 2)
        #expect(bottom.midX == cover.width / 2)
        #expect(BrowserLayout.addressFrame(pane: cover, lane: nil, atTop: true).minY == 8)
        // Editing takes the pane's width, so a pill in the lane leaves it for the pane.
        #expect(BrowserLayout.addressFrame(pane: cover, lane: nil, atTop: false, editing: true).width == 434)
        #expect(BrowserLayout.addressFrame(pane: cover, lane: lane, atTop: true, editing: true)
                == CGRect(x: 16, y: 8, width: 434, height: 46))
        // Over a home indicator the resting pill dips toward it; a keyboard or an edit keeps it inside.
        let dipped = { (safeBottom: CGFloat, editing: Bool) in
            BrowserLayout.addressFrame(pane: cover, lane: nil, atTop: false, editing: editing,
                                       safeBottom: safeBottom).maxY - cover.height
        }
        #expect(dipped(34, false) == 8)
        #expect(dipped(20, false) == -2)
        #expect(dipped(336, false) == -2)
        #expect(dipped(34, true) == -2)
    }

    @Test(arguments: [true, false], [0, 3, 7])
    func buttonPillStaysOnItsEdgeClearOfTheAddress(addressAtTop: Bool, buttons: Int) {
        let pane = CGSize(width: 466, height: 562)
        let address = BrowserLayout.addressFrame(pane: pane, lane: nil, atTop: addressAtTop)
        for fraction: CGFloat in [-1, 0, 0.5, 1, 2] {
            let right = BrowserLayout.pillFrame(onRight: true, fraction: fraction, pane: pane, address: address,
                                                buttons: buttons)
            let left = BrowserLayout.pillFrame(onRight: false, fraction: fraction, pane: pane, address: address,
                                               buttons: buttons)
            #expect(right.height == CGFloat(buttons + 1) * 44 + 2)
            #expect(right.maxX == pane.width - 21)
            #expect(left.minX == 21)
            #expect(CGRect(origin: .zero, size: pane).contains(right))
            #expect(right.minY >= address.maxY + 10 || right.maxY <= address.minY - 10)
        }
    }

    @Test(arguments: [true, false])
    func aPaneHasRoomForAsManyPillButtonsAsFitBesideTheHandle(addressAtTop: Bool) {
        // The folded display, and a phone on its side.
        for (pane, room) in [(CGSize(width: 466, height: 562), 10), (CGSize(width: 880, height: 370), 5)] {
            let address = BrowserLayout.addressFrame(pane: pane, lane: nil, atTop: addressAtTop)
            let offered = { (handle: Bool) in
                BrowserLayout.controls(pane: pane, lane: nil, addressAtTop: addressAtTop, atBottom: false, beside: true,
                                       onRight: true, fraction: 1, handle: handle) { room, _ in room }.room
            }
            #expect(offered(true) == room)
            // A pill of that many stands inside the pane clear of the address, and one more would not.
            let fits = { (slots: Int) in
                let pill = BrowserLayout.pillFrame(onRight: true, fraction: 1, pane: pane, address: address, buttons: slots)
                return CGRect(origin: .zero, size: pane).contains(pill)
                    && (pill.minY >= address.maxY + 10 || pill.maxY <= address.minY - 10)
            }
            #expect(fits(room))
            #expect(!fits(room + 1))
            // A pill without its handle has that slot for one more button, and is no taller for it.
            #expect(offered(false) == room + 1)
            #expect(BrowserLayout.pillSize(buttons: room + 1, handle: false) == BrowserLayout.pillSize(buttons: room))
        }
        #expect(BrowserLayout.barRoom(pane: CGSize(width: 466, height: 562)) == 9)
    }

    @Test func bottomButtonBarSharesTheBottomEdgeWithTheAddress() {
        let folded = CGSize(width: 466, height: 562), open = CGSize(width: 951, height: 600)
        func bar(_ pane: CGSize, atTop: Bool, beside: Bool) -> (bar: CGRect, address: CGRect, rest: CGRect) {
            let rest = BrowserLayout.addressFrame(pane: pane, lane: nil, atTop: atTop)
            let placed = BrowserLayout.bottomBar(pane: pane, slots: 4, address: rest, beside: beside)
            return (placed.bar, placed.address, rest)
        }
        // An address at the top keeps its place, and the bar is centred on the bottom edge.
        let apart = bar(folded, atTop: true, beside: true)
        #expect(apart.address == apart.rest)
        #expect(apart.bar.midX == folded.width / 2)
        #expect(apart.bar.maxY == folded.height - 2)
        // Both at the bottom: the bar takes the edge and the address moves above it.
        let stacked = bar(folded, atTop: false, beside: true)
        #expect(stacked.bar.minY == stacked.rest.minY)
        #expect(stacked.address.maxY == stacked.bar.minY - 8)
        #expect(stacked.address.width == stacked.rest.width)
        // Where a row has the room and the setting asks for it, they sit side by side.
        let row = bar(open, atTop: false, beside: true)
        #expect(row.bar.minY == row.address.minY)
        #expect(row.bar.minX == row.address.maxX + 10)
        #expect(row.address.minX + row.bar.maxX == open.width)
        #expect(bar(open, atTop: false, beside: false).address.maxY < row.address.minY)
    }

    /// The bundled changelog's next-release link and a page's corner and footer targets lie under the controls
    /// at rest. Moved aside, no control covers any place a resting control covered, on a phone, a folded Duo
    /// or an open display, whatever edges the controls were given.
    @Test(arguments: [CGSize(width: 390, height: 763), CGSize(width: 466, height: 562),
                      CGSize(width: 951, height: 600), CGSize(width: 1180, height: 776)])
    func controlsMovedAsideUncoverEveryPlaceTheyRestedOn(pane: CGSize) {
        // With no status band to stand in, and with one free beside a corner status cluster.
        for lane in [nil, CGRect(x: 0, y: -68, width: pane.width - 134, height: 68)] {
            for atTop in [true, false] {
                for atBottom in [true, false] {
                    for onRight in [true, false] {
                        func controls(aside: Bool) -> BrowserLayout.Controls {
                            BrowserLayout.controls(pane: pane, lane: lane, addressAtTop: atTop, safeBottom: 34,
                                                   atBottom: atBottom, beside: true, onRight: onRight, fraction: 1,
                                                   handle: !atBottom, aside: aside) { room, _ in min(room, 4) }
                        }
                        let rest = controls(aside: false), aside = controls(aside: true)
                        for covered in [rest.address, rest.buttons] {
                            #expect(aside.address.intersection(covered).isEmpty)
                            #expect(aside.buttons.intersection(covered).isEmpty)
                        }
                        // The non-scrolling edge fixture also has targets on the opposite side.
                        for x in [CGFloat(4), pane.width - 124] {
                            for y in [CGFloat(60), pane.height - 92] {
                                let corner = CGRect(x: x, y: y, width: 120, height: 44)
                                #expect(aside.buttons.intersection(corner).isEmpty)
                            }
                        }
                        // Aside, the controls still stand inside the pane, clear of each other, with a button or more.
                        #expect(CGRect(origin: .zero, size: pane).contains(aside.buttons))
                        #expect(aside.room > 0)
                        #expect(aside.address.intersection(aside.buttons).isEmpty)
                    }
                }
            }
        }
    }

    /// A bottom address moved aside rests where a top address does: in the free status band beside the clock,
    /// and inside the pane only where the window has no such band.
    @Test(arguments: [true, false])
    func anAddressMovedAsideFromTheBottomTakesTheStatusBand(atBottom: Bool) {
        let cover = CGSize(width: 466, height: 562)
        let lane = CGRect(x: 0, y: -68, width: 276, height: 68)
        func address(lane: CGRect?, aside: Bool) -> CGRect {
            BrowserLayout.controls(pane: cover, lane: lane, addressAtTop: false, safeBottom: 34, atBottom: atBottom,
                                   beside: true, onRight: true, fraction: 1, handle: !atBottom, aside: aside) { room, _ in min(room, 4) }
                .address
        }
        #expect(address(lane: lane, aside: true) == CGRect(x: 16, y: -57, width: 244, height: 46))
        #expect(address(lane: nil, aside: true).minY == 8)
        // At rest at the bottom, the band above changes nothing.
        #expect(address(lane: lane, aside: false) == address(lane: nil, aside: false))
    }

    @Test func controlsAtRestStandWhereTheirStoredEdgesPutThem() {
        let pane = CGSize(width: 466, height: 562)
        let address = BrowserLayout.addressFrame(pane: pane, lane: nil, atTop: false)
        let side = BrowserLayout.controls(pane: pane, lane: nil, addressAtTop: false, atBottom: false, beside: true,
                                          onRight: true, fraction: 0.5, handle: true) { _, _ in 4 }
        #expect(side.address == address)
        #expect(side.room == 10)
        #expect(side.buttons == BrowserLayout.pillFrame(onRight: true, fraction: 0.5, pane: pane, address: address,
                                                        buttons: 4))
        let bar = BrowserLayout.controls(pane: pane, lane: nil, addressAtTop: false, atBottom: true, beside: true,
                                         onRight: true, fraction: 0.5, handle: false) { _, _ in 4 }
        #expect(bar.bar)
        #expect(bar.buttons == BrowserLayout.bottomBar(pane: pane, slots: 4, address: address, beside: true).bar)
    }

    /// The Browser Layout each window resolves to, given what the folded and the open display have stored.
    @Test(arguments: [("Xenon", "Classic Browser"), ("Classic Browser", "Xenon"), ("Classic Browser", "Classic Browser"),
                      ("Xenon", "Xenon")])
    func eachDuoDisplayKeepsItsOwnBrowserLayout(folded: String, open: String) {
        let cover = CGSize(width: 466, height: 678), inner = CGSize(width: 951, height: 669)
        var last: ToolbarLayout?
        func style(_ window: CGSize, on screen: CGSize?) -> String {
            let display = ToolbarLayout(screen: screen, window: window, last: last)
            last = display
            return BrowserStyle(stored: display == .compact ? folded : open).rawValue
        }
        func turned(_ size: CGSize) -> CGSize { CGSize(width: size.height, height: size.width) }
        #expect(style(cover, on: cover) == folded)
        #expect(style(turned(cover), on: turned(cover)) == folded)
        #expect(style(inner, on: inner) == open)
        #expect(style(turned(inner), on: turned(inner)) == open)
        // Xenon beside another app, and a small floating window, on the open display.
        #expect(style(CGSize(width: 469, height: 669), on: inner) == open)
        #expect(style(CGSize(width: 385, height: 500), on: inner) == open)
        // The screen can go missing, or still be the last one, while the device folds.
        #expect(style(CGSize(width: 469, height: 669), on: nil) == open)
        #expect(style(cover, on: cover) == folded)
        #expect(style(cover, on: .zero) == folded)
        #expect(style(inner, on: cover) == open)
        #expect(style(inner, on: nil) == open)
    }

    @Test func aDeviceThatDoesNotFoldHasOneBrowserLayout() {
        let phone = CGSize(width: 402, height: 874), pad = CGSize(width: 834, height: 1210)
        for window in [phone, CGSize(width: 874, height: 402)] {
            #expect(ToolbarLayout(screen: phone, window: window, last: nil) == .compact)
        }
        for window in [pad, CGSize(width: 1210, height: 834), CGSize(width: 413, height: 466), CGSize(width: 600, height: 834)] {
            #expect(ToolbarLayout(screen: pad, window: window, last: nil) == .wide)
        }
        #expect(ToolbarLayout(screen: nil, window: phone, last: nil) == .compact)
        for unknown in [nil, "", "Safari"] { #expect(BrowserStyle(stored: unknown) == .xenon) }
    }

    /// The row Classic Browser lays out in a pane, with the buttons it shows there.
    private func classicRow(_ pane: CGSize, window: ToolbarLayout, lane: CGRect? = nil, storedTop: Bool = false,
                            safeBottom: CGFloat = 0, windowControls: CGFloat = 0, atBottom: Bool = false,
                            aside: Bool = false) -> BrowserLayout.Controls {
        let address = BrowserStyle.classic.address(storedTop: storedTop, window: window, pane: pane, lane: lane)
        let buttons = ToolbarButton.classic(addressAtTop: address.atTop)
        return BrowserLayout.controls(pane: pane, lane: address.lane, addressAtTop: address.atTop, safeBottom: safeBottom,
                                      windowControls: windowControls, atBottom: atBottom, beside: false, onRight: true,
                                      fraction: 0.5, handle: true, aside: aside,
                                      classic: (buttons.leading.slots(forward: true), buttons.trailing.slots(forward: true))) { room, _ in
            min(room, 4)
        }
    }

    /// The cover less its status band and home indicator, a phone, a phone on its side, and half of the open display.
    @Test(arguments: [(CGSize(width: 466, height: 562), ToolbarLayout.compact), (CGSize(width: 393, height: 760), .compact),
                      (CGSize(width: 750, height: 380), .compact), (CGSize(width: 475, height: 553), .wide)])
    func classicRestsInOneRowAlongTheBottomOfANarrowPane(pane: CGSize, window: ToolbarLayout) throws {
        // The edge stored for Xenon's address, and its status band, change nothing.
        let lane = CGRect(x: 0, y: -68, width: pane.width - 134, height: 68)
        for storedTop in [true, false] {
            let row = classicRow(pane, window: window, lane: lane, storedTop: storedTop, safeBottom: 34)
            let trailing = try #require(row.trailing)
            #expect(!row.addressAtTop)
            #expect(row.buttons.minX == 16 && trailing.maxX == pane.width - 16)
            #expect(row.address.minX >= row.buttons.maxX + 8 && row.address.maxX <= trailing.minX - 8)
            #expect(row.address.width >= 180)
            #expect([row.buttons.minY, trailing.minY] == [row.address.minY, row.address.minY])
            #expect(row.address.maxY == pane.height + 8, "At rest the row dips toward the home indicator")
            #expect(row.bottomReach(in: pane, hasButtons: true) == pane.height - row.address.minY)
        }
        // Over a keyboard the row stays inside the pane.
        #expect(classicRow(pane, window: window, safeBottom: 336).address.maxY == pane.height - 2)
    }

    @Test func classicRestsInOneRowAtTheTopOfAWidePane() throws {
        // The open display's status cluster leaves a lane 807 points wide, and the address is centred on the pane.
        let open = CGSize(width: 951, height: 553), lane = CGRect(x: 0, y: -68, width: 807, height: 68)
        let banded = classicRow(open, window: .wide, lane: lane)
        #expect(banded.addressAtTop)
        #expect(banded.address == CGRect(x: 295.5, y: -57, width: 360, height: 46))
        #expect(banded.buttons == CGRect(x: 16, y: -57, width: 134, height: 46))
        #expect(banded.trailing == CGRect(x: 701, y: -57, width: 90, height: 46))
        #expect(banded.bottomReach(in: open, hasButtons: true) == 0)
        // An iPad has no such band. The row starts past a small window's own buttons, and still fits beside them.
        let pad = classicRow(CGSize(width: 1180, height: 776), window: .wide)
        #expect(pad.address == CGRect(x: 410, y: 8, width: 360, height: 46))
        let small = classicRow(CGSize(width: 600, height: 669), window: .wide, windowControls: 62)
        #expect(small.buttons.minX == 70)
        #expect(small.address.minX == small.buttons.maxX + 8)
        #expect(small.address.maxX == (try #require(small.trailing)).minX - 8)
        // A band with room for an address alone is too narrow for the row.
        let crowded = classicRow(CGSize(width: 600, height: 553), window: .wide, lane: CGRect(x: 0, y: -68, width: 336, height: 68))
        #expect(crowded.address.minY == 8)
    }

    /// Classic Browser has no side edge: hidden, it leaves the host pill on the row's own edge, whatever Xenon's
    /// controls would leave, and Move Aside and Xenon's saved places do not move it.
    @Test(arguments: [(CGSize(width: 466, height: 562), ToolbarLayout.compact), (CGSize(width: 951, height: 553), .wide)])
    func classicNeverStandsOnASideEdge(pane: CGSize, window: ToolbarLayout) {
        let rest = classicRow(pane, window: window)
        for atBottom in [true, false] {
            #expect(classicRow(pane, window: window, atBottom: atBottom, aside: true) == rest)
        }
        #expect(rest.bar)
        for stored in HiddenToolbars.allCases {
            #expect(rest.hidden(stored) == .addressPill && rest.hidden(stored, typing: true) == .addressPill)
        }
        #expect(rest.address.contains(rest.recallPillCenter))
        let reach = BrowserLayout.pageBottom(pane: pane, placement: rest, hasButtons: true, safeBottom: 34,
                                             keyboard: false, previousExpanded: 0,
                                             controls: .away, editing: false, hidden: .edgeTab)
        #expect((BrowserLayout.recallTop(placement: rest, hidden: .edgeTab) != nil) == rest.addressAtTop)
        #expect((reach.obscured > 0) == !rest.addressAtTop)
    }

    @Test func droppedButtonPillRestsOnTheNearerEdgeAtThatHeight() {
        let pane = CGSize(width: 466, height: 562)
        let address = BrowserLayout.addressFrame(pane: pane, lane: nil, atTop: false)
        let rest = BrowserLayout.pillRest(droppedAt: CGPoint(x: 120, y: 300), pane: pane, address: address)
        let frame = BrowserLayout.pillFrame(onRight: rest.onRight, fraction: rest.fraction, pane: pane,
                                            address: address)
        #expect(!rest.onRight)
        #expect(frame.midY == 300)
        // A drop past the end of the travel stops at the address pill.
        let low = BrowserLayout.pillRest(droppedAt: CGPoint(x: 400, y: 560), pane: pane, address: address)
        #expect(low.onRight)
        #expect(low.fraction == 1)
    }

    @Test func toolbarsTuckAwayOnTheWayDownAndReturnOnTheWayUp() {
        #expect(ToolbarHiding.onScroll.scrolledDown(from: .shown) == .tucked)
        #expect(ControlsVisibility.tucked.scrolledUp == .shown)
        // Sent away, they wait for a tap whichever way the page scrolls.
        #expect(ToolbarHiding.untilTapped.scrolledDown(from: .shown).scrolledUp == .away)
        #expect(ToolbarHiding.onScroll.scrolledDown(from: .away) == .away)
        #expect(ToolbarHiding.never.scrolledDown(from: .shown) == .shown)
    }

    @Test func onlyAPageThatScrollsHidesTheToolbars() {
        let hiding = ToolbarHiding.onScroll
        #expect(hiding.dragged(.shown, from: 0, to: 40, within: 0...900) == .tucked)
        #expect(hiding.dragged(.shown, from: 0, to: 20, within: 0...900) == nil)
        // A page one screen tall only stretches, and so does the end of a long one.
        #expect(hiding.dragged(.shown, from: 0, to: 60, within: 0...0) == nil)
        #expect(hiding.dragged(.shown, from: 890, to: 950, within: 0...900) == nil)
        // Any pull back brings them out, at the top of the page too.
        #expect(hiding.dragged(.tucked, from: 400, to: 380, within: 0...900) == .shown)
        #expect(hiding.dragged(.tucked, from: 0, to: -20, within: 0...900) == .shown)
    }

    @Test(arguments: [
        (CGSize(width: 382, height: 580), false), (CGSize(width: 594, height: 368), false),
        (CGSize(width: 385, height: 571), false), (CGSize(width: 669, height: 867), true),
        (CGSize(width: 951, height: 585), true), (CGSize(width: 951, height: 190), true),
        (CGSize(width: 678, height: 466), false), (CGSize(width: 669, height: 951), true),
        (CGSize(width: 699, height: 390), false), (CGSize(width: 700, height: 390), true),
        (CGSize(width: 844, height: 390), true), (CGSize(width: 640, height: 550), true),
    ])
    func splitFollowsWindowSize(_ size: CGSize, canSplit: Bool) {
        let single = BrowserLayout(size: size, division: nil, split: false)
        #expect(single.supportsSplit == canSplit)
        #expect(single.primary.size == size)
        #expect(single.chrome == single.primary)
        #expect(single.companion == nil)
        let split = BrowserLayout(size: size, division: nil, split: true)
        if canSplit {
            #expect(split.companion?.maxX == size.width)
            #expect(split.primary.maxX == split.companion?.minX)
        } else {
            #expect(split.companion == nil)
            #expect(split.primary.size == size)
        }
    }

    @Test func bookKeepsControlsTogetherOnTheChosenSide() {
        let book = CGSize(width: 951, height: 553)
        let hinge = CGRect(x: 455.5, y: -82, width: 40, height: 669)
        for right in [false, true] {
            let layout = BrowserLayout(size: book, division: hinge, split: false, onRight: right)
            let leaf = CGRect(x: right ? 495.5 : 0, y: 0, width: 455.5, height: 553)
            #expect(layout.chrome == leaf)
            #expect(layout.content(addressAtTop: true) == leaf)
            #expect(layout.content(addressAtTop: false) == leaf)
        }
    }

    @Test func laptopKeepsTheRailBelowTheFoldAndRowsAtTheWindowEdges() {
        let size = CGSize(width: 669, height: 835)
        let seam = CGRect(x: 0, y: 373.5, width: 669, height: 40)
        let layout = BrowserLayout(size: size, division: seam, split: false)
        #expect(layout.chrome == CGRect(origin: .zero, size: size))
        #expect(layout.content(addressAtTop: true).maxY == seam.minY)
        #expect(layout.content(addressAtTop: false).minY == seam.maxY)
        for top in [false, true] {
            for bottom in [false, true] {
                let controls = BrowserLayout.controls(pane: layout.chrome.size, lane: nil, addressAtTop: top,
                                                      atBottom: bottom, beside: false, onRight: true, fraction: 0,
                                                      handle: !bottom, railTop: layout.railTop) { room, _ in min(7, room) }
                #expect(controls.buttons.minY > seam.maxY)
                #expect(controls.buttons.maxY <= size.height)
                #expect(!controls.buttons.intersects(controls.address))
                if top { #expect(controls.address.maxY < seam.minY) }
                else { #expect(controls.address.minY > seam.maxY) }
                if bottom { #expect(controls.buttons.maxY == size.height - 2) }
                else if !top { #expect(controls.address.maxY == size.height - 2) }
            }
        }
    }

    @Test func keyboardCoversTheLowerPaneWithoutMovingTheSplit() {
        let window = CGSize(width: 669, height: 951)
        let visible = CGSize(width: 669, height: 373.5)
        let seam = CGRect(x: 0, y: 373.5, width: 669, height: 40)
        let layout = BrowserLayout(size: visible, division: seam, split: true, window: window, keyboardHeight: 461.5)
        #expect(layout.primary == CGRect(origin: .zero, size: visible))
        #expect(layout.companion == CGRect(x: 0, y: 413.5, width: 669, height: 421.5))
        let flat = BrowserLayout(size: visible, division: nil, split: true, window: window, keyboardHeight: 461.5)
        #expect(flat.companion == CGRect(x: 334, y: 0, width: 335, height: visible.height))
    }

    /// An app opened while the Duo unfolds can get a fold that iOS never marks active.
    @Test func aHingeAtRestHalfOpenDividesTheWindowByAnInactiveFold() {
        let window = CGRect(x: 0, y: 0, width: 951, height: 669)
        let hinge = CGRect(x: 455.5, y: 0, width: 40, height: 669)
        func division(active: Bool, rests: Bool, in window: CGRect) -> CGRect? {
            BrowserLayout.division(among: [(hinge, active)], restsHalfOpen: rests, in: window)
        }
        #expect(division(active: false, rests: true, in: window) == hinge)
        #expect(division(active: true, rests: false, in: window) == hinge)
        #expect(division(active: false, rests: false, in: window) == nil)
        let cover = CGRect(x: 0, y: 0, width: 466, height: 678)
        #expect(division(active: true, rests: true, in: cover) == nil)
        #expect(BrowserLayout.division(among: [], restsHalfOpen: true, in: window) == nil)
    }

    @Test func onePageSpansTheFold() {
        let book = CGSize(width: 951, height: 553)
        let hinge = CGRect(x: 455.5, y: -82, width: 40, height: 669)
        let laptop = CGSize(width: 669, height: 835)
        let seam = CGRect(x: 0, y: 373.5, width: 669, height: 40)
        let cover = CGSize(width: 466, height: 562)
        for (size, division) in [(book, hinge), (laptop, seam), (cover, hinge), (cover, seam)] {
            let layout = BrowserLayout(size: size, division: division, split: false)
            #expect(layout.primary == CGRect(origin: .zero, size: size))
            #expect(layout.companion == nil)
            #expect(layout.supportsSplit == (size != cover))
        }
    }

    @Test(arguments: [CGRect(x: 309, y: 0, width: 40, height: 860),
                      CGRect(x: 0, y: 376, width: 669, height: 40)])
    func eachPaneFitsBesideTheDivision(_ division: CGRect) throws {
        let layout = BrowserLayout(size: CGSize(width: 669, height: 860), division: division, split: true)
        let companion = try #require(layout.companion)
        #expect(layout.chrome == layout.primary)
        #expect(layout.railTop == 0)
        #expect(layout.primary.intersection(division).isEmpty)
        #expect(companion.intersection(division).isEmpty)
        #expect(layout.primary.union(companion).size == CGSize(width: 669, height: 860))
    }

    @Test func toolbarTrayCollapsesBeforeThePaneHasHeight() {
        let pane = CGSize(width: 320, height: 0)
        let placement = BrowserLayout.controls(pane: pane, lane: nil, addressAtTop: false, atBottom: false,
                                               beside: false, onRight: true, fraction: 1, handle: true) { _, _ in 0 }
        let tray = BrowserLayout.toolbarEditor(pane: pane, placement: placement, slots: 3).tray
        #expect(tray.size.height == 0)
    }

    @Test(arguments: [CGSize(width: 320, height: 568), CGSize(width: 844, height: 320),
                      CGSize(width: 466, height: 562), CGSize(width: 951, height: 600)])
    func toolbarEditorKeepsBothSurfacesInsideThePane(pane: CGSize) {
        let bounds = CGRect(origin: .zero, size: pane)
        for right in [true, false] {
            for fraction in [0.0, 1.0] {
                let placement = BrowserLayout.controls(pane: pane, lane: nil, addressAtTop: false, atBottom: false,
                                                       beside: false, onRight: right, fraction: fraction,
                                                       handle: true) { room, _ in min(room, 8) }
                let (pill, tray) = BrowserLayout.toolbarEditor(pane: pane, placement: placement, slots: 9)
                #expect(bounds.contains(pill) && bounds.contains(tray))
                #expect(right ? tray.maxX < pill.minX : tray.minX > pill.maxX)
                #expect(pill.width == 56 && pill.height == min(504, pane.height))
                #expect(tray.width >= 160 && tray.height >= 200)
                #expect(tray.width <= 280, "The editor should fit the same compact width as Reader Appearance")
            }
        }
    }

    @Test func defaultSideToolbarOffersProfilesBeforeTabsUnlessMoreKeepsThem() {
        #expect(ToolbarButton.standard(offeringProfiles: true, overflow: "") == "backForward,handle,share,profiles,tabs")
        #expect(ToolbarButton.standard(offeringProfiles: true, overflow: "find,profiles") == ToolbarButton.standard)
        #expect(ToolbarButton.standard(offeringProfiles: false, overflow: "") == ToolbarButton.standard)
    }

    @Test func toolbarEditsRespectTheWeightedLimitAndKeepTheHandleWhileEditing() {
        let buttons: [ToolbarButton] = [.tabs, .handle, .share, .reload, .find, .history, .search]
        let full = ToolbarButton.insert(.backForward, at: 1, into: buttons)
        #expect(full == "tabs,backForward,handle,share,reload,find,history,search")
        #expect(ToolbarButton.insert(.bookmarks, at: 0, into: ToolbarButton.named(full)) == full)
        #expect(!ToolbarButton.canAdd(.backForward, to: buttons + [.bookmarks]))
        #expect(ToolbarButton.canAdd(.feedback, to: buttons))
        #expect(!ToolbarButton.canAdd(.tabs, to: buttons))
        #expect(ToolbarButton.remove(.handle, from: buttons) == "tabs,handle,share,reload,find,history,search")
        let moved = ToolbarButton.move([.handle], to: 3, in: buttons)
        #expect(moved == "tabs,share,reload,handle,find,history,search")
        #expect(ToolbarButton.remove(.reload, from: ToolbarButton.named(moved)) == "tabs,share,handle,find,history,search")
    }

    @Test func storedToolbarButtonsKeepTheirOrderAndTheHandleWhereItWasPut() {
        #expect(ToolbarButton.stored(ToolbarButton.standard) == [.backForward, .handle, .share, .tabs])
        let switcher = ToolbarButton.layout("handle,tabs,profiles", room: 2, bar: false, testFlight: false,
                                            overflow: "profiles,history")
        #expect(switcher.left.map(\.rawValue) == ["profiles", "history"])
        // A name twice and an unknown name are repaired. A handle that was taken off stays off.
        #expect(ToolbarButton.stored("tabs,tabs,gone,reload") == [.tabs, .reload])
        #expect(ToolbarButton.stored("") == [])
        // Back and Forward count as two of the eight; the ninth is dropped.
        let nine = "backForward,handle,share,tabs,reload,find,search,history,reader"
        #expect(ToolbarButton.stored(nine) == [.backForward, .handle, .share, .tabs, .reload, .find, .search, .history])
        // A pane with room for fewer shows the first that fit, and what is too wide for the room is passed over.
        #expect(ToolbarButton.stored(nine, room: 3) == [.backForward, .handle, .share])
        #expect(ToolbarButton.stored("share,handle,backForward,tabs", room: 2) == [.share, .handle, .tabs])
        #expect(ToolbarButton.stored(nine, room: 0) == [.handle])
        #expect(ToolbarButton.store([.handle, .tabs]) == "handle,tabs")
    }

    @Test func storedStartPageSectionsKeepTheirOrder() {
        #expect(StartSection.named(StartSection.standard) == [.favorites, .recent, .recentlyClosed])
        // A name twice and an unknown name are dropped, and no section is put back: none may be shown.
        #expect(StartSection.named("bookmarks,gone,favorites,bookmarks") == [.bookmarks, .favorites])
        #expect(StartSection.named("").isEmpty)
        #expect(StartSection.store([.readingList, .recent]) == "readingList,recent")
    }

    @Test func aPagesBottomBarsStandClearOfWhatTheControlsTakeOfTheBottomEdge() {
        let cover = CGSize(width: 466, height: 562), open = CGSize(width: 951, height: 600)
        func bottom(_ pane: CGSize = cover, addressAtTop: Bool = false, atBottom: Bool = false, aside: Bool = false,
                    slots: Int = 4, safeBottom: CGFloat = 34, windowBottom: CGFloat = 34, previous: CGFloat = 0,
                    controls: ControlsVisibility = .shown, editing: Bool = false,
                    hidden: HiddenToolbars = .edgeTab) -> BrowserLayout.PageBottom {
            let placement = BrowserLayout.controls(pane: pane, lane: nil, addressAtTop: addressAtTop,
                                                   safeBottom: safeBottom, atBottom: atBottom, beside: true,
                                                   onRight: true, fraction: 1, handle: !atBottom,
                                                   aside: aside) { room, _ in min(room, slots) }
            let keyboard = BrowserLayout.hasKeyboard(safeBottom: safeBottom, windowBottom: windowBottom)
            return BrowserLayout.pageBottom(pane: pane, placement: placement, hasButtons: slots > 0,
                                            safeBottom: safeBottom, keyboard: keyboard, previousExpanded: previous, controls: controls,
                                            editing: editing, hidden: hidden)
        }
        // The address dips 10pt into the home indicator's 34pt, and a page's bar stops 8pt above it.
        #expect(bottom() == BrowserLayout.PageBottom(expanded: 80, obscured: 80))
        // The closed Duo's camera can move below the address. Only the home indicator allows a dip.
        let upright = CGSize(width: 466, height: 678), sideways = CGSize(width: 678, height: 466)
        for (window, top, base, clearance): (CGSize, CGFloat, CGFloat, CGFloat) in [
            (upright, 82, 34, 80), (sideways, 82, 34, 80), (sideways, 0, 82, 138)
        ] {
            let pane = CGSize(width: window.width, height: window.height - top - base)
            #expect(bottom(pane, safeBottom: base, windowBottom: base) ==
                    BrowserLayout.PageBottom(expanded: clearance, obscured: clearance))
            let typing = CGSize(width: window.width, height: window.height - top - 260)
            #expect(bottom(typing, safeBottom: 260, windowBottom: base, previous: clearance) ==
                    BrowserLayout.PageBottom(expanded: clearance, obscured: 0))
        }
        // On a pane too narrow for one row the address stands a row above the button bar, and a page's bar
        // above both. Where they share a row, the page gives up no more than for the address alone.
        #expect(bottom(atBottom: true).obscured == 134)
        #expect(bottom(open, atBottom: true).obscured == 80)
        // A bar alone on the bottom edge is cleared too, while it has a button to show.
        #expect(bottom(addressAtTop: true, atBottom: true).obscured == 80)
        #expect(bottom(addressAtTop: true, atBottom: true, slots: 0) == .none)
        // An address at the top, or moved aside to it, leaves the bottom edge to the page.
        #expect(bottom(addressAtTop: true) == .none)
        #expect(bottom(aside: true) == .none)
        // Only a bottom host pill reserves space. The small viewport still ends where the controls return.
        for hidden in [ControlsVisibility.tucked, .away] {
            #expect(bottom(controls: hidden) == BrowserLayout.PageBottom(expanded: 80, obscured: 0))
            let pill = bottom(controls: hidden, hidden: .addressPill)
            #expect(pill == BrowserLayout.PageBottom(expanded: 80, obscured: 64))
            #expect(BrowserLayout.legacyBottom(obscured: pill.obscured, pinsItsBottom: true) == (band: 64, inset: 0))
            #expect(bottom(atBottom: true, controls: hidden, hidden: .addressPill).obscured == 64)
            #expect(bottom(aside: true, controls: hidden, hidden: .addressPill).obscured == 0)
            #expect(bottom(safeBottom: 336, controls: hidden, hidden: .addressPill).obscured == 0)
        }
        // The keyboard's 336pt are WebKit's to clear, as is the address while it is typed into: the page gives
        // up nothing on top of that, and its small viewport stays what it was before the keyboard came up.
        #expect(bottom(safeBottom: 336, previous: 80) == BrowserLayout.PageBottom(expanded: 80, obscured: 0))
        #expect(bottom(editing: true) == BrowserLayout.PageBottom(expanded: 80, obscured: 0))
        // Before WebKit took obscured insets, a page with a bar of its own ends that far above the edge, and
        // any other runs to the edge and scrolls that far clear of it.
        #expect(BrowserLayout.legacyBottom(obscured: 80, pinsItsBottom: true) == (band: 80, inset: 0))
        #expect(BrowserLayout.legacyBottom(obscured: 80, pinsItsBottom: false) == (band: 0, inset: 80))
    }

    /// The pane's web view is only framed before iOS 26, so this runs where `loadedPane(framedOnly:)` cannot.
    @Test func aFramedPageStandsBetweenTheStatusBandAndTheControls() {
        let pane = CGRect(x: 0, y: 0, width: 834, height: 1194)
        // A page with a tab bar of its own ends above the controls, and the strip under it is covered.
        let pinned = BrowserLayout.legacyPage(bounds: pane, band: 82, obscured: 76, pinsItsBottom: true)
        #expect(pinned.frame == CGRect(x: 0, y: 82, width: 834, height: 1036))
        #expect(pinned.cover == CGRect(x: 0, y: 1118, width: 834, height: 76))
        #expect(pinned.inset == 0)
        // Any other page runs behind the controls, and its end scrolls up clear of them.
        let plain = BrowserLayout.legacyPage(bounds: pane, band: 0, obscured: 76, pinsItsBottom: false)
        #expect(plain.frame == pane)
        #expect(plain.cover.height == 0)
        #expect(plain.inset == 76)
        // One point more than the band and the controls take is the shortest window that ends its page above them.
        func height(_ window: CGFloat) -> CGFloat {
            BrowserLayout.legacyPage(bounds: CGRect(x: 0, y: 0, width: 834, height: window), band: 82, obscured: 76,
                                     pinsItsBottom: true).frame.height
        }
        #expect(height(159) == 1)
        #expect(height(158) == 76)
    }

    @Test func pinnedBarsUseTheVisibleHeightUntilScrollingStops() {
        let page = CGRect(x: 0, y: 0, width: 1024, height: 768)
        let keyboard = CGRect(x: 0, y: 756, width: 1158, height: 428)
        func bottom(_ shown: CGFloat, moving: Bool = true, in pane: CGRect = page) -> CGFloat {
            BrowserLayout.obscuredBottom(shown: shown, page: pane, hiddenKeyboard: keyboard, scrolling: moving)
        }
        #expect(bottom(76) == 76)
        // The last moving viewport must be shorter than the visual viewport to send a resize on release.
        #expect(bottom(0) == 13)
        #expect(bottom(0, moving: false) == 0)
        #expect(bottom(0, in: CGRect(x: 0, y: 0, width: 1024, height: 756)) == 0)
        #expect(bottom(0, in: CGRect(x: 0, y: 400, width: 1024, height: 360)) == 5)
    }

    @Test func aPageInsetBelowTheStatusBandIsToldHowMuchOfTheBandCoversIt() {
        func top(band: CGFloat = 0, offset: CGFloat, previous: CGFloat = 0, shown: Bool = true, clipped: Bool = false,
                 keeps: Bool) -> CGFloat {
            BrowserLayout.obscuredTop(band: band, inset: 59, offset: offset, previous: previous, shown: shown,
                                      clipped: clipped, keepsBarsBelowTop: keeps)
        }
        // A page whose bars keep below the band is told of all of it, at its top and scrolled.
        #expect(top(offset: -59, keeps: true) == 59)
        #expect(top(offset: 400, keeps: true) == 59)
        // A page that scrolls up under the status icons is told of what still shows above it, and no more
        // while it is pulled down past its top.
        #expect(top(offset: -59, keeps: false) == 59)
        #expect(top(offset: -20, keeps: false) == 20)
        #expect(top(offset: 400, keeps: false) == 0)
        #expect(top(offset: -90, keeps: false) == 59)
        // A header held below the host pill rides back up under them with what is left of the pill's room.
        #expect(top(band: 20, offset: 400, keeps: false) == 20)
        // Hidden controls take the band with them.
        #expect(top(offset: -59, shown: false, keeps: true) == 0)
        // A page held below the band by its own bar is told of the band as it slides back in with the controls.
        #expect(top(band: 20, offset: 400, clipped: true, keeps: true) == 20)
        // One whose bar is only now found was told of the whole band already, and stays told of it.
        #expect(top(band: 20, offset: 400, previous: 59, clipped: true, keeps: true) == 59)
    }

    @Test func hiddenToolbarPreferencesRecoverFromMissingOrOutOfRangeValues() {
        #expect(HiddenToolbars(stored: nil) == .edgeTab)
        #expect(HiddenToolbars(stored: "Other") == .edgeTab)
        #expect(HiddenToolbars(stored: "Address Pill") == .addressPill)
        #expect(HiddenToolbars.defaultSize == CGSize(width: 22, height: 52))
        let small = HiddenToolbars.size(width: 0, height: 20)
        #expect(small == CGSize(width: 16, height: 36))
        #expect(BrowserLayout.recallTarget(for: small) == CGSize(width: 44, height: 60))
        #expect(HiddenToolbars.size(width: 60, height: 160) == CGSize(width: 40, height: 120))
    }

    @Test(arguments: [CGSize(width: 390, height: 763), CGSize(width: 466, height: 562),
                      CGSize(width: 951, height: 600), CGSize(width: 1180, height: 776)],
                     [HiddenToolbars.defaultSize, CGSize(width: 40, height: 120)])
    func theNubThatRecallsHiddenControlsKeepsTheirEdgeClearOfAPagesOwnBars(pane: CGSize, size: CGSize) {
        func nub(_ pane: CGSize, onRight: Bool, atBottom: Bool, fraction: CGFloat,
                 aside: Bool = false) -> (frame: CGRect, pill: CGRect) {
            let placement = BrowserLayout.controls(pane: pane, lane: nil, addressAtTop: false, safeBottom: 34,
                                                   atBottom: atBottom, beside: true, onRight: onRight,
                                                   fraction: fraction, handle: !atBottom, aside: aside) { room, _ in min(room, 4) }
            return (BrowserLayout.recallNubFrame(pane: pane, placement: placement, size: size), placement.buttons)
        }
        for onRight in [true, false] {
            // A pill at either end of its travel, and a bar along the bottom edge.
            for (atBottom, fraction) in [(false, CGFloat(0)), (false, 1), (true, 1)] {
                let frame = nub(pane, onRight: onRight, atBottom: atBottom, fraction: fraction).frame
                #expect(frame.size == size)
                #expect(onRight ? frame.maxX == pane.width - 6 : frame.minX == 6)
                let half = BrowserLayout.recallTarget(for: size).height / 2
                #expect(frame.midY - half >= 120)
                #expect(frame.midY + half <= pane.height - 120)
            }
            // A pill resting between those rows leaves its nub at its own height.
            let resting = nub(pane, onRight: onRight, atBottom: false, fraction: 0.5)
            #expect(resting.frame.midY == resting.pill.midY)
            // Buttons moved aside to the other edge leave their nub there, at the height they stand at.
            let aside = nub(pane, onRight: onRight, atBottom: false, fraction: 1, aside: true)
            #expect(onRight ? aside.frame.minX == 6 : aside.frame.maxX == pane.width - 6)
            #expect(aside.frame.midY == aside.pill.midY)
        }
        // A pane with no height to spare keeps the nub halfway down its edge.
        #expect(nub(CGSize(width: 951, height: 190), onRight: true, atBottom: false, fraction: 1).frame.midY == 95)
    }

    @Test func aPageWithNoPinnedBarFillsTheWindowAndStartsInset() {
        // Even with clear-camera on.
        let unpinned = BrowserLayout.pageTop(
            top: 82, previousShownTop: 0, controls: .shown, keepsBarsBelowTop: true, pinsItsTop: false,
            previousBand: 0, previousInset: 0, offset: 0, mounted: false
        )
        #expect(unpinned == BrowserLayout.PageTop(band: 0, inset: 82, shownTop: 82, clipsToBounds: false, offset: -82))

        // Tucking the toolbars on scroll leaves an unpinned page's height, inset and scroll untouched.
        let unpinnedTucked = BrowserLayout.pageTop(
            top: 0, previousShownTop: 82, controls: .tucked, keepsBarsBelowTop: true, pinsItsTop: false,
            previousBand: 0, previousInset: 82, offset: -20, mounted: true
        )
        #expect(unpinnedTucked == BrowserLayout.PageTop(band: 0, inset: 82, shownTop: 82, clipsToBounds: false, offset: -20))
    }

    @Test func hidingTheControlsWithTheHandleFreesTheStatusBandUntilTheyReturn() {
        // Explicitly hiding the UI via the sidebar handle (`.away`) drops the top inset and slides a page at
        // its top up into the freed status band; bringing controls back reverses it smoothly.
        let hiddenViaHandle = BrowserLayout.pageTop(
            top: 0, previousShownTop: 82, controls: .away, keepsBarsBelowTop: false, pinsItsTop: false,
            previousBand: 0, previousInset: 82, offset: -82, mounted: true
        )
        #expect(hiddenViaHandle == BrowserLayout.PageTop(band: 0, inset: 0, shownTop: 82, clipsToBounds: false, offset: 0))

        let restoredAfterHandle = BrowserLayout.pageTop(
            top: 0, previousShownTop: hiddenViaHandle.shownTop, controls: .shown, keepsBarsBelowTop: false,
            pinsItsTop: false, previousBand: 0, previousInset: hiddenViaHandle.inset, offset: hiddenViaHandle.offset,
            mounted: true
        )
        #expect(restoredAfterHandle == BrowserLayout.PageTop(band: 0, inset: 82, shownTop: 82, clipsToBounds: false, offset: -82))
    }

    @Test func aPageKeepsItsPlaceWhileADragBringsTheControlsBack() {
        // While dragging under Until Tapped (`.away` + `dragging`), the inset does not snap under the finger.
        let awayWhileDragging = BrowserLayout.pageTop(
            top: 82, previousShownTop: 82, controls: .away, dragging: true, keepsBarsBelowTop: false,
            pinsItsTop: false, previousBand: 0, previousInset: 82, offset: -40, mounted: true
        )
        #expect(awayWhileDragging == BrowserLayout.PageTop(band: 0, inset: 82, shownTop: 82, clipsToBounds: false, offset: -40))

        // When controls return while UIKit still reports `top == 0` for a frame before the status bar
        // reappears, keep the last non-zero `shownTop` so `contentInset.top` never dips to 0 and jumps the scroll.
        let controlsReturningBeforeSafeArea = BrowserLayout.pageTop(
            top: 0, previousShownTop: 82, controls: .shown, keepsBarsBelowTop: false, pinsItsTop: false,
            previousBand: 0, previousInset: 82, offset: -17, mounted: true
        )
        #expect(controlsReturningBeforeSafeArea
                == BrowserLayout.PageTop(band: 0, inset: 82, shownTop: 82, clipsToBounds: false, offset: -17))

        // Once the status bar's safe area comes back, the scroll still stays where the user dragged it.
        let statusBarReturned = BrowserLayout.pageTop(
            top: 82, previousShownTop: controlsReturningBeforeSafeArea.shownTop, controls: .shown,
            keepsBarsBelowTop: false, pinsItsTop: false, previousBand: 0,
            previousInset: controlsReturningBeforeSafeArea.inset,
            offset: controlsReturningBeforeSafeArea.offset, mounted: true
        )
        #expect(statusBarReturned == BrowserLayout.PageTop(band: 0, inset: 82, shownTop: 82, clipsToBounds: false, offset: -17))
    }

    @Test func theLowerPaneOfAHorizontalSplitTakesNoTopInset() {
        // It does not touch the top edge.
        let lowerSplitPane = BrowserLayout.pageTop(
            top: 0, atWindowTop: false, previousShownTop: 82, controls: .shown, keepsBarsBelowTop: false,
            pinsItsTop: false, previousBand: 0, previousInset: 82, offset: -82, mounted: true
        )
        #expect(lowerSplitPane == BrowserLayout.PageTop(band: 0, inset: 0, shownTop: 0, clipsToBounds: false, offset: 0))
    }

    @Test func aPinnedBarClearsTheBandWithoutMovingThePage() {
        // A pinned bar moves below the band without jumping the scrolled document on screen.
        let pinnedFromScrolled = BrowserLayout.pageTop(
            top: 82, previousShownTop: 82, controls: .shown, keepsBarsBelowTop: true, pinsItsTop: true,
            previousBand: 0, previousInset: 82, offset: 200, mounted: true
        )
        #expect(pinnedFromScrolled == BrowserLayout.PageTop(band: 82, inset: 0, shownTop: 82, clipsToBounds: true, offset: 282))

        // Hiding and showing controls on a pinned page slides the band while keeping scrolled text still,
        // and keeps a page at its top anchored to the top.
        let pinnedTucked = BrowserLayout.pageTop(
            top: 0, previousShownTop: 82, controls: .tucked, keepsBarsBelowTop: true, pinsItsTop: true,
            previousBand: 82, previousInset: 0, offset: 282, mounted: true
        )
        #expect(pinnedTucked == BrowserLayout.PageTop(band: 0, inset: 0, shownTop: 82, clipsToBounds: true, offset: 200))

        // The controls can be back before UIKit restores the status bar's safe area.
        let pinnedReturning = BrowserLayout.pageTop(
            top: 0, previousShownTop: pinnedTucked.shownTop, controls: .shown, keepsBarsBelowTop: true,
            pinsItsTop: true, previousBand: pinnedTucked.band, previousInset: pinnedTucked.inset,
            offset: pinnedTucked.offset, mounted: true
        )
        #expect(pinnedReturning == BrowserLayout.PageTop(band: 82, inset: 0, shownTop: 82, clipsToBounds: true, offset: 282))

        let pinnedAtTopReturned = BrowserLayout.pageTop(
            top: 82, previousShownTop: 82, controls: .shown, keepsBarsBelowTop: true, pinsItsTop: true,
            previousBand: 0, previousInset: 0, offset: 0, mounted: true
        )
        #expect(pinnedAtTopReturned == BrowserLayout.PageTop(band: 82, inset: 0, shownTop: 82, clipsToBounds: true, offset: 0))

        // Returning to a scrolled tab on a fresh host preserves its scroll position without shifting by band.
        let returningTab = BrowserLayout.pageTop(
            top: 82, previousShownTop: 82, controls: .shown, keepsBarsBelowTop: true, pinsItsTop: true,
            previousBand: 0, previousInset: 0, offset: 282, mounted: false
        )
        #expect(returningTab == BrowserLayout.PageTop(band: 82, inset: 0, shownTop: 82, clipsToBounds: true, offset: 282))

        // With clear-camera off, even a pinned-bar page fills the window and starts inset.
        let clearOff = BrowserLayout.pageTop(
            top: 82, previousShownTop: 0, controls: .shown, keepsBarsBelowTop: false, pinsItsTop: true,
            previousBand: 0, previousInset: 0, offset: 0, mounted: false
        )
        #expect(clearOff == BrowserLayout.PageTop(band: 0, inset: 82, shownTop: 82, clipsToBounds: false, offset: -82))
    }

    @Test func onlyAHostPillAtTheTopKeepsAPagesHeaderBelowIt() {
        let pane = CGSize(width: 669, height: 420)
        func recallTop(addressAtTop: Bool = true, lane: CGRect? = nil, aside: Bool = false,
                       hidden: HiddenToolbars = .addressPill) -> CGFloat? {
            let placement = BrowserLayout.controls(pane: pane, lane: lane, addressAtTop: addressAtTop, atBottom: false,
                                                   beside: true, onRight: true, fraction: 1, handle: true,
                                                   aside: aside) { room, _ in min(room, 4) }
            return BrowserLayout.recallTop(placement: placement, hidden: hidden)
        }
        // The pill's 44pt target runs from 1 to 45pt down the pane.
        #expect(recallTop() == 46)
        // Move Aside takes the pill to the other end, and the room for it along.
        #expect(recallTop(aside: true) == nil)
        #expect(recallTop(addressAtTop: false) == nil)
        #expect(recallTop(addressAtTop: false, aside: true) == 46)
        #expect(recallTop(hidden: .edgeTab) == nil)
        // A pill in the 82pt status band ends inside it, 19pt above the pane.
        #expect(recallTop(lane: CGRect(x: 0, y: -68, width: 500, height: 68)) == -19)
    }

    @Test func hiddenControlsHoldAPinnedHeaderBelowTheirHostPill() {
        func page(top: CGFloat = 0, atWindowTop: Bool = false, _ controls: ControlsVisibility, recallTop: CGFloat? = 46,
                  topBar: CGFloat = 44, keeps: Bool = true, from: (band: CGFloat, inset: CGFloat, offset: CGFloat),
                  obscured: Bool) -> BrowserLayout.PageTop {
            BrowserLayout.pageTop(top: top, atWindowTop: atWindowTop, previousShownTop: atWindowTop ? 24 : 0,
                                  controls: controls, recallTop: recallTop, topBar: topBar,
                                  keepsBarsBelowTop: keeps, pinsItsTop: true,
                                  previousBand: from.band, previousInset: from.inset, offset: from.offset, mounted: true,
                                  usesObscuredInsets: obscured)
        }
        for hidden in [ControlsVisibility.tucked, .away] {
            // WebKit is told of the pill, so a scrolled document stays put and one at its top starts below it.
            #expect(page(hidden, from: (0, 0, 300), obscured: true)
                    == BrowserLayout.PageTop(band: 46, inset: 46, shownTop: 0, clipsToBounds: true, offset: 300))
            #expect(page(hidden, from: (0, 0, 0), obscured: true).offset == -46)
            // Before iOS 26 the web view itself moves below the pill, and its scroll takes the move back.
            #expect(page(hidden, from: (0, 0, 300), obscured: false)
                    == BrowserLayout.PageTop(band: 46, inset: 0, shownTop: 0, clipsToBounds: true, offset: 346))
            // At the window's top the pill stands below what is left of the safe area. Both are cleared once, also
            // where the site may run its header up under the status icons.
            for keeps in [true, false] {
                #expect(page(top: 24, atWindowTop: true, hidden, keeps: keeps, from: (24, 24, 300), obscured: true)
                        == BrowserLayout.PageTop(band: 70, inset: 70, shownTop: 24, clipsToBounds: true, offset: 300))
            }
            // Above a pill that stands below a taller safe area there is room for the usual header, not for a taller one.
            #expect(page(top: 62, atWindowTop: true, hidden, topBar: 62, from: (24, 24, 300), obscured: true).band == 0)
            #expect(page(top: 62, atWindowTop: true, hidden, topBar: 63, from: (24, 24, 300), obscured: true).band == 108)
            // A page with no bar has nothing to hold down, and an edge tab leaves a header the top edge.
            #expect(page(hidden, topBar: 0, from: (0, 0, 300), obscured: true).band == 0)
            #expect(page(hidden, recallTop: nil, from: (0, 0, 300), obscured: true).band == 0)
        }
        // The controls take the room back with the pill.
        #expect(page(.shown, from: (46, 46, 300), obscured: true)
                == BrowserLayout.PageTop(band: 0, inset: 0, shownTop: 0, clipsToBounds: true, offset: 300))
        #expect(page(.shown, from: (46, 46, -46), obscured: true).offset == 0)
        // Part way up its clearance the page meets the top edge again, without a gap.
        #expect(page(.shown, from: (46, 46, -20), obscured: true).offset == 0)
        #expect(page(.shown, from: (46, 0, 346), obscured: false)
                == BrowserLayout.PageTop(band: 0, inset: 0, shownTop: 0, clipsToBounds: true, offset: 300))
    }
}

@Suite("Opening and closing an iPhone Duo")
struct FoldLeadTests {
    private func steps(_ angles: [Double], from first: Double, closed: Bool, lead: inout FoldLead) -> [FoldLead.Step?] {
        var last = first
        return angles.map { angle in
            defer { last = angle }
            return lead.move(from: last, to: angle, closed: closed)
        }
    }

    @Test func eachDirectionStartsOnceAndCountsOnWithTheHinge() {
        var opening = FoldLead(), closing = FoldLead()
        #expect(steps([3, 5.4, 6, 8.5, 20], from: 0, closed: true, lead: &opening) == [nil, .start, nil, .moving, .moving])
        #expect(steps([176, 165, 160, 158, 157, 155, 140], from: 180, closed: false, lead: &closing)
                == [nil, nil, nil, .start, nil, .moving, .moving])
    }

    @Test func eachDisplayIgnoresAHingeThatMovesTowardIt() {
        var lead = FoldLead()
        #expect(steps([60, 90, 150, 161, 172, 180], from: 48, closed: false, lead: &lead) == Array(repeating: nil, count: 6))
        #expect(steps([42, 30, 12, 6, 0], from: 48, closed: true, lead: &lead) == Array(repeating: nil, count: 5))
    }

    /// What iOS reports as a Duo closes: flat, and then the rest of the way there.
    @Test func anEarlyReportOfFlatStartsNothing() {
        var lead = FoldLead()
        #expect(steps([22.4, 10.5, 0, 9.1, 7.1, 5.4, 0], from: 64.8, closed: true, lead: &lead) == Array(repeating: nil, count: 7))
        #expect(steps([5.4], from: 0, closed: true, lead: &lead) == [.start])
        // The last report before it is flat can come early too. The next opening shows as one by rising.
        #expect(steps([0, 12, 8.2, 0, 5.4, 6.5], from: 5.4, closed: true, lead: &lead) == [.undo, .start, .undo, nil, nil, .start])
    }

    @Test func turningBackUndoesAndTakesTenMoreDegreesToStartAgain() {
        var lead = FoldLead()
        #expect(steps([155, 156, 157, 156, 148, 147], from: 180, closed: false, lead: &lead) == [.start, nil, .undo, nil, nil, .start])
    }

    @Test func smallChangesAtRestStartNothing() {
        var lead = FoldLead()
        #expect(steps([18], from: 0, closed: true, lead: &lead) == [.start])
        lead.rest()
        #expect(steps([19, 17, 20, 18, 27], from: 18, closed: true, lead: &lead) == [nil, nil, nil, nil, .start])
    }

    @Test func aDuoHeldHalfOpenHasToMoveOnFirst() {
        var lead = FoldLead()
        #expect(steps([118, 111, 110], from: 120, closed: false, lead: &lead) == [nil, nil, .start])
    }

    @Test func flatAgainStartsAtTheUsualAngle() {
        var lead = FoldLead()
        #expect(steps([150, 175, 159], from: 180, closed: false, lead: &lead) == [.start, .undo, .start])
    }

    /// The outside display is dark by then, so this is a narrow window on the inside one.
    @Test func aNarrowWindowOnTheOpenDisplayStartsNothing() {
        var lead = FoldLead()
        #expect(steps([110, 130, 180], from: 95, closed: true, lead: &lead) == [nil, nil, nil])
    }
}
