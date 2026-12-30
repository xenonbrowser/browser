import FeedbackIntakeClient
import PencilKit
import SwiftUI
import XenonCore

/// An open screenshot with its drawing. The report owns it, because iOS rebuilds a full-screen cover when a Duo opens
/// or closes, and everything the cover itself holds starts over.
@MainActor @Observable final class OpenScreenshot: Identifiable {
    let attachment: PreparedFeedbackImage
    fileprivate var canvas: ScreenshotCanvas?
    fileprivate var unavailable = false
    fileprivate var controlsVisible = true
    fileprivate var drawing = false { didSet { canvas?.drawing = drawing } }
    fileprivate var undoable = false
    fileprivate var redoable = false

    init(_ attachment: PreparedFeedbackImage) { self.attachment = attachment }

    fileprivate func load(from store: XenonFeedbackStore) async {
        guard canvas == nil else { return }
        let data = await store.imageData(for: attachment)
        let image = await Task.detached(priority: .userInitiated) {
            data.flatMap { UIImage(data: $0)?.preparingForDisplay() }
        }.value
        guard !Task.isCancelled, canvas == nil else { return }
        guard let image else { return unavailable = true }
        let canvas = ScreenshotCanvas(image: image)
        canvas.onTap = { [weak self] in
            guard let self, !drawing else { return }
            controlsVisible.toggle()
        }
        canvas.onChange = { [weak self, weak canvas] in
            self?.undoable = canvas?.history.canUndo == true
            self?.redoable = canvas?.history.canRedo == true
        }
        self.canvas = canvas
    }
}

/// Shows an attached screenshot and draws on it with Apple's pens. It all stays in memory, so a private screenshot never
/// needs a file, and the report has the drawing before this closes.
struct ScreenshotMarkup: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    @Environment(\.horizontalSizeClass) private var horizontal
    let store: XenonFeedbackStore
    let screenshot: OpenScreenshot
    /// The tab the report was opened over, even when the report isn't about its page.
    let sourceTab: BrowserTab?
    @State private var saving: Task<Void, Never>?
    @State private var saveFailed = false

    var body: some View {
        // The cover can outlast its report for a moment, so it takes the picture away itself.
        if let sourceTab, browser.privacy.isLocked(sourceTab) {
            theme.canvas.ignoresSafeArea().onAppear { dismiss() }
        } else {
            markup
        }
    }

    private var markup: some View {
        NavigationStack {
            Group {
                if let canvas = screenshot.canvas {
                    CanvasHost(canvas: canvas).ignoresSafeArea()
                } else if screenshot.unavailable {
                    ContentUnavailableView("Screenshot Unavailable", systemImage: "photo")
                } else {
                    ProgressView("Loading screenshot")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { theme.canvas.ignoresSafeArea() }
            .overlay { if saving != nil { ProgressView("Saving markup") } }
            .accessibilityAction(.escape, leave)
            .navigationTitle("Screenshot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    BrowserControl(title: "Done", symbol: "checkmark", feedback: .silent, action: leave)
                        .foregroundStyle(theme.tint)
                }
                .sheetRail()
                if let canvas = screenshot.canvas, store.isEditable {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        // Where there is room, Apple's pens bring an Undo and Redo of their own.
                        if screenshot.drawing, horizontal == .compact {
                            BrowserControl(title: "Undo", symbol: "arrow.uturn.backward") { canvas.history.undo() }
                                .disabled(!screenshot.undoable)
                            BrowserControl(title: "Redo", symbol: "arrow.uturn.forward") { canvas.history.redo() }
                                .disabled(!screenshot.redoable)
                        }
                        BrowserControl(title: PageMenuItem.markup.title, symbol: PageMenuItem.markup.symbol) {
                            screenshot.drawing.toggle()
                        }
                        .foregroundStyle(screenshot.drawing ? theme.tint : theme.ink)
                        .accessibilityAddTraits(screenshot.drawing ? .isSelected : [])
                    }
                    .sheetRail()
                }
            }
            .toolbarVisibility(screenshot.controlsVisible ? .automatic : .hidden, for: .navigationBar)
            .disabled(saving != nil)
        }
        .foregroundStyle(theme.ink)
        .alert("Couldn’t save markup", isPresented: $saveFailed) {
            Button("Discard Markup", role: .destructive) { dismiss() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your original attachment is unchanged.")
        }
        .onDisappear { saving?.cancel() }
        .animation(motion, value: screenshot.drawing)
        .animation(motion, value: screenshot.controlsVisible)
        .task {
            await screenshot.load(from: store)
            if !Task.isCancelled, !store.draft.images.contains(screenshot.attachment) { dismiss() }
        }
    }

    private func leave() {
        guard saving == nil else { return }
        guard let marked = screenshot.canvas?.marked else { return dismiss() }
        saving = Task {
            defer { saving = nil }
            let data = await Task.detached(priority: .userInitiated, operation: marked).value
            guard !Task.isCancelled else { return }
            if await store.replaceImage(screenshot.attachment, with: data) {
                browser.haptics.play(.tap)
                dismiss()
            } else if !Task.isCancelled {
                saveFailed = true
            }
        }
    }
}

private struct CanvasHost: UIViewRepresentable {
    let canvas: ScreenshotCanvas
    func makeUIView(context: Context) -> Holder { Holder(canvas) }
    func updateUIView(_ holder: Holder, context: Context) {}

