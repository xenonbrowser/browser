import CoreGraphics
import Foundation

/// Rectangles are in the browser window's safe content coordinates.
public struct BrowserLayout {
    /// A tiled phone window owns a full header for the tab grid even when the
    /// system draws its status cluster outside this window. Keep larger safe areas.
    public static func overviewTop(in window: CGSize, screen: CGSize, safeTop: CGFloat) -> CGFloat {
        guard abs(window.height - screen.height) < 1, window.width < screen.width else { return safeTop }
        return max(82, safeTop)
    }

    /// Classify the whole window, before bars, split panes or the keyboard reduce its usable space.
    public static func usesCompactToolbar(in window: CGSize) -> Bool {
        min(window.width, window.height) < 550
    }

    /// A tall top safe area holds only a corner status cluster. Return the widest free run of that
    /// band between `span`'s edges. The status row sits low in the band. `exclusions` are measured from the
    /// top of the window, where the band starts, and the lane from the content below the band.
    public static func topToolbarLane(span: ClosedRange<CGFloat>, width: CGFloat, safeTop: CGFloat,
                                      exclusions: [CGRect], headerPadding: CGFloat = 0) -> CGRect? {
        let safeTop = safeTop + headerPadding
        guard safeTop >= 44 else { return nil }
        let band = CGRect(x: 0, y: 0, width: width, height: safeTop)
        var runs = [(span.lowerBound, span.upperBound)]
        var obstructed = false
        for exclusion in exclusions {
            let overlap = band.intersection(exclusion)
            guard !overlap.isEmpty else { continue }
            obstructed = true
            runs = runs.flatMap { [($0.0, min($0.1, overlap.minX)), (max($0.0, overlap.maxX), $0.1)] }
                .filter { $0.1 > $0.0 }
        }
        guard obstructed || headerPadding > 0, let lane = runs.max(by: { $0.1 - $0.0 < $1.1 - $1.0 }), lane.1 - lane.0 >= 200 else {
            return nil
        }
        return CGRect(x: lane.0, y: 14 - safeTop, width: lane.1 - lane.0, height: safeTop - 14)
    }

    /// The status `band` when a page's title fits in it. The band holds one line of ordinary text, so an
    /// accessibility text size stands in the page below it.
    public static func headingBand(_ band: CGRect?, accessibilityText: Bool) -> CGRect? {
        guard let band, band.height >= 44, !accessibilityText else { return nil }
        return band
    }

    /// How far into a pane its window's close, minimize and resize buttons reach along the row of an address at the
    /// top. `regions` are what the system draws over the window, in the pane's coordinates.
    public static func windowControlsReach(_ regions: [CGRect], pane: CGSize) -> CGFloat {
        let row = CGRect(x: 0, y: 8, width: pane.width, height: addressHeight)
        return regions.filter { $0.intersects(row) && $0.maxX < pane.width / 2 }.map(\.maxX).max() ?? 0
    }

    /// The width of a page the size of `screen` over its height, for the card that shows it. A window has no size
    /// before its first layout, and a card is square until it has one.
    public static func pageAspect(_ screen: CGSize) -> CGFloat {
        screen.width > 0 && screen.height > 0 ? screen.width / screen.height : 1
    }

    /// Moves a page the size of `screen` onto `card` at zoom 0, on its way to filling the screen at 1.
    public static func flight(of screen: CGRect, onto card: CGRect, zoom: CGFloat) -> CGAffineTransform {
        guard screen.width > 0, screen.height > 0 else { return .identity }
        let scale = card.width / screen.width * (1 - zoom) + zoom
        return CGAffineTransform(translationX: card.midX + (screen.midX - card.midX) * zoom - screen.width * scale / 2,
                                 y: card.midY + (screen.midY - card.midY) * zoom - screen.height * scale / 2)
            .scaledBy(x: scale, y: scale)
    }

    /// How many cards stand side by side in a grid that holds `columns` at the default text size. Accessibility
    /// text sizes take a column away, so long titles wrap within their card instead of being cut short.
    public static func cardColumns(_ columns: Int, availableWidth: CGFloat = .infinity, accessibilityText: Bool) -> Int {
        // The full start page fits three 220-point cards after its margins and toolbar gutter.
        let fitted = availableWidth < 3 * 220 ? min(2, columns) : columns
        return accessibilityText ? max(1, fitted - 1) : fitted
    }

    /// A start page preview lays out its favorites outside a scroll view, where a lazy grid builds every tile, seen
    /// or not. The most favorites a preview card can show: a column for each `tile` of the grid's `width` and a row
    /// for each `row` of the `height` left below the grid's top, counting the row cut off at the bottom. Each
    /// measure is at most what a tile takes, so the count never falls short of the tiles in view.
    public static func previewFavorites(width: CGFloat, below height: CGFloat, tile: CGFloat, row: CGFloat) -> Int {
        guard tile > 0, row > 0, width.isFinite, height.isFinite else { return .max }
        return max(1, Int(width / tile)) * max(0, Int(height / row) + 1)
    }

    /// A start page section shows its first two rows of cards, at most three to a row.
    public static let startCardRows = 2
    public static let mostStartCards = 3 * startCardRows

    /// Drag is positive toward earlier tabs. Only the distance actually pulled beyond the first
    /// preview counts toward Close All. A fast flick can change the destination, never arm a close.
    public static func tabStack(from index: Int, count: Int, step: CGFloat, drag: CGFloat, velocity: CGFloat = 0)
        -> (position: CGFloat, target: Int, pull: CGFloat) {
        guard count > 0, step > 0 else { return (0, 0, 0) }
        let last = CGFloat(count - 1)
        let position = CGFloat(index) - drag / step
        let excess = max(0, -position * step)
        let threshold = min(220, max(100, step * 0.9))
        let pull = excess / threshold
        // Resist the ends, leaving room at the leading edge for the close indicator.
        let leading = -excess / (1 + 0.45 * pull) / step
        let trailing = last + min(0.14, max(0, position - last) * 0.2)
        let projection = drag + min(1.5 * step, max(-1.5 * step, velocity * 0.12))
        // A deliberate swipe should still turn a wide iPad card without travelling half the display.
        let minimum = min(96, step * 0.32)
        let advance = abs(projection) < minimum ? 0 : max(1, (abs(projection) / step).rounded())
        let projected = CGFloat(index) - (projection < 0 ? -advance : advance)
        let target = Int(min(last, max(0, projected.rounded())))
        return (position < 0 ? leading : min(position, trailing), target, pull)
    }

    public enum PullStage: Int, Sendable {
        case resting, first, middle, last, armed
    }

    /// Cross several thresholds in one frame only once. Reversing never repeats a cue.
    public static func tabPullImpact(_ pull: CGFloat, after previous: PullStage) -> PullStage {
        let stage: PullStage = switch pull {
        case 1...: .armed
        case 0.72...: .last
        case 0.42...: .middle
        case 0.12...: .first
        default: .resting
        }
        return stage.rawValue > previous.rawValue ? stage : previous
    }

    public static let addressHeight: CGFloat = 46
    private static let minimumAddressWidth: CGFloat = 220
    /// The button pill holds `buttons` buttons, and a grab handle while it has one, one 44pt slot each.
    public static func pillSize(buttons: Int = 3, handle: Bool = true) -> CGSize {
        CGSize(width: 46, height: CGFloat(buttons + (handle ? 1 : 0)) * 44 + 2)
    }

    public static let editingSlot: CGFloat = 56
    public static let popoverWidth: CGFloat = 280

