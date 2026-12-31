import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Xenon

enum HostedSize {
    static let phone = CGSize(width: 390, height: 844)
    static let phoneLandscape = CGSize(width: 844, height: 390)
    static let padPortrait = CGSize(width: 834, height: 1194)
    static let padLandscape = CGSize(width: 1194, height: 834)
    static let duoOuter = CGSize(width: 466, height: 678)
    static let duoInner = CGSize(width: 669, height: 951)
    static let duoInnerLandscape = CGSize(width: 951, height: 669)
}

struct HostedVariant {
    static let fastPadPortrait = HostedVariant(size: HostedSize.padPortrait, fastMotion: true)

    var size = HostedSize.phone
    var style = UIUserInterfaceStyle.light
    var textSize = UIContentSizeCategory.large
    var usesLocalKeyboard = true
    var fastMotion = false

    var compact: Bool { min(size.width, size.height) < 600 }
}

/// Own only the windows mounted by this case. Unwind key windows and automation in reverse order.
@MainActor
final class HostedScene {
    private var cleanups: [() -> Void] = []
    private static let localKeyboards = NSHashTable<UIWindow>.weakObjects()

    static var foreground: UIWindowScene? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
    }

    func mount(_ view: some View, variant: HostedVariant, test: BrowserSessionTestCase) throws -> UIWindow {
        let scene = try XCTUnwrap(Self.foreground, "No foreground test scene")
        let restoreAutomation = try HostedAccessibility.publishAccessibility()
        let window = UIWindow(windowScene: scene)
        // Match BrowserFixture.withPublishedView for end-state checks. Keep the app window,
        // SwiftUI transactions and tests that sample a transition on their normal clocks.
        if variant.fastMotion { window.layer.speed = 3 }
        window.frame = CGRect(origin: .zero, size: variant.size)
        window.overrideUserInterfaceStyle = variant.style
        window.traitOverrides.preferredContentSizeCategory = variant.textSize
        window.traitOverrides.horizontalSizeClass = variant.compact ? .compact : .regular
        window.traitOverrides.verticalSizeClass = variant.size.height < 600 ? .compact : .regular
        if variant.size != scene.coordinateSpace.bounds.size { Self.suppressVerticalBar(in: window) }
        if variant.usesLocalKeyboard {
            _ = Self.installLocalKeyboard
            Self.localKeyboards.add(window)
        }
        let restoreHinge = Self.silenceHinge()
        window.rootViewController = UIHostingController(rootView: view)
        let restoreKey = test.makingKey(window)
        cleanups.append {
            window.rootViewController?.dismiss(animated: false)
            restoreKey()
            Self.localKeyboards.remove(window)
            restoreHinge()
            restoreAutomation()
        }
        window.layoutIfNeeded()
        return window
    }

    func dismantleWindows() {
        while let cleanup = cleanups.popLast() { cleanup() }
    }

    // A cover's system rail must not shrink a synthetic phone or inner display.
    private static func suppressVerticalBar(in window: UIWindow) {
        guard let trait = NSClassFromString("_UITraitVerticalBarSuppressed") else { return }
        let overrides = window.value(forKey: "traitOverrides") as AnyObject
        let selector = NSSelectorFromString("setNSIntegerValue:forTrait:")
        guard let method = class_getInstanceMethod(object_getClass(overrides), selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, Int, AnyClass) -> Void
        unsafeBitCast(method_getImplementation(method), to: Setter.self)(overrides, selector, 1, trait)
    }

    // On Duo a late hinge reading can replace the synthetic layout. Restore the initializer at teardown.
    private static func silenceHinge() -> () -> Void {
        guard #available(iOS 27.1, *) else { return {} }
        let selector = NSSelectorFromString("initWithUpdateHandler:")
        guard let method = class_getInstanceMethod(UIHingeInteraction.self, selector) else { return {} }
        let original = method_getImplementation(method)
        typealias Initialize = @convention(c) (AnyObject, Selector, AnyObject) -> AnyObject
        let initialize = unsafeBitCast(original, to: Initialize.self)
        let ignore: @convention(block) (AnyObject, AnyObject) -> Void = { _, _ in }
        let replacement: @convention(block) (AnyObject, AnyObject) -> AnyObject = { object, _ in
            initialize(object, selector, ignore as AnyObject)
        }
        let implementation = imp_implementationWithBlock(replacement)
        method_setImplementation(method, implementation)
        return {
            method_setImplementation(method, original)
            imp_removeBlock(implementation)
        }
    }

    nonisolated(unsafe) private static var inputKey: UInt8 = 0

    // Keep normal responder behavior without contacting the remote keyboard service. Forward
    // custom input views and every field outside an opted-in window to UIKit unchanged.
    private static let installLocalKeyboard: Void = {
        let selector = #selector(getter: UIResponder.inputView)
        typealias Getter = @convention(c) (AnyObject, Selector) -> UIView?
        for type in [UITextField.self, UITextView.self] as [AnyClass] {
            guard let method = class_getInstanceMethod(type, selector) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: Getter.self)
            let getter: @convention(block) (UIView) -> UIView? = { input in
                if let explicit = original(input, selector) { return explicit }
                guard let window = input.window, localKeyboards.contains(window) else { return nil }
                if let local = objc_getAssociatedObject(input, &inputKey) as? UIView { return local }
                let local = UIView(frame: .zero)
                objc_setAssociatedObject(input, &inputKey, local, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                return local
            }
            let implementation = imp_implementationWithBlock(getter)
            if !class_addMethod(type, selector, implementation, method_getTypeEncoding(method)) {
                method_setImplementation(method, implementation)
            }
        }
    }()
}

