import StoreKit
import SwiftUI
import XenonCore

/// Hiding the system Back button also blocks UIKit's back swipe. Keep the native
/// transition and its cancellation, changing only who allows it to start.
private struct SupportBackSwipe: UIViewControllerRepresentable {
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

struct SupportSettings: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.purchase) private var purchase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var managing = false
    @Environment(\.browserAnimation) private var motion
    @Namespace private var modeHighlight
    @State private var wantsTip = false
    @State private var planID: Product.ID?
    @State private var tipID: Product.ID?
    @State private var catalog = AppIconCatalog(categories: [])
    @Environment(\.supportStore) private var store

    init(tipTier: Int? = nil) {
        _wantsTip = State(initialValue: tipTier != nil)
        _tipID = State(initialValue: tipTier.flatMap(SupportPolicy.tipID(for:)))
    }

    private var dark: Bool { scheme == .dark }
    private var ink: Color {
        dark ? Color(red: 0.97, green: 0.95, blue: 1) : Color(red: 0.16, green: 0.10, blue: 0.28)
    }
    private var purple: Color {
        dark ? Color(red: 0.78, green: 0.68, blue: 1) : Color(red: 0.38, green: 0.21, blue: 0.79)
    }
    // Match the two edges of the corresponding SupportSky rendition.
    private var sky: Color {
        dark ? Color(red: 0.086, green: 0.075, blue: 0.22) : Color(red: 0.224, green: 0.192, blue: 0.722)
    }
    private var clouds: Color {
        dark ? Color(red: 0.09, green: 0.075, blue: 0.157) : Color(red: 1, green: 0.973, blue: 0.965)
    }
    private var floorColor: Color {
        dark ? Color(red: 0.065, green: 0.055, blue: 0.12) : Color(red: 0.965, green: 0.95, blue: 1)
    }
    private var surface: Color {
        dark ? Color(red: 0.16, green: 0.135, blue: 0.24) : .white
    }
    private var highlight: Color {
        dark ? Color(red: 0.24, green: 0.17, blue: 0.38) : Color(red: 0.95, green: 0.93, blue: 1)
    }

    private var canSubscribe: Bool { !store.active && !store.plans.isEmpty }
    private var tipping: Bool { !canSubscribe || (wantsTip && !store.tips.isEmpty) }

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 720
            ScrollView {
                VStack(spacing: 0) {
                    // The wide illustration extends the sky on iPad without stretching the heart.
                    Color.clear
                        .frame(height: compact ? 174 : min(255, proxy.size.width * 0.61))
                        .overlay { Image("SupportSky").resizable().scaledToFill() }
                        .clipped()
                        .overlay(alignment: .top) {
                            // Continue the sky through overscroll without stretching the heart.
                            LinearGradient(colors: [sky, sky.opacity(0)], startPoint: .top, endPoint: .bottom)
                                .frame(height: 14)
                                .background(alignment: .top) {
                                    sky.frame(height: proxy.size.height).offset(y: 1 - proxy.size.height)
                                }
                                .allowsHitTesting(false)
                        }
                        .accessibilityHidden(true)
                        .padding(.bottom, -18)
                    VStack(spacing: compact ? 12 : 17) {
                        welcome
                        if store.loading && store.plans.isEmpty && store.tips.isEmpty {
                            ProgressView("Checking availability…")
                        } else if canSubscribe || !store.tips.isEmpty {
                            if canSubscribe && !store.tips.isEmpty {
                                HStack(spacing: 0) {
                                    mode("Xenon Supporter", tip: false)
                                    mode("One-time tip", tip: true)
                                }
                                .padding(4)
                                .background(purple.opacity(0.11), in: Capsule())
                            }
                            if tipping {
                                tipBenefits
                                offers(store.tips, selection: $tipID)
                            } else {
                                benefits(catalog.categories.filter { $0.requirement == .supporter }.flatMap(\.icons),
                                         "Get exclusive app icons, themes, start page backgrounds and a Supporter badge in Settings.")
                                offers(store.plans, selection: $planID)
                            }
                        } else if !store.active {
                            Text("Purchases are unavailable right now.").font(.subheadline)
                        }
                        accountLinks
                    }
                    .frame(maxWidth: 440)
                    .padding(.horizontal, proxy.size.width < 375 ? 14 : 22)
                    .padding(.bottom, 20)
                }
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(LinearGradient(colors: [clouds, clouds, floorColor],
                                        startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        }
        // The sky runs under the bar, which stays so arriving here or going back never lays a page out again.
        .ignoresSafeArea(edges: .top)
        .barOverSky()
        .navigationBarBackButtonHidden()
        .background { SupportBackSwipe().allowsHitTesting(false) }
        .toolbar {
            ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
            ToolbarItem(placement: .topBarLeading) {
                BrowserControl(dismissing: "Back to Settings", symbol: "chevron.backward") { dismiss() }
                    .foregroundStyle(.white)
                    .background(.black.opacity(0.36), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.3)).allowsHitTesting(false) }
            }
            .ownBackground()
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(ink.opacity(0.8))
        .tint(purple)
        .buttonStyle(.plain)
        .alert("Support Xenon", isPresented: Binding(
            get: { store.message != nil },
            set: { if !$0 { store.message = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
        .manageSubscriptionsSheet(isPresented: $managing)
        .task {
            catalog = await AppIconCatalog.loadBundled()
            await store.load()
        }
    }

    private var supporterMessage: String {
        #if XENON_DEV
        if store.previewSupporter && store.accessUntil == nil {
            return "You’re previewing Xenon Supporter in Xenon Dev."
        }
        #endif
        return "You’re a Xenon Supporter. Your support helps keep Xenon free for everyone."
    }

    private var welcome: some View {
        VStack(spacing: 7) {
            Text("Thank you!")
                .font(.system(.largeTitle, design: .rounded, weight: .heavy))
                .foregroundStyle(ink)
                .accessibilityAddTraits(.isHeader)
            if store.active {
                Text(supporterMessage)
            } else {
                Text("It means a lot that you want to support Xenon. Every gift helps keep it free.")
            }
        }
        .font(.callout)
        .frame(maxWidth: 350)
    }

    private func mode(_ title: String, tip: Bool) -> some View {
        let selected = tipping == tip
        return Button { withAnimation(motion) { wantsTip = tip } } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .bold : .medium))
                .foregroundStyle(selected ? purple : ink.opacity(0.74))
                .frame(maxWidth: .infinity, minHeight: 40)
                .background {
                    if selected {
                        Capsule().fill(dark ? highlight : surface)
                            .shadow(color: .black.opacity(0.16), radius: 3, y: 1)
                            .matchedGeometryEffect(id: "mode", in: modeHighlight)
                    }
                }
                .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var tipBenefits: some View {
        let rewards = catalog.tipIcons.compactMap { icon -> (AppIconEntry, String)? in
            if icon.isUnlocked(byTipTier: store.highestTipTier) {
                return (icon, "Unlocked")
            }
            guard let first = store.tips.first(where: { icon.isUnlocked(byTipTier: SupportPolicy.tipTier($0.id)) })
            else { return nil }
            return (icon, "\(first.displayPrice) or more")
        }
        if rewards.isEmpty {
            Text("Every tip helps build the next version of Xenon.").font(.subheadline)
        } else {
            VStack(spacing: 10) {
                Text("Each set includes an app icon, theme and start page background.")
                    .font(.subheadline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 260 : 142),
                                              spacing: 12, alignment: .leading)], spacing: 10) {
                    ForEach(rewards, id: \.0.id) { icon, price in
                        HStack(spacing: 9) {
                            Image(icon.previewAsset).resizable().frame(width: 38, height: 38)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(icon.title).font(.subheadline.weight(.semibold))
                                Text(price).font(.caption).foregroundStyle(ink.opacity(0.75))
                            }
                            .multilineTextAlignment(.leading)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func benefits(_ icons: [AppIconEntry], _ description: LocalizedStringKey) -> some View {
        let previews = icons.prefix(2)
        return HStack(spacing: 15) {
            if !textSize.isAccessibilitySize && !previews.isEmpty {
                HStack(spacing: -20) {
                    ForEach(previews) { icon in
                        Image(icon.previewAsset).resizable().frame(width: 49, height: 49)
                            .rotationEffect(.degrees(previews.count == 1 ? 0 : (icon.id == previews.first?.id ? -11 : 11)))
                            .shadow(color: .black.opacity(0.18), radius: 4, y: 4)
                    }
                }
                .accessibilityHidden(true)
            }
            Text(description)
                .font(.subheadline)
                .multilineTextAlignment(.leading)
        }
    }

    @ViewBuilder private func offers(_ products: [Product], selection: Binding<Product.ID?>) -> some View {
        if let product = products.first(where: { $0.id == selection.wrappedValue }) ?? products.first {
            let yearly = product.subscription?.subscriptionPeriod.unit == .year
            let choices = ForEach(products) { option in
                price(option, selected: option.id == product.id) {
                    withAnimation(motion) { selection.wrappedValue = option.id }
                }
            }
            if tipping {
                // Size the row to the available prices. Long localized prices can use the full width.
                AdaptiveStack(rowSpacing: 6, columnSpacing: 8) { _ in choices }
            } else {
                let count = textSize.isAccessibilitySize ? 1 : products.count
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: count), spacing: 8) {
                    choices
                }
            }
            VStack(spacing: 12) {
                Button {
                    Task { await store.purchase(product) { try await purchase($0) } }
                } label: {
                    Group {
                        if store.busy {
                            ProgressView().tint(.white)
                        } else if tipping {
                            Text("Send a \(product.displayPrice) tip")
                        } else if yearly {
                            Text("Subscribe for \(product.displayPrice) a year")
                        } else {
                            Text("Subscribe for \(product.displayPrice) a month")
                        }
                    }
                    .font(.body.weight(.semibold))
                    .contentTransition(.opacity)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(LinearGradient(colors: [Color(red: 0.31, green: 0.22, blue: 0.8),
                                                        Color(red: 0.56, green: 0.19, blue: 0.76)],
                                               startPoint: .leading, endPoint: .trailing), in: Capsule())
                    .shadow(color: purple.opacity(0.18), radius: 7, y: 5)
                }
                .disabled(store.busy)
                Group {
                    if tipping {
                        let additions = catalog.tipIcons.filter {
                            !$0.isUnlocked(byTipTier: store.highestTipTier) &&
                                $0.isUnlocked(byTipTier: SupportPolicy.tipTier(product.id))
                        }
                        if !additions.isEmpty {
                            Text("One payment. Includes \(additions.map(\.title).formatted()).")
                        } else {
                            Text("One payment. No renewal.")
                        }
                    } else if yearly {
                        Text("Renews yearly until canceled. Manage or cancel in your Apple Account.")
                    } else {
                        Text("Renews monthly until canceled. Manage or cancel in your Apple Account.")
                    }
                }
                .font(.footnote)
                .frame(maxWidth: 320)
            }
        }
    }

    private func price(_ product: Product, selected: Bool, select: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: tipping ? 15 : 19)
        return Button(action: select) {
            VStack(alignment: .leading, spacing: 4) {
                if !tipping {
                    HStack {
                        Text(product.subscription?.subscriptionPeriod.unit == .year ? "Yearly" : "Monthly")
                            .font(.subheadline.weight(.medium))
                        Spacer(minLength: 4)
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(purple.opacity(selected ? 1 : 0.3))
                            .accessibilityHidden(true)
                    }
                }
                Text(product.displayPrice)
                    .font(tipping ? .subheadline.weight(.semibold) : .title2.bold())
                    .foregroundStyle(tipping && selected ? purple : ink)
            }
            .padding(tipping ? 4 : 14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: tipping ? .center : .leading)
            .background(selected ? highlight : surface.opacity(0.75), in: shape)
            .overlay(shape.strokeBorder(purple.opacity(selected ? 1 : 0.2), lineWidth: selected ? 2 : 1))
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var accountLinks: some View {
        VStack(spacing: 10) {
            let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 18))
            layout {
                Button("Restore Purchases") {
                    Task {
                        do { try await store.restore() }
                        catch { store.message = error.localizedDescription }
                    }
                }
                .disabled(store.busy)
                Button("Manage Subscriptions") { managing = true }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(purple)
            layout {
                Link("Privacy Policy", destination: URL(string: "https://xenonbrowser.com/privacy")!)
                Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
            }
            .font(.caption)
        }
    }
}
