import UIKit
import WebKit

/// PageHost and the scroll inset already reserve the status band. Exposing it again through
/// CSS env(safe-area-inset-top) makes edge-to-edge pages reflow whenever the status bar hides.
final class TabWebView: WKWebView {
    /// Colours from left to right.
    final class Floor: UIView {
        override class var layerClass: AnyClass { CAGradientLayer.self }
        var colours: [UIColor] = [] {
            didSet {
                guard colours != oldValue, let layer = layer as? CAGradientLayer else { return }
                (layer.startPoint, layer.endPoint) = (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
                // A gradient of one colour draws nothing.
                layer.colors = (colours.count == 1 ? colours + colours : colours).map(\.cgColor)
            }
        }
    }

    override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        insets.top = 0
        return insets
    }

    /// Continues the page's bottom edge below its end, where the controls stand. WebKit has one colour for
    /// both ends of a page, and the status band takes that. It scrolls, and is pictured, with the page.
    let floor = Floor()
    private var pageSize: NSKeyValueObservation?

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        floor.isUserInteractionEnabled = false
        scrollView.insertSubview(floor, at: 0)
        pageSize = scrollView.observe(\.contentSize) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.placeFloor() }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeFloor()
    }

    private func placeFloor() {
        let page = scrollView.contentSize
        let frame = CGRect(x: 0, y: page.height, width: max(page.width, bounds.width), height: bounds.height)
        if floor.frame != frame { floor.frame = frame }
    }
}
