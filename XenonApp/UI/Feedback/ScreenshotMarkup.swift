import FeedbackIntakeClient
import PencilKit
import SwiftUI
import XenonCore

/// Shows an attached screenshot and draws on it with Apple's pens. It all stays in memory, so a private screenshot never
/// needs a file, and the report has the drawing before this closes.
struct ScreenshotMarkup: View {
    @Environment(BrowserStore.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @Environment(\.browserTheme) private var theme
    @Environment(\.browserAnimation) private var motion
    let store: XenonFeedbackStore
    let attachment: PreparedFeedbackImage
    @State private var canvas: ScreenshotCanvas?
    @State private var unavailable = false
    @State private var controlsVisible = true
    @State private var drawing = false
    @State private var undoable = false
    @State private var redoable = false
    @State private var saving: Task<Void, Never>?
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            Group {
                if let canvas {
                    CanvasHost(canvas: canvas).ignoresSafeArea()
                } else if unavailable {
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
                if let canvas, store.isEditable {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if drawing {
                            BrowserControl(title: "Undo", symbol: "arrow.uturn.backward") { canvas.history.undo() }
                                .disabled(!undoable)
                            BrowserControl(title: "Redo", symbol: "arrow.uturn.forward") { canvas.history.redo() }
                                .disabled(!redoable)
                        }
                        BrowserControl(title: PageMenuItem.markup.title, symbol: PageMenuItem.markup.symbol) {
                            drawing.toggle()
                            canvas.drawing = drawing
                        }
                        .foregroundStyle(drawing ? theme.tint : theme.ink)
                        .accessibilityAddTraits(drawing ? .isSelected : [])
                    }
                    .sheetRail()
                }
            }
            .toolbarVisibility(controlsVisible ? .automatic : .hidden, for: .navigationBar)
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
        .animation(motion, value: drawing)
        .animation(motion, value: controlsVisible)
        .task {
            let data = await store.imageData(for: attachment)
            let image = await Task.detached(priority: .userInitiated) {
                data.flatMap { UIImage(data: $0)?.preparingForDisplay() }
            }.value
            guard !Task.isCancelled else { return }
            guard store.draft.images.contains(attachment) else { return dismiss() }
            guard let image else { return unavailable = true }
            let canvas = ScreenshotCanvas(image: image)
            canvas.onTap = { if !drawing { controlsVisible.toggle() } }
            canvas.onChange = { [weak canvas] in
                undoable = canvas?.history.canUndo == true
                redoable = canvas?.history.canRedo == true
            }
            self.canvas = canvas
        }
    }

    private func leave() {
        guard saving == nil else { return }
        guard let canvas, let marked = canvas.marked else { return dismiss() }
        saving = Task {
            defer { saving = nil }
            let data = await Task.detached(priority: .userInitiated, operation: marked).value
            guard !Task.isCancelled else { return }
            if await store.replaceImage(attachment, with: data) {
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
    func makeUIView(context: Context) -> ScreenshotCanvas { canvas }
    func updateUIView(_ canvas: ScreenshotCanvas, context: Context) {}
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
        canvas.isDrawingEnabled = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.showsVerticalScrollIndicator = false
        canvas.showsHorizontalScrollIndicator = false
        canvas.delegate = self
        tools.addObserver(canvas)
        tools.addObserver(self)
        addSubview(picture)
        addSubview(canvas)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { nil }

    /// Draws the strokes into the picture at its full size, or nil when there are none.
    var marked: (@Sendable () -> Data)? {
        guard !canvas.drawing.strokes.isEmpty else { return nil }
        return { [image, page, strokes = canvas.drawing] in
            let format = UIGraphicsImageRendererFormat()
            format.scale = image.scale
            return UIGraphicsImageRenderer(size: image.size, format: format).pngData { _ in
                image.draw(at: .zero)
                UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                    strokes.image(from: CGRect(origin: .zero, size: page), scale: image.size.width * image.scale / page.width)
                        .draw(in: CGRect(origin: .zero, size: image.size))
                }
            }
        }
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