@MainActor
enum HostedAccessibility {
    /// SwiftUI builds its accessibility tree only while an assistive technology or automation runs.
    /// The simulator keeps the setting, so call the result to put it back.
    static func publishAccessibility() throws -> () -> Void {
        let library = try XCTUnwrap(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let enabled = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSAutomationEnabled")), to: (@convention(c) () -> Int32).self)
        let enable = unsafeBitCast(try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled")),
                                   to: (@convention(c) (Int32) -> Void).self)
        let before = enabled()
        enable(1)
        return {
            enable(before)
            dlclose(library)
        }
    }

    /// Use one traversal for label, identifier and descendant queries. UIKit can expose
    /// a subview in both collections, which must not make one button count twice.
    static func elements(in root: NSObject, firstOnly: Bool = false, matching matches: (NSObject) -> Bool) -> [NSObject] {
        var visited = Set<ObjectIdentifier>()
        var found: [NSObject] = []
        func visit(_ node: NSObject) -> Bool {
            // This lookup is for native controls. Web content is checked through
            // the live document and can have thousands of accessible paragraphs.
            guard !(node is WKWebView), visited.insert(ObjectIdentifier(node)).inserted else { return false }
            if let view = node as? UIView, view.isHidden || view.alpha == 0 { return false }
            if matches(node) {
                found.append(node)
                if firstOnly { return true }
            }
            guard !node.accessibilityElementsHidden else { return false }
            for case let child as NSObject in node.accessibilityElements ?? [] {
                if visit(child) { return true }
            }
            for child in (node as? UIView)?.subviews ?? [] {
                if visit(child) { return true }
            }
            return false
        }
        _ = visit(root)
        return found
    }

    static func element(_ name: String, in root: NSObject, prefix: Bool = false,
                        matching: (NSObject) -> Bool = { _ in true }) -> NSObject? {
        elements(in: root, firstOnly: true) { element in
            if prefix { return element.accessibilityLabel?.hasPrefix(name) == true && matching(element) }
            if element.accessibilityLabel == name { return matching(element) }
            // SwiftUI's accessibility objects can implement the UIKit getter without
            // declaring conformance to UIAccessibilityIdentification.
            let getter = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
            return element.responds(to: getter) && element.value(forKey: "accessibilityIdentifier") as? String == name && matching(element)
        }.first
    }

    /// UIKit can fold the selected value into a menu button's label and omit its identifier.
    static func picker(_ title: String, in root: NSObject, matching: (NSObject) -> Bool) -> NSObject? {
        element(title + ", ", in: root, prefix: true) {
            ($0 as? UIControl)?.showsMenuAsPrimaryAction == true && matching($0)
        }
    }

    static func menuActions(in menu: UIMenu) -> [UIAction] {
        menu.children.flatMap { item -> [UIAction] in
            if let submenu = item as? UIMenu { return menuActions(in: submenu) }
            return (item as? UIAction).map { [$0] } ?? []
        }
    }

    static func activate(_ element: NSObject) -> Bool {
        guard !element.accessibilityTraits.contains(.notEnabled) else { return false }
        if let item = element as? UIBarButtonItem {
            guard item.isEnabled else { return false }
            if let primary = item.primaryAction { return activate(primary) }
            guard let action = item.action else { return false }
            return UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
        }
        if let action = element as? UIAction {
            guard !action.attributes.contains(.disabled) else { return false }
            let control = UIControl()
            control.addAction(action, for: .primaryActionTriggered)
            control.sendActions(for: .primaryActionTriggered)
            return true
        }
        if let control = element as? UIControl {
            guard control.isEnabled else { return false }
            if control.showsMenuAsPrimaryAction { control.performPrimaryAction() }
            else {
                control.sendActions(for: control.allControlEvents.contains(.primaryActionTriggered)
                    ? .primaryActionTriggered : .touchUpInside)
            }
            return true
        }
        return element.accessibilityActivate()
    }

    /// An alert action may present another controller, so dispatch it only after dismissal.
    static func tap(_ title: String, in alert: UIAlertController) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.title == title && $0.isEnabled }, title)
        let getter = NSSelectorFromString("handler")
        let method = try XCTUnwrap(class_getInstanceMethod(type(of: action), getter), "UIAlertAction.handler")
        typealias Getter = @convention(c) (UIAlertAction, Selector) -> AnyObject?
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = unsafeBitCast(method_getImplementation(method), to: Getter.self)(action, getter)
        alert.dismiss(animated: false) {
            if let handler { unsafeBitCast(handler, to: Handler.self)(action) }
        }
    }
}

