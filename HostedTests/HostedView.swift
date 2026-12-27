import SwiftUI
import UIKit
import WebKit
import XCTest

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
    var size = HostedSize.phone
    var style = UIUserInterfaceStyle.light
    var textSize = UIContentSizeCategory.large
    var usesLocalKeyboard = true

    var compact: Bool { min(size.width, size.height) < 600 }
}

/// Own only the windows mounted by this case. Unwind key windows and automation in reverse order.
@MainActor
final class HostedScene {
    private var cleanups: [() -> Void] = []
    private static let localKeyboards = NSHashTable<UIWindow>.weakObjects()

    func mount(_ view: some View, variant: HostedVariant, test: BrowserSessionTestCase) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }, "No foreground test scene")
        let restoreAutomation = try HostedAccessibility.publishAccessibility()
        let window = UIWindow(windowScene: scene)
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
        func visit(_ node: NSObject) {
            // This lookup is for native controls. Web content is checked through
            // the live document and can have thousands of accessible paragraphs.
            guard !(firstOnly && !found.isEmpty), !(node is WKWebView),
                  visited.insert(ObjectIdentifier(node)).inserted else { return }
            if let view = node as? UIView, view.isHidden || view.alpha == 0 { return }
            if matches(node) { found.append(node) }
            guard !node.accessibilityElementsHidden else { return }
            for case let child as NSObject in node.accessibilityElements ?? [] { visit(child) }
            for child in (node as? UIView)?.subviews ?? [] { visit(child) }
        }
        visit(root)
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

    func presentedController<T: UIViewController>(_ type: T.Type, in window: UIWindow) async throws -> T {
        var match: T?
        try await rendered("presentation of \(type)") {
            var current = window.rootViewController
            while let next = current?.presentedViewController { current = next }
            guard let controller = current as? T, controller.presentingViewController != nil,
                  controller.viewIfLoaded?.window != nil, !controller.isBeingPresented, !controller.isBeingDismissed
            else { return false }
            match = controller
            return true
        }
        return try XCTUnwrap(match)
    }

    /// Wait for a committed display transaction, even when the run loop never goes idle.
    func commitDisplay(of window: UIWindow) async throws {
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
        guard await XCTWaiter().fulfillment(of: [committed], timeout: 15) == .completed else {
            XCTFail(committed.description)
            throw CancellationError()
        }
    }

    func committedWindowImage(_ window: UIWindow) async throws -> CGImage {
        try await commitDisplay(of: window)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: false))
        }
        return try XCTUnwrap(image.cgImage)
    }

    func windowPixels(_ window: UIWindow, at points: [CGPoint]) async throws -> [(red: Int, green: Int, blue: Int)] {
        let image = try await committedWindowImage(window)
        return try points.map { point in
            let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1)))
            return try pixels { $0.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1)) }[0]
        }
    }

    func requireElementScrolling(_ name: String, in window: UIWindow) async throws -> NSObject {
        var root = window.rootViewController
        while let next = root?.presentedViewController { root = next }
        let view = try XCTUnwrap(root?.view)
        let bounds = window.convert(window.bounds, to: window.screen.coordinateSpace)
        var match: NSObject?
        try await rendered("scroll to \(name)") {
            if let element = self.accessible(name, in: view, matching: {
                !$0.accessibilityFrame.isEmpty && $0.accessibilityFrame.intersects(bounds)
            }) {
                match = element
                return true
            }
            let lists = self.elements(in: view) { $0 is UIScrollView }.compactMap { $0 as? UIScrollView }
            guard let list = lists.filter({ $0.contentSize.height > $0.bounds.height })
                .max(by: { $0.bounds.height < $1.bounds.height }), !list.isDragging, !list.isDecelerating else { return false }
            let bottom = list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
            guard list.contentOffset.y < bottom else { return true }
            let step = list.bounds.height - list.adjustedContentInset.top - list.adjustedContentInset.bottom
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: min(bottom, list.contentOffset.y + step * 0.8)), animated: false)
            list.layoutIfNeeded()
            return false
        }
        return try XCTUnwrap(match, "No \(name) in the scrolling content")
    }
}