    /// Keep a help bubble attached to the icon. Prefer above, then below.
    /// When stacked buttons block both, use the wider side for one-tap switching.
    public static func infoPopover(in pane: CGSize, button: CGRect, avoiding buttons: [CGRect],
                                   height: CGFloat, sideHeight: CGFloat? = nil)
        -> (frame: CGRect, vertical: Bool) {
        let margin: CGFloat = 8
        let bounds = CGRect(origin: .zero, size: pane).insetBy(dx: margin, dy: margin)
        let width = min(400, bounds.width)
        let x = min(max(bounds.minX, button.midX - width / 2), bounds.maxX - width)
        let above = max(0, button.minY - bounds.minY - 2)
        let below = max(0, bounds.maxY - button.maxY - 2)
        let neighbors = buttons.filter { $0 != button && $0.intersects(bounds) }
        func vertical(_ up: Bool) -> CGRect {
            let h = min(height, up ? above : below)
            return CGRect(x: x, y: up ? button.minY - 2 - h : button.maxY + 2, width: width, height: h)
        }
        let preferUp = above >= height || (below < height && above >= below)
        for up in [preferUp, !preferUp] {
            let panel = vertical(up)
            if panel.height >= min(height, max(above, below)), !neighbors.contains(where: { $0.intersects(panel) }) {
                return (panel, true)
            }
        }
        let left = button.midX > bounds.midX
        let room = left ? button.minX - bounds.minX : bounds.maxX - button.maxX
        let sideWidth = min(popoverWidth, room - 12)
        if sideWidth == popoverWidth {
            let sideX = left ? button.minX - 12 - sideWidth : button.maxX + 12
            // Choose the gap beside the anchor independently of how the narrower text wraps.
            // A longer explanation can scroll within that gap without covering another button.
            var top = bounds.minY, bottom = bounds.maxY
            for neighbor in neighbors where neighbor.maxX > sideX && neighbor.minX < sideX + sideWidth {
                if neighbor.midY < button.midY {
                    top = max(top, neighbor.maxY)
                } else {
                    bottom = min(bottom, neighbor.minY)
                }
            }
            if top <= button.minY, bottom >= button.maxY, bottom - top >= 50 {
                let h = min(sideHeight ?? height, bottom - top)
                let y = min(max(top, button.midY - h / 2), bottom - h)
                return (CGRect(x: sideX, y: y, width: sideWidth, height: h), false)
            }
        }
        return (vertical(preferUp), true)
    }

    /// A short pane scrolls the contents of the pill, keeping full-sized drop targets.
    public static func toolbarEditor(pane: CGSize, placement: Controls, slots: Int) -> (pill: CGRect, tray: CGRect) {
        let side = editingSlot
        let right = placement.onRight
        let top = placement.railTop
        let height = min(CGFloat(slots) * side, pane.height - top)
        let edge = right ? placement.buttons.maxX - side : placement.buttons.minX
        let y = min(max(top, placement.buttons.midY - height / 2), pane.height - height)
        let pill = CGRect(x: edge, y: y, width: side, height: height)
        let width = min(popoverWidth, max(0, (right ? pill.minX : pane.width - pill.maxX) - 24))
        let trayHeight = min(480, max(0, pane.height - top - 16))
        let tray = CGRect(x: right ? pill.minX - width - 12 : pill.maxX + 12,
                          y: min(max(top + 8, pill.midY - trayHeight / 2), pane.height - trayHeight - 8),
                          width: width, height: trayHeight)
        return (pill, tray)
    }

    /// Space a native page leaves for the address, including the gap after its glass.
    /// A pill entirely in the status band takes no room inside the pane.
    public static func addressRoom(reach: CGFloat) -> CGFloat {
        reach > 0 ? max(addressHeight + 12, reach + 4) : 0
    }

    /// The address pill in a pane's safe content coordinates. `lane` is the pane's free status band.
    /// While its text is edited, the pill takes the pane's width, inside the pane: the band is too narrow
    /// to type in. At rest at the bottom it dips into a home-indicator safe area (`safeBottom`), stopping
    /// clear of the indicator. At the top inside the pane it starts past the window's own buttons
    /// (`windowControls`).
    public static func addressFrame(pane: CGSize, lane: CGRect?, atTop: Bool, editing: Bool = false,
                                    safeBottom: CGFloat = 0, windowControls: CGFloat = 0) -> CGRect {
        if atTop, !editing, let lane {
            let width = max(0, min(360, lane.width - 32))
            let x = min(max((pane.width - width) / 2, lane.minX + 16), lane.maxX - 16 - width)
            return CGRect(x: x, y: lane.midY - addressHeight / 2, width: width, height: addressHeight)
        }
        let clearance = atTop && windowControls > 0 ? windowControls + 8 : 0
        let belowButtons = clearance > 0 && pane.width - 16 - clearance < minimumAddressWidth
        let start = belowButtons ? 0 : clearance
        let preferred = editing ? pane.width - 32 : min(360, max(minimumAddressWidth, pane.width * 0.72))
        let width = max(0, min(preferred, pane.width - 16 - start))
        // Only the home indicator allows a dip. Stay above a camera or keyboard.
        let dip = editing || !(24...40).contains(safeBottom) ? 0 : min(10, safeBottom - 24)
        let top = belowButtons ? addressHeight + 16 : 8
        return CGRect(x: max(start, (pane.width - width) / 2), y: atTop ? top : pane.height - addressHeight - 2 + dip,
                      width: width, height: addressHeight)
    }

    /// The run of a side edge the button pill may stand in: the pane less its margins, and less the row of
    /// an address pill inside the pane.
    private static func pillRun(pane: CGSize, rows: [CGRect], railTop: CGFloat) -> (top: CGFloat, bottom: CGFloat) {
        rows.filter { $0.minY >= 0 }.reduce((railTop + 8, pane.height - 8)) { run, row in
            row.midY > pane.height / 2 ? (run.top, min(run.bottom, row.minY - 10)) : (max(run.top, row.maxY + 10), run.bottom)
        }
    }

    /// How many button slots a pill on a side edge has room for, beside its handle while it has one.
    private static func pillRoom(_ run: (top: CGFloat, bottom: CGFloat), handle: Bool) -> Int {
        return max(0, Int((run.bottom - run.top - 2) / 44) - (handle ? 1 : 0))
    }

    /// How many button slots a bar along the bottom edge has room for.
    public static func barRoom(pane: CGSize) -> Int { max(0, Int((pane.width - 34) / 44)) }

    /// The button pill against a side edge. `fraction` runs from the top of its free travel to the
    /// bottom, and an address pill inside the pane keeps its own row.
    public static func pillFrame(onRight: Bool, fraction: CGFloat, pane: CGSize, address: CGRect,
                                 buttons: Int = 3, handle: Bool = true) -> CGRect {
        pillFrame(onRight: onRight, fraction: fraction, pane: pane,
                  run: pillRun(pane: pane, rows: [address], railTop: 0), buttons: buttons, handle: handle)
    }

    private static func pillFrame(onRight: Bool, fraction: CGFloat, pane: CGSize,
                                  run: (top: CGFloat, bottom: CGFloat), buttons: Int, handle: Bool) -> CGRect {
        let pillSize = pillSize(buttons: buttons, handle: handle)
        let top = run.top, bottom = run.bottom - pillSize.height
        let y = top + min(max(fraction, 0), 1) * max(0, bottom - top)
        return CGRect(origin: CGPoint(x: onRight ? pane.width - pillSize.width - 21 : 21, y: y), size: pillSize)
    }

    /// Where a pill dropped with its centre at `point` comes to rest: the nearer side, at that height.
    public static func pillRest(droppedAt point: CGPoint, pane: CGSize, address: CGRect,
                                buttons: Int = 3, handle: Bool = true, railTop: CGFloat = 0) -> (onRight: Bool, fraction: CGFloat) {
        let onRight = point.x > pane.width / 2
        let run = pillRun(pane: pane, rows: [address], railTop: railTop)
        let frame = { pillFrame(onRight: onRight, fraction: $0, pane: pane, run: run, buttons: buttons, handle: handle) }
        let top = frame(0).midY, bottom = frame(1).midY
        return (onRight, bottom > top ? min(max((point.y - top) / (bottom - top), 0), 1) : 1)
    }