/// Tells when a value read on each display refresh has stopped changing. A stalled main thread draws nothing, so
/// one gap between reads counts for 25 ms at most. Time alone never makes a control that is still moving look at rest.
struct Stillness<Value: Equatable> {
    private(set) var value: Value?
    private var quiet = Duration.zero
    private var read = ContinuousClock.now

    mutating func settles(at next: Value, now: ContinuousClock.Instant = .now) -> Bool {
        quiet = next == value ? quiet + min(read.duration(to: now), .milliseconds(25)) : .zero
        value = next
        read = now
        return quiet >= .milliseconds(150)
    }
}

extension BrowserSessionTestCase {
    /// The scroll view around `body`, at rest. Text can have its frame before the scroll view has a size.
    func reader(for body: NSObject, in window: UIWindow, file: StaticString = #filePath, line: UInt = #line) async throws -> UIScrollView {
        var match: UIScrollView?
        var stillness = Stillness<CGRect>()
        try await rendered("scroll view around \(body.accessibilityLabel ?? "the element")", file: file, line: line) {
            match = self.elements(in: window) { $0 is UIScrollView }.compactMap { $0 as? UIScrollView }
                .first { scroll in !self.elements(in: scroll, firstOnly: true) { $0 === body }.isEmpty }
            guard let match, !match.bounds.isEmpty else { return false }
            return stillness.settles(at: match.convert(match.bounds, to: window.screen.coordinateSpace))
        }
        return try XCTUnwrap(match, file: file, line: line)
    }

    /// Self-sizing rows and sliding controls can move after their first layout.
    @discardableResult
    func settledElement(_ name: String, in view: NSObject, matching matches: @escaping (NSObject) -> Bool = { _ in true },
                        file: StaticString = #filePath, line: UInt = #line) async throws -> NSObject {
        var stillness = Stillness<CGRect>()
        return try await control(name, in: view, matching: { element in
            guard matches(element) else { return false }
            let frame = element.accessibilityFrame
            return !frame.isEmpty && stillness.settles(at: frame)
        }, file: file, line: line)
    }
}

/// Reuse the session fixture's accessibility traversal, display waits and key-window restoration.
@MainActor
class HostedView: BrowserSessionTestCase {
    let hostedScene = HostedScene()

    @discardableResult
    func hostWindow(_ view: some View, variant: HostedVariant = .init()) throws -> UIWindow {
        addTeardownBlock { @MainActor [hostedScene] in hostedScene.dismantleWindows() }
        return try hostedScene.mount(view, variant: variant, test: self)
    }

    func awaitCondition(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                        _ ready: @escaping @MainActor () -> Bool) async throws {
        try await rendered(description, file: file, line: line, ready)
    }

    @discardableResult
    func awaitElement(_ name: String, in window: UIWindow, file: StaticString = #filePath,
                      line: UInt = #line) async throws -> NSObject {
        try await control(name, in: window, matching: { !$0.accessibilityFrame.isEmpty }, file: file, line: line)
    }

    func awaitNoElement(_ name: String, in window: UIWindow, file: StaticString = #filePath,
                        line: UInt = #line) async throws {
        try await rendered("removal of \(name)", file: file, line: line) { self.accessible(name, in: window) == nil }
    }

    private func frontController(in window: UIWindow) -> UIViewController? {
        var current = window.rootViewController
        while let next = current?.presentedViewController { current = next }
        return current
    }

