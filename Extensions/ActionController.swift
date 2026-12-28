import UIKit
import UniformTypeIdentifiers

class ActionController: UIViewController {
    /// Each extension's Info.plist names the one thing it does with a link.
    var action: BrowserEntry.Action? {
        (Bundle.main.infoDictionary?["XenonAction"] as? String).flatMap(BrowserEntry.Action.init)
    }
    /// Where a receipt waits for Xenon.
    var incoming: @Sendable () throws -> URL { BrowserEntry.directory }
    private var started = false
    private var pending: URL?
    private var dismissed = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.alpha = 0
        begin()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        begin()
        openIfReady()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        dismissed = true
        if let file = pending {
            pending = nil
            Self.discard(file)
        }
    }

    private static func discard(_ file: URL) {
        Task.detached { try? FileManager.default.removeItem(at: file) }
    }

    private func begin() {
        guard !started, let context = extensionContext else { return }
        started = true
        let attachments = context.inputItems.compactMap { $0 as? NSExtensionItem }.flatMap { $0.attachments ?? [] }
        let links = attachments.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
                && !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard let action, let provider = links.first ?? attachments.first, links.count <= 1 else {
            context.cancelRequest(withError: URLError(.badURL))
            return
        }
        if links.isEmpty {
            // Messages offers only `public.plain-text`, which String's own loader refuses.
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) { [weak self] item, _ in
                let text = item as? String ?? (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
                let url = text.flatMap(BrowserEntry.web(in:))
                Task { @MainActor in await self?.receive(url, action: action) }
            }
        } else {
            _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                Task { @MainActor in await self?.receive(url, action: action) }
            }
        }
    }

    private func receive(_ url: URL?, action: BrowserEntry.Action) async {
        guard let context = extensionContext else { return }
        do {
            guard let url else {
                throw URLError(.badURL, userInfo: [NSLocalizedDescriptionKey: "There’s no web link in what you shared."])
            }
            let file = try await Task.detached { [incoming] in
                try BrowserEntry.submit(url, action: action, in: incoming())
            }.value
            guard !dismissed, !isBeingDismissed else {
                Self.discard(file)
                return
            }
            if action == .open {
                pending = file
                openIfReady()
            } else {
                context.completeRequest(returningItems: nil)
            }
        } catch {
            fail(error, opening: action == .open)
        }
    }

    /// Loading the provider and attaching the extension scene can finish in either order.
    /// Start the handoff as soon as both are ready, before the presentation animation ends.
    private func openIfReady() {
        guard !dismissed, let file = pending, let scene = view.window?.windowScene, let context = extensionContext else { return }
        pending = nil
        let request = BrowserEntry.link("open/" + file.deletingPathExtension().lastPathComponent)
        scene.open(request, options: nil, completionHandler: handoff(file, context: context))
    }

    func handoff(_ file: URL, context: NSExtensionContext) -> @MainActor @Sendable (Bool) -> Void {
        { [weak self] opened in
            if opened {
                context.completeRequest(returningItems: nil)
            } else {
                Self.discard(file)
                let error = URLError(.unsupportedURL)
                guard let self, !self.dismissed, self.extensionContext === context else {
                    context.cancelRequest(withError: error)
                    return
                }
                self.fail(error, opening: true)
            }
        }
    }

    private func fail(_ error: Error, opening: Bool) {
        guard let context = extensionContext else { return }
        guard view.window != nil else { context.cancelRequest(withError: error); return }
        view.alpha = 1
        let alert = UIAlertController(title: opening ? "Couldn’t open Xenon" : "Couldn’t save link",
                                      message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in context.cancelRequest(withError: error) })
        present(alert, animated: true)
    }
}