    /// A rebuilt cover makes its new view before the old one goes, so the canvas moves to the one that gets a window.
    final class Holder: UIView {
        private let canvas: ScreenshotCanvas

        init(_ canvas: ScreenshotCanvas) {
            self.canvas = canvas
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { addSubview(canvas) }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if canvas.superview === self { canvas.frame = bounds }
        }
    }
}

/// The picture lies under a clear canvas and follows its zoom. Strokes keep the coordinates of `page`, the picture's size
/// when it first filled the width, so they stay in place when the device turns or unfolds.
private final class ScreenshotCanvas: UIView, PKCanvasViewDelegate, PKToolPickerObserver {
    /// The report's text has an undo history of its own.
    let history = UndoManager()
    var onTap: (() -> Void)?
    var onChange: (() -> Void)?
    var drawing = false {
        didSet {
            canvas.isDrawingEnabled = drawing
            canvas.panGestureRecognizer.minimumNumberOfTouches = drawing ? 2 : 1
            tools.setVisible(drawing, forFirstResponder: canvas)
            _ = drawing ? canvas.becomeFirstResponder() : canvas.resignFirstResponder()
        }
    }

    /// The pens leave with the window.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, drawing { canvas.becomeFirstResponder() }
    }

    private let image: UIImage
    private let picture: UIImageView
    private let canvas = PKCanvasView()
    private let tools = PKToolPicker()
    private var page = CGSize.zero
    private var viewport = CGSize.zero

    override var undoManager: UndoManager? { history }

    init(image: UIImage) {
        self.image = image
        picture = UIImageView(image: image)
        super.init(frame: .zero)
        picture.isAccessibilityElement = true
        picture.accessibilityLabel = "Attached screenshot"
        // PencilKit turns black ink white in dark mode, but the picture keeps its own colors.
        canvas.overrideUserInterfaceStyle = .light
        tools.colorUserInterfaceStyle = .light
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.drawingPolicy = .anyInput
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.showsVerticalScrollIndicator = false
        canvas.showsHorizontalScrollIndicator = false
        canvas.delegate = self
        tools.addObserver(canvas)
        // The picker turns drawing on for a canvas that starts to observe it.
        canvas.isDrawingEnabled = false
        tools.addObserver(self)
        addSubview(picture)
        addSubview(canvas)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { nil }

    /// Draws the strokes into the picture at its full size, or nil when there are none.
    var marked: (@Sendable () -> Data)? {
        guard !canvas.drawing.strokes.isEmpty else { return nil }
        return { [image, page, strokes = canvas.drawing] in strokes.marked(on: image, page: page) }
    }

    @objc private func tapped() { onTap?() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !bounds.isEmpty, image.size.width > 0, image.size.height > 0 else { return }
        if page == .zero {
            page = CGSize(width: bounds.width, height: bounds.width * image.size.height / image.size.width)
        }
        if bounds.size != viewport {
            viewport = bounds.size
            canvas.frame = bounds
            let fit = min(bounds.width / page.width, bounds.height / page.height)
            canvas.minimumZoomScale = fit
            canvas.maximumZoomScale = max(fit, 1) * 5
            canvas.zoomScale = fit
        }
        place()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    /// Centers the picture. Every edge can still scroll out from under the buttons and the pens.
    private func place() {
        let size = CGSize(width: page.width * canvas.zoomScale, height: page.height * canvas.zoomScale)
        if canvas.contentSize != size { canvas.contentSize = size }
        let pens = tools.frameObscured(in: self)
        let below = pens.isNull ? safeAreaInsets.bottom : max(safeAreaInsets.bottom, bounds.maxY - pens.minY)
        let side = max(0, bounds.width - size.width) / 2, edge = max(0, bounds.height - size.height) / 2
        let insets = UIEdgeInsets(top: max(edge, drawing ? safeAreaInsets.top : 0), left: max(side, drawing ? safeAreaInsets.left : 0),
                                  bottom: max(edge, drawing ? below : 0), right: max(side, drawing ? safeAreaInsets.right : 0))
        if canvas.contentInset != insets { canvas.contentInset = insets }
        picture.frame = CGRect(origin: canvas.convert(.zero, to: self), size: size)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { place() }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { place() }
    func toolPickerFramesObscuredDidChange(_ toolPicker: PKToolPicker) { setNeedsLayout() }
    /// PencilKit registers the undo step after it reports the stroke.
    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }
}

extension PKDrawing {
    /// Draws the strokes, laid out over `page`, into the picture at its full size. PencilKit draws in one GPU texture,
    /// which can't hold a whole page and stops the app past 16,384 pixels, so a tall picture gets its strokes in bands.
    func marked(on image: UIImage, page: CGSize) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let scale = image.size.width / page.width, band: CGFloat = 4_096
        return UIGraphicsImageRenderer(size: image.size, format: format).pngData { _ in
            image.draw(at: .zero)
            UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                for top in stride(from: 0, to: image.size.height, by: band) {
                    let target = CGRect(x: 0, y: top, width: image.size.width, height: min(band, image.size.height - top))
                    let source = target.applying(CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
                    guard source.intersects(bounds) else { continue }
                    autoreleasepool { self.image(from: source, scale: scale * image.scale).draw(in: target) }
                }
            }
        }
    }
}