    /// A sheet shows its controls while it is still arriving, and can lose what one of them does before it rests.
    fileprivate func canAct(on element: NSObject, in window: UIWindow) -> Bool {
        !element.accessibilityTraits.contains(.notEnabled) && (element as? UIControl)?.isEnabled != false &&
            frontController(in: window)?.isBeingPresented != true
    }

    func presentedController<T: UIViewController>(_ type: T.Type, in window: UIWindow) async throws -> T {
        var match: T?
        try await rendered("presentation of \(type)") {
            guard let controller = self.frontController(in: window) as? T, controller.presentingViewController != nil,
                  controller.viewIfLoaded?.window != nil, !controller.isBeingPresented, !controller.isBeingDismissed
            else { return false }
            match = controller
            return true
        }
        return try XCTUnwrap(match)
    }

    func dismissShareSheet(in window: UIWindow) async throws {
        let sheet = try await presentedController(UIActivityViewController.self, in: window)
        sheet.dismiss(animated: false)
        try await awaitCondition("Share sheet dismissed") { sheet.presentingViewController == nil }
    }

    func answer(_ choice: String, in window: UIWindow, inspect: ((UIAlertController) -> Void)? = nil) async throws {
        let alert = try await presentedController(UIAlertController.self, in: window)
        inspect?(alert)
        try HostedAccessibility.tap(choice, in: alert)
        try await awaitCondition("Dismissed \(choice)") { alert.viewIfLoaded?.window == nil }
    }

    /// Wait for a committed display transaction, even when the run loop never goes idle.
    func commitDisplay(of window: UIWindow, timeout: TimeInterval = 15) async throws {
        let link = UIUpdateLink(windowScene: try XCTUnwrap(window.windowScene))
        let committed = XCTestExpectation(description: "Window committed a display update")
        link.addAction(to: .afterCATransactionCommit) { link, _ in
            link.isEnabled = false
            committed.fulfill()
        }
        link.requiresContinuousUpdates = true
        link.isEnabled = true
        defer { link.isEnabled = false }
        window.layoutIfNeeded()
        guard await XCTWaiter().fulfillment(of: [committed], timeout: timeout) == .completed else {
            XCTFail(committed.description)
            throw CancellationError()
        }
    }

    func windowImage(_ window: UIWindow, in region: CGRect? = nil) throws -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(bounds: region ?? window.bounds, format: format).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: false))
        }
        return try XCTUnwrap(image.cgImage)
    }

    /// Accessibility can publish a selection before the content behind the sheet redraws.
    /// Check successive commits under one deadline and return the frame that matched.
    func windowPixels(_ window: UIWindow, at points: [CGPoint],
                      matching matches: ([(red: Int, green: Int, blue: Int)]) -> Bool = { _ in true },
                      file: StaticString = #filePath, line: UInt = #line) async throws -> [(red: Int, green: Int, blue: Int)] {
        XCTAssertEqual(window.layer.speed, 1, "Use a normal-speed window for pixel checks", file: file, line: line)
        let deadline = CACurrentMediaTime() + 15
        while true {
            try await commitDisplay(of: window, timeout: max(0, deadline - CACurrentMediaTime()))
            let colors = try autoreleasepool {
                let image = try windowImage(window)
                return try points.map { point in
                    let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1)))
                    return try pixels { $0.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }[0]
                }
            }
            if matches(colors) { return colors }
            guard CACurrentMediaTime() < deadline else {
                XCTFail("Window pixels did not match. Last sample \(colors)", file: file, line: line)
                throw CancellationError()
            }
        }
    }

    /// Underlying sheets can still publish identically named accessibility elements.
    func frontView(in window: UIWindow) throws -> UIView {
        try XCTUnwrap(frontController(in: window)?.view)
    }

    /// Pass `atRest` before tapping a row. A lazy list can drop a row it has just shown, and only another
    /// scroll brings that row back, so finding and settling it is one wait.
    func requireElementScrolling(_ name: String, in window: UIWindow, atRest: Bool = false,
                                 matching matches: @escaping (NSObject) -> Bool = { _ in true },
                                 file: StaticString = #filePath, line: UInt = #line) async throws -> NSObject {
        let bounds = window.convert(window.bounds, to: window.screen.coordinateSpace)
        var match: NSObject?
        var stillness = Stillness<CGRect>()
        func visible(_ element: NSObject) -> Bool {
            let frame = element.accessibilityFrame
            return !frame.isEmpty && frame.intersects(bounds) && matches(element)
        }
        try await rendered("scroll to \(name)", file: file, line: line) {
            guard let view = self.frontController(in: window)?.view else { return false }
            match = self.accessible(name, in: view, matching: visible)
                ?? HostedAccessibility.picker(name, in: view, matching: visible)
            if let match { return !atRest || stillness.settles(at: match.accessibilityFrame) }
            let lists = self.elements(in: view) { $0 is UIScrollView }.compactMap { $0 as? UIScrollView }
            guard let list = lists.filter({ $0.contentSize.height > $0.bounds.height })
                .max(by: { $0.bounds.height < $1.bounds.height }), !list.isDragging, !list.isDecelerating else { return false }
            let bottom = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            // A lazy grid can publish its final row after the offset reaches
            // the bottom. Keep waiting for the requested element under the
            // existing display deadline, as we do for an unsettled frame.
            guard list.contentOffset.y < bottom else { return false }
            let step = list.bounds.height - list.adjustedContentInset.top - list.adjustedContentInset.bottom
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: min(bottom, list.contentOffset.y + step * 0.8)), animated: false)
            list.layoutIfNeeded()
            return false
        }
        return try XCTUnwrap(match, "No \(name) in the scrolling content", file: file, line: line)
    }
}

