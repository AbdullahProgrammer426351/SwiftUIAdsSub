import SwiftUI
import GoogleMobileAds
import YandexMobileAds

public enum BannerSizeMode: Equatable, Sendable {
    case largeAdaptive
    case inlineAdaptive(maxHeight: CGFloat)
}

private struct BannerKey: Equatable {
    let provider: RegionDetectionManager.AdProvider
    let unitID: String
    let width: CGFloat
    let privacyRevision: UInt64
    let sizeMode: BannerSizeMode
}

private struct BannerPlacement: UIViewRepresentable {
    let key: BannerKey
    let isVisible: Bool
    let refreshPolicy: BannerAd.RefreshPolicy
    let onLoad: (Bool) -> Void
    let onHeight: (CGFloat) -> Void

    func makeUIView(context: Context) -> BannerHostView { BannerHostView() }

    func updateUIView(_ view: BannerHostView, context: Context) {
        view.update(key: key, visible: isVisible, refreshPolicy: refreshPolicy, onLoad: onLoad, onHeight: onHeight)
    }

    static func dismantleUIView(_ view: BannerHostView, coordinator: ()) { view.dismantle() }
}

@MainActor
private final class BannerHostView: UIView, BannerViewDelegate, YandexMobileAds.BannerAdViewDelegate {
    private var key: BannerKey?
    private var banner: UIView?
    private var requestTrace: AdRequestTrace?
    private var isPlacementVisible = false
    private var refreshPolicy = BannerAd.RefreshPolicy.sdkManaged
    private var retryTask: Task<Void, Never>?
    private var retryCount = 0
    private var needsRetry = false
    private var generation = 0
    private var scrollObservations: [NSKeyValueObservation] = []
    private var onLoad: ((Bool) -> Void)?
    private var onHeight: ((CGFloat) -> Void)?

