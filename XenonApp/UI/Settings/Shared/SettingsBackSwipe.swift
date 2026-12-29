import SwiftUI

/// Hiding the system Back button also blocks UIKit's back swipe. Keep the native
/// transition and its cancellation, changing only who allows it to start.
struct SettingsBackSwipe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private weak var swipe: UIGestureRecognizer?
        private weak var previousDelegate: UIGestureRecognizerDelegate?
        private var wasEnabled = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let navigationController, navigationController.viewControllers.count > 1 else { return }
            let recognizer: UIGestureRecognizer?
            // Match the other Settings pages. Since iOS 26 a swipe can start anywhere in the page.
            if #available(iOS 26, *), let content = navigationController.interactiveContentPopGestureRecognizer {
                recognizer = content
            } else {
                recognizer = navigationController.interactivePopGestureRecognizer
            }
            guard let gesture = recognizer, gesture.delegate !== self else { return }
            swipe = gesture
            previousDelegate = gesture.delegate
            wasEnabled = gesture.isEnabled
            gesture.delegate = self
            gesture.isEnabled = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigationController, navigationController.transitionCoordinator == nil,
                  navigationController.viewControllers.count > 1,
                  let top = navigationController.topViewController else { return false }
            // UIKit already recognizes the direction. A flick can still report zero velocity here.
            return view.isDescendant(of: top.view)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            guard let swipe, swipe.delegate === self else { return }
            swipe.delegate = previousDelegate
            swipe.isEnabled = wasEnabled
        }
    }
}