// Shared by Settings and the editors and lessons that present the same controls.
extension HostedView {
    @discardableResult
    func press(_ name: String, in window: UIWindow, file: StaticString = #filePath, line: UInt = #line) async throws -> NSObject {
        let button = try await control(name, in: window, matching: {
            !$0.accessibilityFrame.isEmpty && self.canAct(on: $0, in: window)
        }, file: file, line: line)
        XCTAssertTrue(HostedAccessibility.activate(button), "Cannot activate \(name)", file: file, line: line)
        return button
    }

    func contextActions(for row: NSObject, in window: UIWindow) async throws -> [UIAction] {
        var presentation: (UIContextMenuInteraction, UIMenu)?
        try await gesture(in: window, from: row.accessibilityActivationPoint, whilePressed: {
            try await self.awaitCondition("Context menu for \(row.accessibilityLabel ?? "row")") {
                presentation = self.visibleMenu(in: window)
                return presentation != nil
            }
        })
        let (interaction, menu) = try XCTUnwrap(presentation)
        interaction.dismissMenu()
        try await awaitCondition("Context menu closed") { self.visibleMenu(in: window) == nil }
        return HostedAccessibility.menuActions(in: menu)
    }

    func pick(_ choice: String, from title: String, in window: UIWindow) async throws {
        try choose(choice, from: await menu(title, in: window))
        try await value(title, equals: choice, in: window)
    }

    func value(_ title: String, equals expected: String, in window: UIWindow,
               file: StaticString = #filePath, line: UInt = #line) async throws {
        try await rendered("\(title) set to \(expected)", file: file, line: line) {
            if self.accessible(title, in: window, matching: { $0.accessibilityValue == expected }) != nil {
                return true
            }
            return HostedAccessibility.picker(title, in: window) {
                $0.accessibilityLabel == "\(title), \(expected)" && $0.accessibilityValue == expected
            } != nil
        }
    }

    @discardableResult
    func toggle(_ title: String, isOn: Bool, in window: UIWindow, acting: Bool = false,
                file: StaticString = #filePath, line: UInt = #line) async throws -> NSObject {
        try await control(title, in: window, matching: {
            if acting && !self.canAct(on: $0, in: window) { return false }
            if let toggle = $0 as? UISwitch { return toggle.isOn == isOn }
            return $0.accessibilityValue == (isOn ? "1" : "0")
        }, file: file, line: line)
    }

    /// A switch that `asksFirst` keeps its value until the question is answered.
    func flip(_ title: String, from initial: Bool, in window: UIWindow, asksFirst: Bool = false) async throws {
        let element = try await toggle(title, isOn: initial, in: window, acting: true)
        if let toggle = element as? UISwitch {
            XCTAssertTrue(toggle.isEnabled)
            toggle.setOn(!initial, animated: false)
            toggle.sendActions(for: .valueChanged)
        } else {
            XCTAssertTrue(HostedAccessibility.activate(element), title)
        }
        if !asksFirst { try await toggle(title, isOn: !initial, in: window) }
    }