    func update(key: BannerKey, visible: Bool, refreshPolicy: BannerAd.RefreshPolicy,
                onLoad: @escaping (Bool) -> Void, onHeight: @escaping (CGFloat) -> Void) {
        if self.key != key {
            clearBanner()
            self.key = key
            let height = key.provider == .yandex ? 50 : googleAdSize(for: key).size.height
            notify(height: height)
        }
        self.onLoad = onLoad
        self.onHeight = onHeight
        self.refreshPolicy = refreshPolicy
        isPlacementVisible = visible
        reconcileVisibility()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollObservations.removeAll()
        if window == nil {
            clearBanner()
        } else {
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    scrollObservations.append(scroll.observe(\.contentOffset) { [weak self] _, _ in
                        Task { @MainActor [weak self] in self?.reconcileVisibility() }
                    })
                }
                ancestor = view.superview
            }
        }
        reconcileVisibility()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        reconcileVisibility()
    }

    func dismantle() {
        isPlacementVisible = false
        clearBanner()
        scrollObservations.removeAll()
        key = nil
        onLoad = nil
        onHeight = nil
    }

    private var isVisibleInWindow: Bool {
        guard isPlacementVisible, let window, !window.isHidden,
              window.windowScene?.activationState == .foregroundActive,
              !bounds.isEmpty else { return false }
        var visibleRect = convert(bounds, to: window).intersection(window.bounds)
        var ancestor: UIView? = self
        while let view = ancestor, view !== window {
            guard !view.isHidden, view.alpha > 0.01 else { return false }
            if view.clipsToBounds { visibleRect = visibleRect.intersection(view.convert(view.bounds, to: window)) }
            ancestor = view.superview
        }
        return !visibleRect.isEmpty
    }

    private func reconcileVisibility() {
        guard isVisibleInWindow, let key, key.privacyRevision == TrackingManager.shared.privacyRevision,
              TrackingManager.shared.isAdServingAllowed, TrackingManager.shared.isAdsSDKReady,
              !AdFlowEntitlement.shared.hasActiveSubscription else {
            retryTask?.cancel()
            retryTask = nil
            return
        }
        if refreshPolicy == .sdkManaged {
            retryTask?.cancel()
            retryTask = nil
        }
        if banner == nil {
            installBanner(for: key)
        } else if needsRetry {
            scheduleRetry()
        }
    }

    private func googleAdSize(for key: BannerKey) -> AdSize {
        switch key.sizeMode {
        case .largeAdaptive:
            return largeAnchoredAdaptiveBanner(width: key.width)
        case .inlineAdaptive(let maxHeight):
            return inlineAdaptiveBanner(width: key.width, maxHeight: maxHeight)
        }
    }

    private func installBanner(for key: BannerKey) {
        let view: UIView
        if key.provider == .yandex {
            let yandex = YandexMobileAds.BannerAdView(adSize: .sticky(containerWidth: key.width))
            yandex.delegate = self
            view = yandex
        } else {
            guard let root = window?.rootViewController, root.viewIfLoaded?.window === window else { return }
            let google = BannerView(adSize: googleAdSize(for: key))
            google.adUnitID = key.unitID
            google.rootViewController = root
            google.delegate = self
            view = google
        }

        banner = view
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: centerXAnchor),
            view.centerYAnchor.constraint(equalTo: centerYAnchor),
            view.widthAnchor.constraint(equalToConstant: key.width)
        ])
        loadBanner()
    }

    private func loadBanner() {
        guard let key else { return }
        if let google = banner as? BannerView {
            requestTrace = AdDiagnostics.begin(.banner, provider: .google)
            AdDiagnostics.googleRequest(format: "Banner", adUnitID: key.unitID)
            google.load(AdRequestHelper.createRequest())
        } else if let yandex = banner as? YandexMobileAds.BannerAdView {
            requestTrace = AdDiagnostics.begin(.banner, provider: .yandex)
            AdDiagnostics.request(provider: "Yandex", format: "banner", idMode: key.unitID.hasPrefix("demo-") ? "demo" : "production")
            yandex.loadAd(with: YandexMobileAds.AdRequest(adUnitID: key.unitID))
        }
    }

    private func clearBanner() {
        generation += 1
        let reason: AdTelemetryEvent.DiscardReason = key?.privacyRevision == TrackingManager.shared.privacyRevision &&
            !AdFlowEntitlement.shared.hasActiveSubscription ? .superseded : .consentOrEntitlementChanged
        requestTrace?.discard(reason)
        requestTrace = nil
        if let banner { AdDiagnostics.trace(for: banner)?.discard(reason) }
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        needsRetry = false
        (banner as? BannerView)?.delegate = nil
        (banner as? YandexMobileAds.BannerAdView)?.delegate = nil
        banner?.removeFromSuperview()
        banner = nil
    }

    private func scheduleRetry() {
        guard refreshPolicy == .retryOnFailure, retryTask == nil,
              retryCount < 2, isVisibleInWindow else { return }
        let delay = Duration.seconds(retryCount == 0 ? 15 : 30)
        retryTask = Task { @MainActor [weak self] in
            do { try await ContinuousClock().sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            guard self.needsRetry, self.refreshPolicy == .retryOnFailure, self.isVisibleInWindow,
                  self.key?.privacyRevision == TrackingManager.shared.privacyRevision,
                  TrackingManager.shared.isAdServingAllowed, TrackingManager.shared.isAdsSDKReady,
                  !AdFlowEntitlement.shared.hasActiveSubscription else { return }
            self.needsRetry = false
            self.retryCount += 1
            self.loadBanner()
        }
    }

    private func notify(loaded: Bool? = nil, height: CGFloat? = nil) {
        let generation = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == generation,
                  self.key?.privacyRevision == TrackingManager.shared.privacyRevision else { return }
            if let height { self.onHeight?(height) }
            if let loaded { self.onLoad?(loaded) }
        }
    }

    private func loaded(_ view: UIView, height: CGFloat, response: ResponseInfo? = nil) {
        guard banner === view, key?.privacyRevision == TrackingManager.shared.privacyRevision else { return }
        let provider: AdTelemetryEvent.Provider = view is BannerView ? .google : .yandex
        let trace = requestTrace ?? AdDiagnostics.begin(.banner, provider: provider, origin: .sdkRefresh)
        requestTrace = nil
        AdDiagnostics.trace(for: view)?.discard(.superseded)
        AdDiagnostics.filled(trace, creative: view, response: response)
        if isVisibleInWindow { AdDiagnostics.presented(view) }
        needsRetry = false
        retryCount = 0
        retryTask?.cancel()
        retryTask = nil
        notify(loaded: true, height: height > 0 ? height : nil)
    }

    private func failed(_ view: UIView, error: Error) {
        guard banner === view, key?.privacyRevision == TrackingManager.shared.privacyRevision else { return }
        let provider: AdTelemetryEvent.Provider = view is BannerView ? .google : .yandex
        let trace = requestTrace ?? AdDiagnostics.begin(.banner, provider: provider, origin: .sdkRefresh)
        requestTrace = nil
        trace?.loadFailed(error)
        needsRetry = true
        notify(loaded: false)
        scheduleRetry()
    }

    func bannerViewDidReceiveAd(_ bannerView: BannerView) {
        loaded(bannerView, height: bannerView.adSize.size.height, response: bannerView.responseInfo)
        AdDiagnostics.logLoaded(bannerView.responseInfo, format: "Banner")
    }

    func bannerView(_ bannerView: BannerView, didFailToReceiveAdWithError error: Error) {
        failed(bannerView, error: error)
        AdDiagnostics.logFailure(error, format: "Banner")
    }

    func bannerViewDidRecordImpression(_ bannerView: BannerView) {
        AdDiagnostics.confirmed(bannerView)
        AdDiagnostics.event("Google", "impression format=Banner")
    }

    func bannerViewDidRecordClick(_ bannerView: BannerView) {
        AdDiagnostics.event("Google", "click format=Banner")
    }

    func bannerView(_ bannerView: BannerView, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.paid(bannerView, value: value)
        AdDiagnostics.logPaidEvent(value, format: "Banner")
    }

    func bannerAdViewDidLoad(_ bannerAdView: YandexMobileAds.BannerAdView) {
        loaded(bannerAdView, height: max(bannerAdView.bounds.height, bannerAdView.intrinsicContentSize.height))
        AdDiagnostics.event("Yandex", "loaded format=banner")
    }

    func bannerAdViewDidFailLoading(_ bannerAdView: YandexMobileAds.BannerAdView, error: Error) {
        failed(bannerAdView, error: error)
        AdDiagnostics.error(provider: "Yandex", format: "banner", action: "load", error: error)
    }

    func bannerAdViewDidClick(_ bannerAdView: YandexMobileAds.BannerAdView) {}
    func bannerAdView(_ bannerAdView: YandexMobileAds.BannerAdView, didTrackImpression impressionData: (any YandexMobileAds.ImpressionData)?) {
        AdDiagnostics.yandexImpression(bannerAdView, data: impressionData)
    }
}