    /// The button bar along the bottom edge, with the address pill it shares that edge with. An address at
    /// the bottom sits beside the bar where `beside` is set and both fit in one row, and above it otherwise.
    public static func bottomBar(pane: CGSize, slots: Int, address: CGRect, beside: Bool,
                                 safeBottom: CGFloat = 0) -> (bar: CGRect, address: CGRect) {
        let size = CGSize(width: CGFloat(slots) * 44 + 2, height: addressHeight)
        let atBottom = address.minY >= 0 && address.midY > pane.height / 2
        guard atBottom else {
            let dip = (24...40).contains(safeBottom) ? min(10, safeBottom - 24) : 0
            return (CGRect(x: (pane.width - size.width) / 2, y: pane.height - size.height - 2 + dip,
                           width: size.width, height: size.height), address)
        }
        let row = address.width + 10 + size.width
        if beside, row <= pane.width - 32 {
            let x = (pane.width - row) / 2
            return (CGRect(x: x + address.width + 10, y: address.minY, width: size.width, height: size.height),
                    CGRect(x: x, y: address.minY, width: address.width, height: address.height))
        }
        return (CGRect(x: (pane.width - size.width) / 2, y: address.minY, width: size.width, height: size.height),
                address.offsetBy(dx: 0, dy: -size.height - 8))
    }

    /// Where a pane's controls stand: the address pill, the address as it stands with no bar beside it, the
    /// buttons, the button slots they had room for, and the edges they took.
    public struct Controls: Equatable, Sendable {
        public let address: CGRect
        public let alone: CGRect
        public let buttons: CGRect
        public let room: Int
        /// Whether the buttons are a bar along the bottom edge, or in Classic Browser's row, rather than a pill
        /// against a side edge.
        public let bar: Bool
        public let addressAtTop: Bool
        public let onRight: Bool
        /// The buttons after the address in Classic Browser's row, whose `buttons` stand before it. Nil in Xenon.
        public var trailing: CGRect?
        fileprivate var railTop: CGFloat = 0

        /// How much of the pane's bottom edge the controls take: up to the top of an address that rests there,
        /// or of a button bar.
        public func bottomReach(in pane: CGSize, hasButtons: Bool) -> CGFloat {
            let barAtBottom = hasButtons && bar && (trailing == nil || !addressAtTop)
            return max(addressAtTop ? 0 : pane.height - address.minY, barAtBottom ? pane.height - buttons.minY : 0)
        }

        /// What these controls leave behind when they hide, given the stored choice. Xenon always leaves the edge
        /// tab while a page's field is `typing`, clear of the keyboard.
        public func hidden(_ stored: HiddenToolbars, typing: Bool = false) -> HiddenToolbars {
            trailing == nil ? (typing ? .edgeTab : stored) : BrowserStyle.classic.hidden(stored)
        }

        /// With the buttons gone, the host rests on the address's own row, even above a stacked bar.
        public var recallPillCenter: CGPoint {
            CGPoint(x: alone.midX, y: addressAtTop ? alone.minY + HiddenToolbars.pillHeight / 2
                                                  : alone.maxY - HiddenToolbars.pillHeight / 2)
        }
    }

    /// The edge the address takes: its own, or the other end while the controls are moved aside.
    public static func addressAtTop(_ atTop: Bool, aside: Bool) -> Bool { atTop != aside }

    /// `slots` receives the available room and whether this pass lays out a bottom bar. It returns the
    /// number of slots occupied. Moved `aside` for a moment, the controls stand clear of every place they rest in:
    /// the address at the other end, in the free status band where the top has one, and the buttons on the other
    /// side, or a bar as a pill between the two addresses. The stored places are left as they are, for the
    /// controls to return to.
    ///
    /// `classic` holds the button slots on either side of the address in Classic Browser. Its row takes the place
    /// of everything above but the address's edge: there is no pill to move, and nothing to move aside.
    public static func controls(pane: CGSize, lane: CGRect?, addressAtTop storedTop: Bool, safeBottom: CGFloat = 0,
                                windowControls: CGFloat = 0, atBottom: Bool, beside: Bool,
                                onRight storedRight: Bool, fraction: CGFloat, handle: Bool, railTop: CGFloat = 0, aside: Bool = false,
                                classic: (leading: Int, trailing: Int)? = nil,
                                slots: (_ room: Int, _ bar: Bool) -> Int) -> Controls {
        if let classic {
            return classicRow(pane: pane, lane: lane, atTop: storedTop, safeBottom: safeBottom,
                              windowControls: windowControls, slots: classic)
        }
        let resting = addressFrame(pane: pane, lane: lane, atTop: storedTop, safeBottom: safeBottom,
                                   windowControls: windowControls)
        let bar = atBottom ? bottomBar(pane: pane, slots: slots(barRoom(pane: pane), true), address: resting,
                                       beside: beside, safeBottom: safeBottom) : nil
        let run = pillRun(pane: pane, rows: [resting], railTop: railTop)
        guard aside else {
            if let bar {
                return Controls(address: bar.address, alone: resting, buttons: bar.bar, room: barRoom(pane: pane),
                                bar: true, addressAtTop: storedTop, onRight: storedRight, railTop: railTop)
            }
            let room = pillRoom(run, handle: handle)
            let pill = pillFrame(onRight: storedRight, fraction: fraction, pane: pane, run: run,
                                 buttons: slots(room, false), handle: handle)
            return Controls(address: resting, alone: resting, buttons: pill, room: room, bar: false,
                            addressAtTop: storedTop, onRight: storedRight, railTop: railTop)
        }
        let atTop = addressAtTop(storedTop, aside: true)
        var alone = addressFrame(pane: pane, lane: lane, atTop: atTop, safeBottom: safeBottom,
                                 windowControls: windowControls)
        if let bar {
            // A bar keeps the bottom edge it rests on, so the address moved down stops above it.
            if alone.intersects(bar.bar) { alone = alone.offsetBy(dx: 0, dy: bar.bar.minY - 8 - alone.maxY) }
        } else {
            // The pill keeps its side's end of the edge the address moves to, so the address narrows between.
            let pill = pillFrame(onRight: storedRight, fraction: fraction, pane: pane, run: run,
                                 buttons: slots(pillRoom(run, handle: handle), false), handle: handle)
            if alone.intersects(pill) {
                let margin = storedRight ? pane.width - pill.minX : pill.maxX
                let width = max(0, pane.width - 2 * (margin + 8))
                if width >= minimumAddressWidth {
                    alone = alone.insetBy(dx: max(0, (alone.width - width) / 2), dy: 0)
                } else {
                    // Keep a readable row beyond the old rail if there is room. The new rail
                    // always reserves the address row, even in a very short window.
                    let y = atTop ? pill.maxY + 8 : pill.minY - 8 - addressHeight
                    let row = alone.offsetBy(dx: 0, dy: y - alone.minY)
                    if row.minY >= 0, row.maxY <= pane.height, !row.intersects(resting) {
                        alone = row
                    }
                }
            }
        }
        let rows = [alone, bar?.address ?? resting] + (bar.map { [$0.bar] } ?? [])
        let onRight = bar == nil ? !storedRight : storedRight
        let free = pillRun(pane: pane, rows: rows, railTop: railTop)
        let room = pillRoom(free, handle: handle)
        // Keeping the saved height here can cover the opposite corner. Center only the temporary pill.
        let pill = pillFrame(onRight: onRight, fraction: 0.5, pane: pane, run: free,
                             buttons: slots(room, false), handle: handle)
        return Controls(address: alone, alone: alone, buttons: pill, room: room, bar: false, addressAtTop: atTop,
                        onRight: onRight, railTop: railTop)
    }