    func edit(_ tab: BrowserTab, in window: UIWindow) async throws -> UITextView {
        let label = tab.isPrivate ? "Address, Private Browsing" : "Address"
        try await awaitElement(label, in: window)
        let field = try XCTUnwrap(elements(in: window) { $0 is UITextView }.compactMap { $0 as? UITextView }
            .min { $0.accessibilityFrame.minX < $1.accessibilityFrame.minX })
        XCTAssertTrue(field.becomeFirstResponder())
        try await awaitCondition("Editing the selected page's address") {
            tab.editingAddress && field.isFirstResponder && field.text == tab.editableAddress &&
                field.selectedRange == NSRange(location: 0, length: tab.editableAddress.utf16.count)
        }
        return field
    }

    func complete(_ field: UITextView, in window: UIWindow) async throws {
        // Deliver individual edits. Inserting the whole prefix after Clear can
        // coalesce the change with the preceding replacement in SwiftUI.
        for character in "wikip" {
            field.insertText(String(character))
            try await commitDisplay(of: window)
        }
        do {
            try await awaitCondition("Only the completed ending is selected") {
                field.text == "wikipedia.org" && field.selectedRange == NSRange(location: 5, length: 8)
            }
        } catch {
            // A lost letter, a missing completion and a wrong selection all end here.
            XCTFail("The address field held \(field.text ?? "nothing") with \(field.selectedRange) selected, "
                + (field.isFirstResponder ? "still editing" : "no longer editing"))
            throw error
        }
    }

    /// A page being pushed shows its field before UIKit lets the field take the keyboard.
    func field(in window: UIWindow, matching matches: @escaping (UITextField) -> Bool) async throws -> UITextField {
        var field: UITextField?
        try await awaitCondition("Visible text field") {
            field = self.elements(in: window, firstOnly: true) {
                guard let input = $0 as? UITextField else { return false }
                return input.window === window && !input.bounds.isEmpty && input.canBecomeFirstResponder && matches(input)
            }.first as? UITextField
            return field != nil
        }
        return try XCTUnwrap(field)
    }

    func searchSettings(_ query: String, in window: UIWindow) async throws {
        try await press("Search Settings", in: window)
        let input = try await field(in: window) { $0.isFirstResponder }
        input.insertText(query)
    }

    func back(from title: String, in window: UIWindow) async throws {
        var bar: UINavigationBar?
        try await awaitCondition("Back from \(title)") {
            bar = self.elements(in: window) { $0 is UINavigationBar }.compactMap { $0 as? UINavigationBar }
                .last { $0.topItem?.title == title && $0.backItem != nil && !$0.bounds.isEmpty }
            return bar != nil
        }
        let navigation = try XCTUnwrap(bar?.delegate as? UINavigationController)
        XCTAssertNotNil(navigation.popViewController(animated: true))
        try await awaitCondition("Left \(title)") { navigation.transitionCoordinator == nil && bar?.topItem?.title != title }
    }

    @discardableResult
    func openSettingsRow(_ name: String, in window: UIWindow, file: StaticString = #filePath, line: UInt = #line) async throws -> CGRect {
        try await awaitElement("Browser Theme", in: window)
        try await awaitCondition("Settings presented") {
            guard let sheet = window.rootViewController?.presentedViewController else { return false }
            return sheet.viewIfLoaded?.window === window && !sheet.isBeingPresented
        }
        let row = try await requireElementScrolling(name, in: window, atRest: true,
                                                    matching: { $0.accessibilityTraits.contains(.button) }, file: file, line: line)
        let frame = row.accessibilityFrame
        XCTAssertTrue(HostedAccessibility.activate(row), name, file: file, line: line)
        return frame
    }

    func closeSettings(in window: UIWindow, searched: Bool = false) async throws {
        if searched {
            try await press("Close search", in: window)
            try await awaitElement("Search Settings", in: window)
        }
        try await press("Done", in: window)
        try await awaitCondition("Settings dismissed") { window.rootViewController?.presentedViewController == nil }
    }

    func isHittable(_ element: NSObject, in window: UIWindow) -> Bool {
        let frame = element.accessibilityFrame
        let point = window.convert(CGPoint(x: frame.midX, y: frame.midY), from: window.screen.coordinateSpace)
        guard window.bounds.contains(point), let hit = window.hitTest(point, with: nil), hit !== window else { return false }
        if let view = element as? UIView { return hit.isDescendant(of: view) }
        // SwiftUI publishes virtual elements. The view that received the hit must
        // host the requested element, even when an overlay also covers its frame.
        return !elements(in: hit, firstOnly: true) { $0 === element }.isEmpty
    }
}

