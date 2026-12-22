import UIKit
import UniformTypeIdentifiers

final class ActionController: UIViewController {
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
            discard(file)
        }
    }

    private func discard(_ file: URL) {
        Task.detached { try? FileManager.default.removeItem(at: file) }
    }

    private func begin() {
        guard !started, let context = extensionContext else { return }
        started = true
        let providers = context.inputItems.compactMap { $0 as? NSExtensionItem }
            .flatMap { $0.attachments ?? [] }.filter {
                $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
                    && !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            }
        guard providers.count == 1, let provider = providers.first,
              let name = Bundle.main.infoDictionary?["XenonAction"] as? String,
              let action = BrowserEntry.Action(rawValue: name) else {
            context.cancelRequest(withError: URLError(.badURL))
            return
        }
        _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
            Task { @MainActor in await self?.receive(url, action: action) }
        }
    }

    private func receive(_ url: URL?, action: BrowserEntry.Action) async {
        guard let context = extensionContext else { return }
        do {
            guard let url else { throw URLError(.badURL) }
            let file = try await Task.detached { try BrowserEntry.submit(url, action: action) }.value
            guard !dismissed, !isBeingDismissed else {
                discard(file)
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
        scene.open(request, options: nil) { [weak self] opened in
            if opened {
                context.completeRequest(returningItems: nil)
            } else {
                self?.discard(file)
                self?.fail(URLError(.unsupportedURL), opening: true)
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