    /// Classic Browser's row: a group of buttons at each end of the address's edge, with the address between them,
    /// centered on the pane where they leave it room.
    private static func classicRow(pane: CGSize, lane: CGRect?, atTop: Bool, safeBottom: CGFloat,
                                   windowControls: CGFloat, slots: (leading: Int, trailing: Int)) -> Controls {
        let resting = addressFrame(pane: pane, lane: lane, atTop: atTop, safeBottom: safeBottom)
        let start = atTop ? max(lane?.minX ?? 0, windowControls - 8) + 16 : 16
        let end = (atTop ? lane?.maxX ?? pane.width : pane.width) - 16
        func group(_ slots: Int, at x: CGFloat) -> CGRect {
            CGRect(x: x, y: resting.minY, width: CGFloat(slots) * 44 + 2, height: addressHeight)
        }
        let leading = group(slots.leading, at: start)
        let trailing = group(slots.trailing, at: end - CGFloat(slots.trailing) * 44 - 2)
        let free = (min: leading.maxX + 8, max: trailing.minX - 8)
        let width = max(0, min(360, free.max - free.min))
        let address = CGRect(x: min(max((pane.width - width) / 2, free.min), free.max - width), y: resting.minY,
                             width: width, height: addressHeight)
        return Controls(address: address, alone: address, buttons: leading, room: slots.leading, bar: true,
                        addressAtTop: atTop, onRight: false, trailing: trailing)
    }

    /// How a page sits under the top status band and where its scroll lands after a change.
    ///
    /// Only a page with a fixed or sticky bar of its own (`pinsItsTop`) is held below the band when
    /// `keepsBarsBelowTop` is on. Every other page fills the window and starts inset by `shownTop`, so
    /// `100vh`/`100svh` keeps the full height and scrolls cleanly into the band without jumping when
    /// the toolbars hide or return. While the controls are hidden, a host pill they leave at the top
    /// (`recallTop`) holds a page below itself in the same way when the page's bar (`topBar`) would reach it.
    public struct PageTop: Equatable, Sendable {
        public let band: CGFloat
        public let inset: CGFloat
        public let shownTop: CGFloat
        public let clipsToBounds: Bool
        public let offset: CGFloat

        public init(band: CGFloat, inset: CGFloat, shownTop: CGFloat, clipsToBounds: Bool, offset: CGFloat) {
            self.band = band
            self.inset = inset
            self.shownTop = shownTop
            self.clipsToBounds = clipsToBounds
            self.offset = offset
        }
    }

    /// How far down a pane a host pill at its top keeps a page's own top bar, in the coordinates of `placement`.
    /// Hidden controls that leave an edge tab, or a pill at the bottom, leave the top to the page.
    public static func recallTop(placement: Controls, hidden: HiddenToolbars) -> CGFloat? {
        guard placement.hidden(hidden) == .addressPill, placement.addressAtTop else { return nil }
        return placement.recallPillCenter.y + HiddenToolbars.pillReach
    }

    /// `topBar` is the height of a page's own top bar, or 0 for a page without one.
    public static func pageTop(
        top: CGFloat,
        atWindowTop: Bool = true,
        previousShownTop: CGFloat,
        controls: ControlsVisibility,
        recallTop: CGFloat? = nil,
        topBar: CGFloat = 0,
        dragging: Bool = false,
        keepsBarsBelowTop: Bool,
        pinsItsTop: Bool,
        previousBand: CGFloat,
        previousInset: CGFloat,
        offset: CGFloat,
        mounted: Bool,
        usesObscuredInsets: Bool = false
    ) -> PageTop {
        let controlsShown = controls == .shown
        // When the controls return after hiding the status bar, UIKit can report `top == 0` for a frame
        // before the status bar's safe area comes back. Keep the last non-zero top band while the pane
        // still touches the top edge so `contentInset.top` never dips to 0 and jumps the scroll.
        let shownTop = !atWindowTop ? 0 : (controlsShown && top > 0 ? top : previousShownTop)
        // The pill stands below whatever safe area is left. A bar that ends above the pill keeps the top edge, and
        // any other clears the safe area and the pill with one band.
        let pillEnds = max(0, top + (recallTop ?? -.infinity))
        let recalled = controlsShown || topBar <= pillEnds - 2 * HiddenToolbars.pillReach ? 0 : pillEnds
        let clearsTop = (keepsBarsBelowTop && pinsItsTop) || recalled > 0
        let band = clearsTop && controlsShown ? shownTop : recalled
        // Hiding the controls explicitly (`.away`, when not mid-drag) drops the top inset so the page
        // glides up to fill the freed status band, and restores it smoothly when controls return.
        let inset = clearsTop && !usesObscuredInsets ? 0 : max(recalled, controls == .away && !dragging ? 0 : shownTop)
        let atTop = offset <= -previousInset
        let nextOffset: CGFloat
        if !mounted || usesObscuredInsets {
            // A tab joining a fresh host keeps its scroll; a brand-new tab at its top seats at `-inset`. A page part
            // way through an inset that shrinks closes the gap that would leave, unless a finger holds it there.
            nextOffset = previousInset == inset || (dragging && !atTop) ? offset : atTop ? -inset : max(-inset, offset)
        } else if atTop {
            nextOffset = -inset
        } else {
            // Keep the visible document fixed on screen when the web view's own frame moves.
            nextOffset = max(-inset, offset + band - previousBand)
        }
        return PageTop(band: band, inset: inset, shownTop: shownTop, clipsToBounds: clearsTop, offset: nextOffset)
    }

    /// How a page's own bottom bars keep clear of the controls on the bottom edge.
    ///
    /// The web view runs under the controls and the home indicator. Where WebKit takes obscured insets (iOS 26)
    /// it holds the page's fixed and sticky bars above `obscured` while the page itself still scrolls behind the
    /// controls. `100vh` keeps the window's height, and `100svh` ends above `expanded`. Before that,
    /// `legacyBottom` has the page keep as clear with its frame or its scroll inset.
    public struct PageBottom: Equatable, Sendable {
        /// The most of the web view's bottom edge the controls take, whether or not they are on screen.
        public let expanded: CGFloat
        public let obscured: CGFloat

        public static let none = PageBottom(expanded: 0, obscured: 0)

        public init(expanded: CGFloat, obscured: CGFloat) {
            self.expanded = expanded
            self.obscured = obscured
        }
    }

    /// SwiftUI includes a docked keyboard in the pane's inset. The window includes only the display's edges.
    public static func hasKeyboard(safeBottom: CGFloat, windowBottom: CGFloat) -> Bool {
        safeBottom > windowBottom
    }

    /// `placement` is where the pane's controls rest, and `safeBottom` the inset under the pane, which the web
    /// view runs into. WebKit keeps the page clear of the keyboard by itself, as it
    /// does while the address is typed into (`editing`): the page then gives up nothing more, and the run the
    /// controls take stays `previousExpanded`, what it was before the keyboard came up.
    public static func pageBottom(pane: CGSize, placement: Controls, hasButtons: Bool, safeBottom: CGFloat,
                                  keyboard: Bool, previousExpanded: CGFloat, controls: ControlsVisibility,
                                  editing: Bool, hidden: HiddenToolbars = .edgeTab) -> PageBottom {
        let reach = placement.bottomReach(in: pane, hasButtons: hasButtons)
        // A page's bar stands as far above the controls as one row of them stands above another.
        let expanded = keyboard ? previousExpanded : reach > 0 ? reach + 8 + safeBottom : 0
        let obscured: CGFloat
        if keyboard || editing {
            obscured = 0
        } else if controls == .shown {
            obscured = expanded
        } else if placement.hidden(hidden) == .addressPill && !placement.addressAtTop {
            obscured = pane.height - placement.recallPillCenter.y + HiddenToolbars.pillReach + safeBottom
        } else {
            obscured = 0
        }
        return PageBottom(expanded: expanded, obscured: obscured)
    }

    /// In a scaled window the keyboard's offscreen frame can still overlap the page in window coordinates.
    /// WebKit scrolls fixed bars against that shorter visual viewport. Keep the layout viewport inside it
    /// until scrolling ends, then let the bottom edge expand without displacing the header.
    public static func obscuredBottom(shown: CGFloat, page: CGRect, hiddenKeyboard: CGRect,
                                      scrolling: Bool) -> CGFloat {
        guard scrolling, hiddenKeyboard.minY > page.minY, hiddenKeyboard.maxY >= page.maxY,
              hiddenKeyboard.intersects(page) else { return shown }
        // At equality the visual viewport never resizes on release, so sites keep measuring the
        // shorter layout. Stop at the first whole point inside the visible edge.
        let inset = (page.maxY - hiddenKeyboard.minY).rounded(.down) + 1
        return inset < page.height ? max(shown, inset) : shown
    }