public struct BannerAd: View {
    public enum RefreshPolicy: Sendable {
        case sdkManaged
        /// Use only for placements with automatic refresh disabled.
        case retryOnFailure
    }

    @StateObject private var adIDs = AdsId.shared
    @StateObject private var entitlement = AdFlowEntitlement.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var isVisible = false
    @State private var isSDKReady = false
    @State private var privacyRevision: UInt64 = 0
    @State private var bannerHeight: CGFloat = 1
    private let refreshPolicy: RefreshPolicy
    private let sizeMode: BannerSizeMode
    private let onLoadStateChange: (Bool) -> Void

    public init(onLoadStateChange: @escaping (Bool) -> Void = { _ in }) {
        self.init(refreshPolicy: .sdkManaged, sizeMode: .largeAdaptive, onLoadStateChange: onLoadStateChange)
    }

    public init(sizeMode: BannerSizeMode, onLoadStateChange: @escaping (Bool) -> Void = { _ in }) {
        self.init(refreshPolicy: .sdkManaged, sizeMode: sizeMode, onLoadStateChange: onLoadStateChange)
    }

    public init(refreshPolicy: RefreshPolicy, sizeMode: BannerSizeMode = .largeAdaptive,
                onLoadStateChange: @escaping (Bool) -> Void = { _ in }) {
        self.refreshPolicy = refreshPolicy
        self.sizeMode = sizeMode
        self.onLoadStateChange = onLoadStateChange
    }

    public var body: some View {
        let provider = RegionDetectionManager.shared.provider
        let unitID = provider == .yandex ? adIDs.YANDEX_BANNER_ID : adIDs.BANNER_ID
        ZStack {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if isSDKReady, TrackingManager.shared.isAdServingAllowed,
               !entitlement.hasActiveSubscription, !unitID.isEmpty {
                GeometryReader { geometry in
                    let width = geometry.size.width.rounded(.down)
                    if width.isFinite, width > 0 {
                        BannerPlacement(
                            key: BannerKey(provider: provider, unitID: unitID, width: width,
                                           privacyRevision: privacyRevision, sizeMode: sizeMode),
                            isVisible: isVisible && scenePhase == .active,
                            refreshPolicy: refreshPolicy,
                            onLoad: onLoadStateChange,
                            onHeight: { bannerHeight = $0 }
                        )
                    }
                }
                .frame(height: bannerHeight)
                .clipped()
            }
        }
        .onAppear {
            isVisible = true
            isSDKReady = TrackingManager.shared.isAdsSDKReady
            privacyRevision = TrackingManager.shared.privacyRevision
        }
        .onDisappear { isVisible = false }
        .onReceive(NotificationCenter.default.publisher(for: .adsSDKDidInitialize)) { _ in
            isSDKReady = TrackingManager.shared.isAdsSDKReady
        }
        .onReceive(NotificationCenter.default.publisher(for: .adsConsentStateDidChange)) { _ in
            privacyRevision = TrackingManager.shared.privacyRevision
        }
    }
}