extension HostedView {
    // Convert CSS document coordinates through the actual scroll view, including its top inset.
    // Re-read DOM geometry until the site's bar has followed the browser's final layout.
    func frame(_ name: String, in view: WKWebView, matching ready: @escaping (CGRect) -> Bool = { _ in true },
               file: StaticString = #filePath, line: UInt = #line) async throws -> CGRect {
        let screen = try XCTUnwrap(view.window).screen.coordinateSpace
        let script = """
            const button = [...document.querySelectorAll('button')].find(b => b.textContent === name);
            const r = button.getBoundingClientRect();
            return [r.x + scrollX, r.y + scrollY, r.width, r.height, innerWidth];
            """
        var pending = false
        var result: Result<CGRect, Error>?
        try await awaitCondition("Site button \(name) in position", file: file, line: line) {
            if result != nil { return true }
            if !pending {
                pending = true
                view.callAsyncJavaScript(script, arguments: ["name": name], in: nil, in: .page) { reply in
                    pending = false
                    if case let .failure(error) = reply { result = .failure(error); return }
                    guard case let .success(value) = reply, let r = value as? [Double], r.count == 5 else { return }
                    // The scale a page reports can stay wrong after its window changes. The scroll view has the one on screen.
                    let zoom = view.scrollView.zoomScale
                    // A busy page process keeps a fixed bar where the previous window size put it, then reports the new
                    // size here before the scroll view shows it. Read again until both match the view on screen.
                    guard abs(r[4] * zoom - view.bounds.width) < 1,
                          view.scrollView.contentSize.width > view.bounds.width - 1 else { return }
                    let rect = CGRect(x: r[0] * zoom, y: r[1] * zoom, width: r[2] * zoom, height: r[3] * zoom)
                    let frame = view.scrollView.convert(rect, to: screen)
                    if !frame.isEmpty && ready(frame) { result = .success(frame) }
                }
            }
            return false
        }
        return try XCTUnwrap(result).get()
    }

    func tapSiteButtons(in view: WKWebView, names: [String] = ["Shop", "Deals", "Account"],
                        inspect: ((String, CGRect) -> Void)? = nil) async throws {
        let window = try XCTUnwrap(view.window)
        for name in names {
            let button = try await frame(name, in: view)
            inspect?(name, button)
            let point = CGPoint(x: button.midX, y: button.midY)
            let hit = try XCTUnwrap(window.hitTest(window.convert(point, from: window.screen.coordinateSpace), with: nil))
            XCTAssertTrue(hit.isDescendant(of: view), "\(name) is covered")
            try await gesture(in: window, from: point)
            let tapped = try await underHostCeiling("Tap on \(name)") {
                try await view.callAsyncJavaScript("""
                    const output = document.getElementById('chose'), end = performance.now() + 5000;
                    while (output.textContent !== 'Chose ' + name && performance.now() < end)
                        await new Promise(requestAnimationFrame);
                    return output.textContent;
                    """, arguments: ["name": name], contentWorld: .page) as? String ?? ""
            }
            XCTAssertEqual(tapped, "Chose " + name)
        }
    }