    /// How a page keeps clear of `obscured` where WebKit takes no obscured insets (before iOS 26). One that pins
    /// a bar of its own to its bottom ends `band` above the edge, and its bar with it. Any other runs to the
    /// edge behind the controls, and scrolls `inset` clear of them at its end.
    public static func legacyBottom(obscured: CGFloat, pinsItsBottom: Bool) -> (band: CGFloat, inset: CGFloat) {
        pinsItsBottom ? (obscured, 0) : (0, obscured)
    }

    /// Where the web view stands in its pane, where WebKit takes no obscured insets (before iOS 26): from `band` down
    /// to what `legacyBottom` leaves it. `cover` is the strip a page that ends above the controls gives up, and
    /// `inset` the scroll inset of one that runs behind them.
    public static func legacyPage(bounds: CGRect, band: CGFloat, obscured: CGFloat, pinsItsBottom: Bool)
        -> (frame: CGRect, cover: CGRect, inset: CGFloat) {
        var clear = legacyBottom(obscured: obscured, pinsItsBottom: pinsItsBottom)
        // A window with no height for the controls and a page above them keeps its page.
        if bounds.height - band <= clear.band { clear.band = 0 }
        let frame = CGRect(x: bounds.minX, y: bounds.minY + band,
                           width: bounds.width, height: bounds.height - band - clear.band)
        return (frame, CGRect(x: 0, y: frame.maxY, width: bounds.width, height: clear.band), clear.inset)
    }

    /// How much of the web view's top edge the page is told is covered, where WebKit takes obscured insets.
    ///
    /// A page that rests inset below the status band hangs its own bottom bar that far below the window's
    /// bottom edge, or the controls on it, unless WebKit is told of the band. Told of anything, WebKit stops
    /// counting the scroll view's own top inset and seats a new page at what it is told. So while the controls
    /// and the band are `shown`, or sliding to or from their places, the band is declared: all of it over a page whose bars keep below the band,
    /// and otherwise as much of it as still shows above the page, which then scrolls up under the status icons.
    /// A page `clipped` below the band by a bar of its own is told of the band as it slides in, and of no less
    /// than it was told (`previous`) when that bar is first found. Hidden controls leave only the band, and a
    /// page is told of what is left of theirs as it slides out.
    public static func obscuredTop(band: CGFloat, inset: CGFloat, offset: CGFloat, previous: CGFloat, shown: Bool,
                                   clipped: Bool, keepsBarsBelowTop: Bool) -> CGFloat {
        guard shown else { return band }
        if clipped { return max(band, min(previous, inset)) }
        return max(band, keepsBarsBelowTop ? inset : min(max(-offset, 0), inset))
    }

    public static func recallTarget(for size: CGSize) -> CGSize {
        CGSize(width: max(44, size.width + 22), height: max(60, size.height + 8))
    }