    /// SwiftUI's side taps, holds and drags need a full contact stream. Use the simulator's
    /// UIKit event queue for this key window only, as in WebKit's iOS test runner.
    /// Returns once UIKit has delivered the release. On a busy Mac the queue still holds the last touches
    /// after they are sent, and a swipe action chosen before they arrive makes UIKit raise an exception.
    /// A tap is a queued contact, so a busy main thread cannot stretch it into a hold. From 325 ms a list lifts the row
    /// to reorder it, and SwiftUI's own tap gives up before a second.
    func gesture(in window: UIWindow, from start: CGPoint, to end: CGPoint? = nil,
                 holdingUntil name: String? = nil, queuedContact: (duration: Int, liftDelay: Int)? = nil,
                 whilePressed: (() async throws -> Void)? = nil) async throws {
        let application = UIApplication.shared
        let contextSelector = NSSelectorFromString("_contextId")
        let enqueueSelector = NSSelectorFromString("_enqueueHIDEvent:")
        let contextMethod = try XCTUnwrap(class_getInstanceMethod(type(of: window), contextSelector), "_contextId")
        let enqueueMethod = try XCTUnwrap(class_getInstanceMethod(type(of: application), enqueueSelector), "_enqueueHIDEvent:")
        typealias Context = @convention(c) (UIWindow, Selector) -> UInt32
        typealias Enqueue = @convention(c) (UIApplication, Selector, CFTypeRef) -> Void
        let context = unsafeBitCast(method_getImplementation(contextMethod), to: Context.self)(window, contextSelector)
        let enqueue = unsafeBitCast(method_getImplementation(enqueueMethod), to: Enqueue.self)
        // The simulator drops a touch outside its screen, such as one low in a portrait window on an iPad left in landscape.
        guard context != 0, window.isKeyWindow, window.screen.bounds.contains(start),
              window.bounds.contains(window.convert(start, from: window.screen.coordinateSpace))
        else {
            XCTFail("Gesture needs a point in the hosted key window and on the screen. Got \(start) for \(window.frame) on \(window.screen.bounds)")
            throw CancellationError()
        }

        func symbol(_ name: String) throws -> UnsafeMutableRawPointer {
            try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), name), name)
        }
        typealias Hand = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32,
                                          Double, Double, Double, Double, Double, Bool, Bool, UInt32) -> Unmanaged<CFTypeRef>?
        typealias Finger = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, Double, Double, Double,
                                            Double, Double, Bool, Bool, UInt32) -> Unmanaged<CFTypeRef>?
        typealias Append = @convention(c) (CFTypeRef, CFTypeRef, UInt32) -> Void
        typealias Field = @convention(c) (CFTypeRef, UInt32, Int) -> Void
        typealias Target = @convention(c) (CFTypeRef, UInt32, UInt8, UInt8, CFString?, Double, Float) -> Void
        let hand = unsafeBitCast(try symbol("IOHIDEventCreateDigitizerEvent"), to: Hand.self)
        let finger = unsafeBitCast(try symbol("IOHIDEventCreateDigitizerFingerEvent"), to: Finger.self)
        let append = unsafeBitCast(try symbol("IOHIDEventAppendEvent"), to: Append.self)
        let set = unsafeBitCast(try symbol("IOHIDEventSetIntegerValue"), to: Field.self)
        let target = unsafeBitCast(try symbol("BKSHIDEventSetDigitizerInfo"), to: Target.self)
        func send(_ phase: UITouch.Phase, at point: CGPoint, time: UInt64 = mach_absolute_time()) {
            let down = phase != .ended
            let handType: UInt32 = 3, displayIntegrated: UInt32 = (11 << 16) + 25
            let rangeAndTouch: UInt32 = 3, position: UInt32 = 4
            let mask = phase == .moved ? position : rangeAndTouch
            guard let event = hand(nil, time, handType, 0, 0, mask, 0, 0, 0, 0, 0, 0, false, down, 0)?.takeRetainedValue(),
                  let digit = finger(nil, time, 1, 2, mask, point.x, point.y, 0, 0, 0, down, down, 0)?.takeRetainedValue()
            else { return XCTFail("Could not create a digitizer sample") }
            set(event, displayIntegrated, 1)
            set(digit, displayIntegrated, 1)
            append(event, digit, 0)
            target(event, context, 0, 0, nil, 0, 0)
            enqueue(application, enqueueSelector, event)
        }
        let contact = ContactObserver()
        window.addGestureRecognizer(contact)
        defer { window.removeGestureRecognizer(contact) }
        let isTap = end == nil && name == nil && whilePressed == nil
        if let (duration, liftDelay) = queuedContact ?? (isTap ? (50, 0) : nil) {
            // Both samples are already waiting for UIKit. Backdate them in milliseconds
            // from one instant so host load can't stretch a tap into a hold.
            var scale = mach_timebase_info_data_t()
            mach_timebase_info(&scale)
            let now = mach_absolute_time()
            func ago(_ milliseconds: Int) -> UInt64 {
                now - UInt64(milliseconds) * 1_000_000 * UInt64(scale.denom) / UInt64(scale.numer)
            }
            send(.began, at: start, time: ago(duration + liftDelay))
            send(.ended, at: start, time: ago(liftDelay))
            try await awaitCondition("Delivery of the queued contact") { contact.ended }
            return
        }
        var current = start
        var pressed = true
        func release() {
            guard pressed else { return }
            pressed = false
            send(.ended, at: current)
        }
        send(.began, at: start)
        defer { release() }
        try await whilePressed?()
        if let name { try await awaitElement(name, in: window) }
        if let end {
            for index in 1...12 {
                try await commitDisplay(of: window)
                current = CGPoint(x: start.x + (end.x - start.x) * CGFloat(index) / 12,
                                  y: start.y + (end.y - start.y) * CGFloat(index) / 12)
                send(.moved, at: current)
            }
        } else {
            try await commitDisplay(of: window)
        }
        release()
        try await awaitCondition("Delivery of the gesture's release") { contact.ended }
    }
}

/// Sees every touch in its window without recognizing, delaying or cancelling any.
private final class ContactObserver: UIGestureRecognizer {
    private(set) var ended = false

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { ended = true }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { ended = true }
}