    /// The nub hidden controls leave behind, which recalls them: a slim capsule on the side edge the buttons
    /// keep, at the height they rest at. Its touch target stays out of the rows a site's own header
    /// and bottom bar take, while the pane has the height for that.
    public static func recallNubFrame(pane: CGSize, placement: Controls, size: CGSize) -> CGRect {
        // A bar rests along the bottom edge, so its nub takes the lowest place its side has.
        let rest = placement.bar ? pane.height : placement.buttons.midY
        let target = recallTarget(for: size).height
        let clear = min(120 + target / 2, pane.height / 2)
        let lower = placement.railTop + min(target, pane.height - placement.railTop) / 2
        let midY = max(lower, min(max(rest, clear), pane.height - clear))
        return CGRect(x: placement.onRight ? pane.width - size.width - 6 : 6, y: midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// Page frames describe tabs. A fold without Split View divides usable space within one tab.
    public let primary: CGRect
    public let chrome: CGRect
    public let regions: (first: CGRect, second: CGRect)?

    /// Side controls stay below a horizontal fold. The address and bottom bar keep the window edges.
    public var railTop: CGFloat { regions?.second.minY ?? 0 }

    public func content(addressAtTop: Bool) -> CGRect {
        guard let regions, railTop > 0 else { return chrome }
        return addressAtTop ? regions.first : regions.second
    }

    public let companion: CGRect?
    public let supportsSplit: Bool

    /// The fold that divides `window`, from the ones iOS reports for it. A flat hinge has an inactive one, and an app
    /// opened while the Duo unfolds can get one that stays inactive. A hinge at rest half open counts that one too.
    public static func division(among folds: [(frame: CGRect, isActive: Bool)], restsHalfOpen: Bool, in window: CGRect) -> CGRect? {
        // The previous display can report its fold after the cover has already resized.
        guard let fold = folds.first(where: \.isActive) ?? (restsHalfOpen ? folds.first : nil) else { return nil }
        return window.contains(fold.frame) ? fold.frame : nil
    }

    public init(size: CGSize, division: CGRect?, split: Bool, onRight: Bool = true,
                window: CGSize? = nil, keyboardHeight: CGFloat = 0) {
        let window = window ?? size
        supportsSplit = window.width >= (Self.usesCompactToolbar(in: window) ? 700 : 640)
        let split = split && supportsSplit
        var bounds = CGRect(origin: .zero, size: size)
        // A keyboard can cover the entire lower page. Only a stacked split needs the part
        // behind it to locate the fold. Flat and side-by-side pages keep their usable height.
        if split, let division, division.width > division.height {
            bounds.size.height += max(0, keyboardHeight)
        }
        // A vertical division can extend through the top and bottom safe areas. A horizontal
        // one wider than this window belongs to the previous display, even if it still intersects.
        if let gap = division, gap.width <= bounds.width, gap.intersects(bounds), !gap.isEmpty {
            let vertical = gap.height > gap.width
            let first = vertical
                ? CGRect(x: 0, y: 0, width: gap.minX, height: bounds.height)
                : CGRect(x: 0, y: 0, width: bounds.width, height: gap.minY)
            let second = vertical
                ? CGRect(x: gap.maxX, y: 0, width: bounds.maxX - gap.maxX, height: bounds.height)
                : CGRect(x: 0, y: gap.maxY, width: bounds.width, height: bounds.maxY - gap.maxY)
            if bounds.contains(first), bounds.contains(second), !first.isEmpty, !second.isEmpty {
                primary = split ? first : bounds
                companion = split ? second : nil
                regions = split ? nil : (first, second)
                chrome = !split && vertical ? (onRight ? second : first) : primary
                return
            }
        }
        regions = nil
        if split {
            let width = floor(size.width / 2)
            primary = CGRect(x: 0, y: 0, width: width, height: size.height)
            companion = CGRect(x: width, y: 0, width: size.width - width, height: size.height)
        } else {
            primary = CGRect(origin: .zero, size: size)
            companion = nil
        }
        chrome = primary
    }
}

/// The two layouts Toolbars keeps settings for, told apart by the rule that lays the window out.
public enum ToolbarLayout: String, CaseIterable, Identifiable, Sendable {
    case compact, wide

    public var id: Self { self }

    /// The layout a window of `size` uses.
    public init(window size: CGSize) {
        self = BrowserLayout.usesCompactToolbar(in: size) ? .compact : .wide
    }

    /// The display a window is on, which keeps a Browser Layout of its own. The screen decides, so a narrow window
    /// or pane on a large display still has that display's. A window too large for the smaller display names the
    /// other while the screen is unknown or still reports the last one, and any other window then stays on the
    /// display it was `last` on.
    public init(screen: CGSize?, window: CGSize, last: ToolbarLayout?) {
        self.init(window: window)
        guard self == .compact else { return }
        if let screen, screen.width > 0, screen.height > 0 {
            self.init(window: screen)
        } else if let last {
            self = last
        }
    }

    /// The layout's name: the display it is for on a device that folds, the window's width elsewhere.
    public func title(folds: Bool) -> String {
        switch (self, folds) {
        case (.compact, true): "Folded"
        case (.wide, true): "Unfolded"
        case (.compact, false): "Compact"
        case (.wide, false): "Wide"
        }
    }

    /// A window of the layout's kind, to preview it on a display that shows the other.
    public func sample(folds: Bool) -> CGSize {
        switch (self, folds) {
        case (.compact, true): CGSize(width: 466, height: 678)
        case (.wide, true): CGSize(width: 951, height: 600)
        case (.compact, false): CGSize(width: 393, height: 760)
        case (.wide, false): CGSize(width: 1180, height: 800)
        }
    }
}

/// The Browser Layout choice, for the controls over a page. Raw values are both the stored and the displayed choice.
/// Every setting for where Xenon's controls stand is kept, unused, while Classic Browser is chosen.
public enum BrowserStyle: String, CaseIterable, Sendable {
    case xenon = "Xenon"
    case classic = "Classic Browser"

    /// The smaller display's choice, and the larger display's. A device that doesn't fold only ever uses one.
    public static let key = "xenon.browserLayout"
    public static let openKey = "xenon.browserLayout.open"

    public init(stored: String?) {
        self = stored.flatMap(Self.init) ?? .xenon
    }

    /// The edge a pane's address takes, and the free status band it can use. Classic Browser puts it at the top
    /// of a wide window's pane, unless a split leaves too little width for the row, and at the bottom elsewhere.
    public func address(storedTop: Bool, window: ToolbarLayout, pane: CGSize, lane: CGRect?) -> (atTop: Bool, lane: CGRect?) {
        guard self == .classic else { return (storedTop, lane) }
        return (window == .wide && pane.width >= 550, lane.flatMap { $0.width >= 432 ? $0 : nil })
    }

    /// Classic Browser has no side edge to leave a tab on, so its address stays behind as a pill.
    public func hidden(_ stored: HiddenToolbars) -> HiddenToolbars { self == .classic ? .addressPill : stored }
}

/// Whether a pane's floating controls are on screen. Hidden, they leave a nub on a side edge.
public enum ControlsVisibility: Equatable, Sendable {
    case shown
    /// Hidden until the page scrolls back up.
    case tucked
    /// Hidden until the nub is tapped.
    case away

    public var scrolledUp: ControlsVisibility { self == .tucked ? .shown : self }
}

/// What remains when the toolbars hide. Both layouts share the same choice and dimensions.
public enum HiddenToolbars: String, CaseIterable, Sendable {
    case edgeTab = "Edge Tab"
    case addressPill = "Address Pill"

    public static let key = "xenon.toolbars.hidden"
    public static let widthKey = "xenon.toolbars.width"
    public static let heightKey = "xenon.toolbars.height"
    public static let widths = 16.0...40.0
    public static let heights = 36.0...120.0
    public static let pillHeight: CGFloat = 30
    /// How far from the pill's middle a page's own bars stay. The usual 8pt gap also clears the extra 7pt of the
    /// pill's 44pt tap target.
    static let pillReach = pillHeight / 2 + 8
    public static let defaultSize = CGSize(width: 22, height: 52)

    public init(stored: String?) {
        self = stored.flatMap(Self.init(rawValue:)) ?? .edgeTab
    }

    public static func size(width: Double, height: Double) -> CGSize {
        CGSize(width: min(widths.upperBound, max(widths.lowerBound, width)),
               height: min(heights.upperBound, max(heights.lowerBound, height)))
    }
}

/// The Hide Toolbars setting. Raw values are both the stored and the displayed choice.
public enum ToolbarHiding: String, CaseIterable, Sendable {
    case never = "Never"
    case onScroll = "When scrolling down"
    case untilTapped = "Until tapped"

    /// The folded display's choice, and the open display's.
    public static let key = "xenon.toolbars.hide"
    public static let openKey = "xenon.toolbars.hide.open"

    public static func current(folded: Bool) -> ToolbarHiding {
        UserDefaults.standard.string(forKey: folded ? key : openKey).flatMap(ToolbarHiding.init) ?? .onScroll
    }

    public func scrolledDown(from visibility: ControlsVisibility) -> ControlsVisibility {
        guard visibility == .shown else { return visibility }
        switch self {
        case .never: return .shown
        case .onScroll: return .tucked
        case .untilTapped: return .away
        }
    }

    /// Where a drag that took the page from `anchor` to `offset` leaves the controls, or nil while it has
    /// not gone far enough to say. Hiding takes travel inside `range`, the offsets the page rests at:
    /// pulling a page past its end is not scrolling it.
    public func dragged(_ visibility: ControlsVisibility, from anchor: CGFloat, to offset: CGFloat,
                        within range: ClosedRange<CGFloat>) -> ControlsVisibility? {
        let travel = min(max(offset, range.lowerBound), range.upperBound)
            - min(max(anchor, range.lowerBound), range.upperBound)
        if travel > 30 { return scrolledDown(from: visibility) }
        if offset - anchor < -16 { return visibility.scrolledUp }
        return nil
    }
}

/// A setting that is a choice of items in an order, stored as their names with commas between.
public protocol StoredOrder: RawRepresentable, CaseIterable, Equatable where RawValue == String {
    static func canAdd(_ item: Self, to shown: [Self]) -> Bool
}

extension StoredOrder {
    /// The stored items in their order: each once, unknown names dropped.
    public static func named(_ raw: String) -> [Self] {
        raw.split(separator: ",").reduce(into: []) { shown, name in
            if let item = Self(rawValue: String(name)), !shown.contains(item) { shown.append(item) }
        }
    }

    public static func canAdd(_ item: Self, to shown: [Self]) -> Bool { !shown.contains(item) }

    public static func insert(_ item: Self, at index: Int, into shown: [Self], canInsert: ((Self) -> Bool)? = nil) -> String {
        guard canInsert?(item) ?? canAdd(item, to: shown), (0...shown.count).contains(index) else { return store(shown) }
        var edited = shown
        edited.insert(item, at: index)
        return store(edited)
    }

    /// The destination is the final index, after lifting the moving items.
    public static func move(_ items: [Self], to index: Int, in shown: [Self]) -> String {
        var edited = shown.filter { !items.contains($0) }
        guard (0...edited.count).contains(index) else { return store(shown) }
        edited.insert(contentsOf: shown.filter(items.contains), at: index)
        return store(edited)
    }

    public static func remove(_ items: [Self], from shown: [Self]) -> String {
        store(shown.filter { !items.contains($0) })
    }

    public static func store(_ shown: [Self]) -> String {
        shown.map(\.rawValue).joined(separator: ",")
    }
}

/// These actions belong to a live context. Only their opt-outs are stored, never their positions.
public enum ContextualButton: String, StoredOrder, Identifiable, Sendable {
    case hideReader, readerAppearance, pauseResume, stopListening, putBack, showOriginal
    public var id: Self { self }
    public static let hiddenKey = "xenon.toolbars.hiddenContextualButtons"

    public enum Context: CaseIterable, Sendable {
        case reader, listening, moveAside, translated

        public var buttons: [ContextualButton] {
            switch self {
            case .reader: [.hideReader, .readerAppearance]
            case .listening: [.pauseResume, .stopListening]
            case .moveAside: [.putBack]
            case .translated: [.showOriginal]
            }
        }
    }

    public static func active(reader: Bool, listening: Bool, aside: Bool = false, translated: Bool = false,
                              hidden: String) -> [Self] {
        guard reader || listening || aside || translated else { return [] }
        let excluded = named(hidden)
        // Keep transport controls within reach when contexts share a short edge.
        var actions: [Self] = []
        if listening { actions += Context.listening.buttons }
        if aside { actions += Context.moveAside.buttons }
        if translated { actions += Context.translated.buttons }
        if reader { actions += Context.reader.buttons }
        return actions.filter { !excluded.contains($0) }
    }

    /// The saved toggle this action temporarily replaces on the toolbar or in More.
    public var replacedButton: ToolbarButton? {
        switch self {
        case .hideReader: .reader
        case .putBack: .moveAside
        case .showOriginal: .translate
        case .pauseResume: .listen
        case .readerAppearance, .stopListening: nil
        }
    }
}

/// What the movable button pill can hold. The stored setting is the shown buttons, top to bottom.
public enum ToolbarButton: String, StoredOrder, Identifiable, Sendable {
    case backForward, handle, share, tabs, search, bookmarks, newTab, reload, history, reader, find,
         addBookmark, addReadingList, newPrivateTab, closeTab, copyLink, translate, darkPage, desktopSite,
         contentBlockers, hideToolbars, settings, pageMenu, favorites, downloads, siteSettings, moveAside, profiles, feedback,
         pageZoom, fullPageScreenshot, printPage, exportPDF, markup, listen

    public static let key = "xenon.pill.buttons"
    public static let standard = "backForward,handle,share,tabs"

    /// A side toolbar offers Profiles before Tabs once another profile exists, unless More already keeps it.
    public static func standard(offeringProfiles: Bool, overflow: String) -> String {
        guard offeringProfiles, !named(overflow).contains(.profiles) else { return standard }
        let usual = stored(standard)
        return insert(.profiles, at: usual.firstIndex(of: .tabs) ?? usual.count, into: usual)
    }

    /// The most buttons the pill holds, Back and Forward counting as two.
    public static let limit = 8

    public var id: Self { self }

    /// The room a button takes against `limit`. The handle is no button and takes none.
    public var weight: Int { self == .backForward ? 2 : self == .handle ? 0 : 1 }

    public static func canAdd(_ item: Self, to shown: [Self]) -> Bool {
        canAdd(item, to: shown, capacity: limit)
    }

    private static func canAdd(_ item: Self, to shown: [Self], capacity: Int) -> Bool {
        !shown.contains(item) && shown.reduce(item.weight) { $0 + $1.weight } <= capacity
    }

    /// Settings can hide the handle. In-place editing must preserve its own entry point.
    public static func remove(_ item: Self, from shown: [Self]) -> String {
        item == .handle ? store(shown) : remove([item], from: shown)
    }

    /// In TestFlight the side slot replaces any saved feedback shortcut, outside the usual limit.
    public static func fitting(_ raw: String, room: Int, bar: Bool = false, testFlight: Bool = false)
        -> (shown: [ToolbarButton], left: [ToolbarButton]) {
        fitting(named(raw), room: room, bar: bar, testFlight: testFlight)
    }

    private static func fitting(_ buttons: [Self], room: Int, bar: Bool = false, testFlight: Bool = false)
        -> (shown: [Self], left: [Self]) {
        let feedback = testFlight && !bar && room > 0
        var remaining = min(limit, room - (feedback ? 1 : 0))
        var shown: [ToolbarButton] = []
        var left: [ToolbarButton] = []
        for button in buttons {
            if testFlight && button == .feedback {
                if feedback { shown.append(button) }
            } else if button.weight <= remaining {
                shown.append(button)
                remaining -= button.weight
            } else {
                left.append(button)
            }
        }
        if feedback && !shown.contains(.feedback) { shown.append(.feedback) }
        return (shown, left)
    }

    public static let overflowKey = "xenon.pill.overflow"
    public static let feedbackIndexKey = "xenon.pill.testFlightFeedbackIndex"

    /// Permanent menu choices stay in their own order. Pinning an action takes precedence.
    public static func overflow(_ buttons: [Self], excluding pinned: [Self]) -> [Self] {
        buttons.filter { $0 != .handle && !pinned.contains($0) }
    }

    /// A saved More menu owns one permanent slot. Only this limit can move a saved
    /// button; a short window and contextual controls affect Layout alone.
    public struct Order: Equatable, Sendable {
        // Keep the full toolbar order, including the slot lent to More. A button
        // deliberately moved to More no longer has a slot in this list.
        private let saved: [ToolbarButton]
        private let regular: [ToolbarButton]
        public let more: [ToolbarButton]
        /// Required in TestFlight, but movable. A missing position means the end of the rail.
        public let locked: ToolbarButton?
        public let feedbackIndex: Int?

        public init(_ raw: String, overflow: String = "", testFlight: Bool = false, feedbackIndex: Int? = nil) {
            let fixed: ToolbarButton? = testFlight ? .feedback : nil
            locked = fixed
            self.feedbackIndex = testFlight ? feedbackIndex.map { max(0, $0) } : nil
            let buttons = ToolbarButton.named(raw).filter { $0 != fixed }
            saved = ToolbarButton.fitting(buttons, room: ToolbarButton.limit).shown
            let items = ToolbarButton.named(overflow).filter { $0 != fixed }
            if ToolbarButton.overflow(items, excluding: saved).isEmpty {
                regular = saved
                more = []
            } else {
                let fit = ToolbarButton.fitting(saved, room: ToolbarButton.limit - 1)
                regular = fit.shown
                // Prepend a newly displaced action, but honor a later reorder in Settings.
                more = fit.left.filter { !items.contains($0) } + ToolbarButton.overflow(items, excluding: fit.shown)
            }
        }

        public var pinned: [ToolbarButton] {
            guard let locked else { return regular }
            var buttons = regular
            buttons.insert(locked, at: min(regular.count, max(0, feedbackIndex ?? regular.count)))
            return buttons
        }

        public var used: Int { regular.reduce(0) { $0 + $1.weight } }
        public var toolbarValue: String { ToolbarButton.store(saved) }
        public var pinnedValue: String { ToolbarButton.store(pinned) }
        public var moreValue: String { ToolbarButton.store(more) }
        public var capacity: Int { ToolbarButton.limit - (more.isEmpty ? 0 : 1) }
        public var choices: [ToolbarButton] { ToolbarButton.allCases.filter { $0 != locked } }

        /// A TestFlight edit must not erase the other build's optional shortcut.
        /// If the last regular slot was taken, leave that shortcut in More.
        public func saving(over previous: Self) -> Self {
            guard let locked else { return self }
            var buttons = saved
            var extras = more
            if let index = previous.saved.firstIndex(of: locked) {
                if ToolbarButton.canAdd(locked, to: buttons) {
                    buttons.insert(locked, at: min(index, buttons.count))
                } else {
                    extras.append(locked)
                }
            } else if let index = previous.more.firstIndex(of: locked) {
                extras.insert(locked, at: min(index, extras.count))
            }
            return Self(ToolbarButton.store(buttons), overflow: ToolbarButton.store(extras))
        }

        public func canPin(_ item: ToolbarButton) -> Bool {
            item != locked && !more.contains(item) && ToolbarButton.canAdd(item, to: regular, capacity: capacity)
        }

        public func keeping(_ item: ToolbarButton, inMore keep: Bool) -> Self {
            guard item != .handle, item != locked, more.contains(item) != keep else { return self }
            let items = keep ? more + [item] : more.filter { $0 != item }
            if keep && regular.contains(item) {
                let index = feedbackIndex.map { pinned.prefix($0).filter { $0 != item }.count }
                return Self(ToolbarButton.remove(item, from: saved), overflow: ToolbarButton.store(items),
                            testFlight: locked != nil, feedbackIndex: index)
            }
            return replacingMore(ToolbarButton.store(items))
        }

        public func replacingMore(_ updated: String) -> Self {
            let items = ToolbarButton.named(updated)
            // Removing the displaced action itself cancels its return.
            let retained = saved.filter { regular.contains($0) || items.contains($0) }
            return Self(ToolbarButton.store(retained), overflow: updated, testFlight: locked != nil, feedbackIndex: feedbackIndex)
        }

        public func replacingToolbar(_ updated: String) -> Self {
            let edited = ToolbarButton.named(updated)
            let index = locked.flatMap { edited.firstIndex(of: $0) }
            let position = index == edited.indices.last ? nil : index
            var buttons = ToolbarButton.fitting(edited.filter { $0 != locked }, room: ToolbarButton.limit).shown
            if buttons == regular {
                return Self(toolbarValue, overflow: moreValue, testFlight: locked != nil, feedbackIndex: position)
            }
            if let displaced = saved.first(where: { !regular.contains($0) }),
               ToolbarButton.canAdd(displaced, to: buttons) {
                let trailingHandle = saved.last == .handle && buttons.last == .handle
                buttons.insert(displaced, at: buttons.count - (trailingHandle ? 1 : 0))
            }
            return Self(ToolbarButton.store(buttons), overflow: moreValue, testFlight: locked != nil, feedbackIndex: position)
        }
    }

    /// Only the side toolbar gets temporary controls. Never write this projection back to settings.
    public struct Layout: Equatable, Sendable {
        public static let empty = Layout(shown: [], left: [])
        public let shown: [ToolbarButton]
        public let left: [ToolbarButton]
        public fileprivate(set) var inline: [ContextualButton] = []
        public fileprivate(set) var inMore: [ContextualButton] = []
        public fileprivate(set) var hasMenu = false

        public func slots(forward: Bool) -> Int {
            shown.reduce(inline.count + (hasMenu ? 1 : 0)) {
                $0 + ($1 == .backForward && !forward ? 1 : $1.weight)
            }
        }
    }

    public static func layout(_ raw: String, room: Int, bar: Bool, testFlight: Bool,
                              overflow: String, contextual: [ContextualButton] = []) -> Layout {
        guard !bar, room > 0 else {
            let fit = fitting(raw, room: room, bar: bar, testFlight: testFlight)
            return Layout(shown: fit.shown, left: fit.left)
        }
        let promoted = contextual.compactMap(\.replacedButton)
        let order = promoted.isEmpty ? raw : store(named(raw).filter { !promoted.contains($0) })
        let normal = fitting(order, room: room, testFlight: testFlight)
        let extra = self.overflow(named(overflow), excluding: normal.shown + normal.left + promoted)
        if extra.isEmpty, normal.left.isEmpty, contextual.isEmpty {
            return Layout(shown: normal.shown, left: [])
        }
        let capacity = min(limit + (testFlight ? 1 : 0), room)
        let needed = normal.shown.reduce(contextual.count) { $0 + $1.weight }
        let menu = !extra.isEmpty || !normal.left.isEmpty || needed > capacity
        let available = capacity - (menu ? 1 : 0)
        let feedback = testFlight && available > 0
        let inline = min(contextual.count, available - (feedback ? 1 : 0))
        let fit = fitting(order, room: available - inline, testFlight: testFlight)
        let moved = fit.left + (testFlight && !feedback ? [.feedback] : [])
        return Layout(shown: fit.shown, left: moved + extra, inline: Array(contextual.prefix(inline)),
                      inMore: Array(contextual.dropFirst(inline)), hasMenu: menu)
    }

    /// The buttons before and after the address in Classic Browser's row, which leaves the saved toolbar as it is.
    public static func classic(addressAtTop: Bool) -> (leading: Layout, trailing: Layout) {
        addressAtTop ? (Layout(shown: [.backForward, .bookmarks], left: []), Layout(shown: [.newTab, .tabs], left: []))
            : (Layout(shown: [.backForward], left: []), Layout(shown: [.tabs], left: []))
    }

    public static func stored(_ raw: String, room: Int = limit) -> [ToolbarButton] {
        fitting(raw, room: room).shown
    }
}

/// A section of the start page. The stored setting is the shown sections, top to bottom.
public enum StartSection: String, StoredOrder, Identifiable, Sendable {
    case favorites, recent, recentlyClosed, readingList, bookmarks

    public static let key = "xenon.start.sections"
    public static let standard = "favorites,recent,recentlyClosed"
    /// Whether the start page's ground carries its glow.
    public static let glowKey = "xenon.start.glow"
    public static let smallHeaderKey = "xenon.start.smallHeader"

    public var id: Self { self }
}

/// The address pill sits at the top or the bottom, chosen separately for the folded and the open display.
public enum AddressPosition {
    public static let foldedKey = "xenon.address.folded"
    public static let openKey = "xenon.address.open"
    public static let choices = ["Top", "Bottom"]
    public static let foldedDefault = choices[1]
    public static let openDefault = choices[1]
}

/// Where the button pill sits, and what the address field offers while it is typed in.
public enum ToolbarOptions {
    public static let rightKey = "xenon.pill.onRight"
    public static let bottomKey = "xenon.pill.bottom"
    public static let contextualKey = "xenon.toolbars.smartButtons"
    public static let besideKey = "xenon.address.beside"
    /// A site's fixed bars stay below the status band, chosen separately for the folded and the open display.
    public static let clearCameraKey = "xenon.toolbars.clearCamera"
    public static let clearCameraOpenKey = "xenon.toolbars.clearCamera.open"
    public static let clearCameraFoldedDefault = true
    public static let clearCameraOpenDefault = false
    /// On an iPad, the status bar gives its row to an address at the top.
    public static let hideStatusBarKey = "xenon.address.hideStatusBar"
    public static let tabsOpenKey = "xenon.tabs.opens"
    public static let tabsOpen = ["Tab Overview", "Tab List"]
    public static let tabLayoutKey = "xenon.tabs.layout"
    public static let tabLayouts = ["Stack", "Tiles"]
    public static func stacksTabs(_ layout: String) -> Bool { layout != tabLayouts[1] }
    public static let suggestionsKey = "xenon.search.suggestions"
    public static let pastSearchesKey = "xenon.address.pastSearches"
    public static let openTabsKey = "xenon.address.openTabs"
    public static let fillInKey = "xenon.address.fillIn"
    public static let showBangButtonKey = "xenon.address.showBangButton"
    public static let startPageKey = "xenon.address.startPage"
    public static let standardKeyboardKey = "xenon.address.standardKeyboard"
    public static let addressSignInKey = "xenon.address.allowSignIn"
}

extension ContextualButton {
    public func settingVisibility(_ show: Bool, hidden: String) -> String {
        let excluded = Self.named(hidden)
        return show ? Self.remove([self], from: excluded) : Self.insert(self, at: excluded.count, into: excluded)
    }
}

/// The optional stored value distinguishes an automatic toolbar from a deliberately empty one.
public struct ToolbarOrderStore: Sendable {
    public private(set) var stored: String?
    public private(set) var overflow: String
    public private(set) var feedbackIndex: Int?
    private let offeringProfiles: Bool
    private let testFlight: Bool

    public init(stored: String?, overflow: String, feedbackIndex: Int?, multipleProfiles: Bool, bottom: Bool, testFlight: Bool) {
        self.stored = stored
        self.overflow = overflow
        self.feedbackIndex = feedbackIndex
        self.offeringProfiles = multipleProfiles && !bottom
        self.testFlight = testFlight
    }

    public var standard: String { ToolbarButton.standard(offeringProfiles: offeringProfiles, overflow: overflow) }

    public mutating func resetToolbar() {
        if testFlight { feedbackIndex = nil }
        stored = nil
    }

    public var order: ToolbarButton.Order {
        get {
            ToolbarButton.Order(stored ?? standard, overflow: overflow, testFlight: testFlight, feedbackIndex: feedbackIndex)
        }
        set {
            if newValue.locked != nil {
                let previous = order
                feedbackIndex = newValue.feedbackIndex
                // Moving only the required shortcut must leave an automatic toolbar automatic.
                if previous.toolbarValue == newValue.toolbarValue && previous.more == newValue.more { return }
            }
            let updated = newValue.saving(over: ToolbarButton.Order(stored ?? standard, overflow: overflow))
            stored = updated.toolbarValue
            overflow = updated.moreValue
        }
    }
}
