import SwiftUI
import GoogleMobileAds
import YandexMobileAds
import UIKit
import Combine
public struct NativeAdSwiftUIView: View {
    public init() {}
    @StateObject private var vm = NativeBoxViewModel()
    @StateObject private var subHandler = AdFlowEntitlement.shared
    @Environment(\.scenePhase) private var scenePhase

    public var body: some View {
        ZStack {
            // A concrete child keeps onAppear alive while the ad branch is empty.
            // Otherwise the first ad request can be stuck behind its own result.
            Color.clear
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)

            Group {
                if TrackingManager.shared.shouldUseYandexAds, !subHandler.hasActiveSubscription {
                    YandexNativeAdSwiftUIView()
                } else if vm.showView, !subHandler.hasActiveSubscription, let ad = vm.nativeAd {
                    NativeAdCardWrapper(nativeAd: ad, canBind: { vm.nativeAd === ad })
                        .frame(height: 380)
                        .frame(maxWidth: 500)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                }
            }
        }
        .onAppear {
            vm.setVisible(true, sceneActive: scenePhase == .active)
        }
        .onDisappear { vm.setVisible(false, sceneActive: false) }
        .onChange(of: scenePhase) { vm.setSceneActive($0 == .active) }
        .onChange(of: subHandler.hasActiveSubscription) { _ in vm.eligibilityChanged() }
    }
}

private struct YandexNativeAdSwiftUIView: View {
    @StateObject private var vm = YandexNativeBoxViewModel()
    @StateObject private var subHandler = AdFlowEntitlement.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            if vm.showView, !subHandler.hasActiveSubscription, let ad = vm.nativeAd {
                YandexNativeAdCardWrapper(nativeAd: ad, canBind: { vm.nativeAd === ad })
                    .frame(height: 380)
                    .frame(maxWidth: 500)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
            }
        }
        .onAppear { vm.setVisible(true, sceneActive: scenePhase == .active) }
        .onDisappear { vm.setVisible(false, sceneActive: false) }
        .onChange(of: scenePhase) { vm.setSceneActive($0 == .active) }
    }
}

@MainActor
final class YandexNativeBoxViewModel: NSObject, ObservableObject, YandexMobileAds.NativeAdDelegate {
    @Published var showView = false
    @Published var isLoading = true
    @Published private var cachedAd: CachedAd<any YandexMobileAds.NativeAd>?
    var nativeAd: (any YandexMobileAds.NativeAd)? {
        guard canUsePlacement, adUnitID == AdsId.shared.YANDEX_NATIVE_ID, let cachedAd, !cachedAd.isExpired(after: AdCacheLifetime.standard) else { return nil }
        return cachedAd.creative
    }
    private var isVisible = false
    @Published private var sceneActive = false
    private var canUsePlacement: Bool { isVisible && sceneActive && !AdFlowEntitlement.shared.hasActiveSubscription }
    private var loader: YandexMobileAds.NativeAdLoader?
    private var trace: AdRequestTrace?
    private var adUnitID = AdsId.shared.YANDEX_NATIVE_ID
    private var isRequestInFlight = false
    private var requestGeneration = 0
    private var cancellables = Set<AnyCancellable>()
    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(prerequisitesDidChange),
            name: .adsSDKDidInitialize,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(consentDidChange),
            name: .adsConsentStateDidChange,
            object: nil
        )
        AdsId.shared.$YANDEX_NATIVE_ID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] adUnitID in
                guard let self else { return }
                if self.adUnitID != adUnitID {
                    self.adUnitID = adUnitID
                    self.invalidateLoadedAd()
                }
                self.startIfPossible()
            }
            .store(in: &cancellables)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func prerequisitesDidChange() {
        DispatchQueue.main.async { [weak self] in self?.startIfPossible() }
    }

    @objc private func consentDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.invalidateLoadedAd(reason: .consentOrEntitlementChanged)
            self.startIfPossible()
        }
    }

    func setVisible(_ visible: Bool, sceneActive: Bool) {
        isVisible = visible
        self.sceneActive = sceneActive
        if visible { startIfPossible() } else { invalidateLoadedAd() }
    }

    func setSceneActive(_ active: Bool) {
        sceneActive = active
        if active { startIfPossible() }
    }

    private func startIfPossible() {
        guard canUsePlacement, TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              TrackingManager.shared.shouldUseYandexAds,
              !AdFlowEntitlement.shared.hasActiveSubscription else {
            AdDiagnostics.event(
                "Yandex",
                "native load deferred servingAllowed=\(TrackingManager.shared.isAdServingAllowed), sdkReady=\(TrackingManager.shared.isAdsSDKReady), selected=\(TrackingManager.shared.shouldUseYandexAds)"
            )
            isLoading = isRequestInFlight
            return
        }

        guard !adUnitID.isEmpty else {
            AdDiagnostics.event("Yandex", "native load deferred: ad unit ID is empty")
            isLoading = false
            return
        }

        if cachedAd?.isExpired(after: AdCacheLifetime.standard) == true { invalidateLoadedAd(reason: .expiredTTL) }
        guard cachedAd == nil, !isRequestInFlight else {
            isLoading = isRequestInFlight
            return
        }
        isRequestInFlight = true
        isLoading = true
        requestGeneration += 1
        let generation = requestGeneration
        let requestedAdUnitID = adUnitID
        let privacyRevision = TrackingManager.shared.privacyRevision
        AdDiagnostics.request(provider: "Yandex", format: "native", idMode: requestedAdUnitID.hasPrefix("demo-") ? "demo" : "production")
        let loader = YandexMobileAds.NativeAdLoader()
        self.loader = loader
        self.trace = AdDiagnostics.begin(.native, provider: .yandex)
        loader.loadAd(
            with: YandexMobileAds.AdRequest(adUnitID: requestedAdUnitID),
            options: YandexMobileAds.NativeAdOptions(shouldLoadImagesAutomatically: true)
        ) { [weak self] ad, error in
            guard let self else { return }
            DispatchQueue.main.async {
                guard generation == self.requestGeneration,
                      privacyRevision == TrackingManager.shared.privacyRevision else { return }
                self.loader = nil
                let trace = self.trace
                self.trace = nil
                self.isRequestInFlight = false
                self.isLoading = false
                if let error {
                    trace?.loadFailed(error)
                    AdDiagnostics.error(provider: "Yandex", format: "native", action: "load", error: error)
                    return
                }
                guard self.canUsePlacement, TrackingManager.shared.isAdServingAllowed,
                      TrackingManager.shared.isAdsSDKReady,
                      TrackingManager.shared.shouldUseYandexAds,
                      !AdFlowEntitlement.shared.hasActiveSubscription,
                      self.adUnitID == requestedAdUnitID, AdsId.shared.YANDEX_NATIVE_ID == requestedAdUnitID,
                      let ad else { trace?.discard(.unavailable); return }
                AdDiagnostics.filled(trace, creative: ad as AnyObject)
                ad.delegate = self
                self.cachedAd = CachedAd(ad)
                self.showView = true
                AdDiagnostics.event("Yandex", "loaded format=native")
            }
        }
    }

    private func invalidateLoadedAd(reason: AdTelemetryEvent.DiscardReason = .superseded) {
        trace?.discard(reason)
        trace = nil
        AdDiagnostics.discard(cachedAd, reason: reason)
        requestGeneration += 1
        loader = nil
        isRequestInFlight = false
        cachedAd?.creative.delegate = nil
        cachedAd = nil
        showView = false
        isLoading = false
    }
    func nativeAdDidClick(_ ad: any YandexMobileAds.NativeAd) {}
    func nativeAd(_ ad: any YandexMobileAds.NativeAd, didTrackImpression impressionData: (any YandexMobileAds.ImpressionData)?) {
        AdDiagnostics.yandexImpression(ad as AnyObject, data: impressionData)
    }
}

struct YandexNativeAdCardWrapper: UIViewRepresentable {
    let nativeAd: any YandexMobileAds.NativeAd
    let canBind: () -> Bool
    var isCompact = false

    func makeUIView(context: Context) -> YandexNativeAdCardView {
        let view = YandexNativeAdCardView(isCompact: isCompact)
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ uiView: YandexNativeAdCardView, context: Context) {
        guard canBind() else {
            uiView.isHidden = true
            return
        }
        AdDiagnostics.requestShow(AdDiagnostics.trace(for: nativeAd as AnyObject))
        if uiView.bind(nativeAd) { AdDiagnostics.presented(nativeAd as AnyObject) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: YandexNativeAdCardView, context: Context) -> CGSize? {
        guard isCompact, let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return uiView.compactSize(fitting: width)
    }
}

final class YandexNativeAdCardView: YandexMobileAds.NativeAdView {
    private let title = UILabel()
    private let body = UILabel()
    private let cta = UIButton(type: .system)
    private let icon = UIImageView()
    private let media = YandexMobileAds.NativeMediaView()
    private let sponsored = UILabel()
    private let warning = UILabel()
    private let domain = UILabel()
    private let price = UILabel()
    private let reviewCount = UILabel()
    private let age = UILabel()
    private let favicon = UIImageView()
    private let feedback = UIButton(type: .system)
    private let rating = YandexNativeRatingView()
    private let isCompact: Bool
    private var attemptedAd: (any YandexMobileAds.NativeAd)?
    private var didBindCreative = false
    private var hasVideo = false
    private var compactMediaHeight: NSLayoutConstraint?

    init(isCompact: Bool) {
        self.isCompact = isCompact
        super.init(frame: .zero)
        setup()
    }

    required init?(coder: NSCoder) {
        isCompact = false
        super.init(coder: coder)
        setup()
    }

    func bind(_ nativeAd: any YandexMobileAds.NativeAd) -> Bool {
        guard attemptedAd !== nativeAd else {
            isHidden = !didBindCreative
            return didBindCreative
        }
        attemptedAd = nativeAd
        didBindCreative = false
        let format = isCompact ? "compact native" : "native"

        do {
            try nativeAd.bind(with: self)
            if isCompact {
                configureCompactVisibility(using: nativeAd.adAssets())
            }
            didBindCreative = true
            isHidden = false
            setNeedsLayout()
            AdDiagnostics.event("Yandex", "\(format) assets bound")
        } catch {
            isHidden = true
            AdDiagnostics.error(provider: "Yandex", format: format, action: "bind", error: error)
            AdDiagnostics.trace(for: nativeAd as AnyObject)?.discard(.presentationFailed)
        }
        return didBindCreative
    }

    func compactSize(fitting width: CGFloat) -> CGSize {
        // Video needs a 300 × 160 media area. The compact layout uses 8-point side insets.
        guard !isHidden, !hasVideo || width >= 316 else {
            return CGSize(width: width, height: 0)
        }
        return systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
    }

    private func setup() {
        backgroundColor = .secondarySystemBackground
        layer.cornerRadius = 20
        clipsToBounds = true

        let assetViews: [UIView] = [title, body, cta, icon, media, sponsored, warning, domain, price, reviewCount, age, favicon, feedback, rating]
        assetViews.forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
        }

        title.font = .boldSystemFont(ofSize: 16)
        title.numberOfLines = 2
        body.numberOfLines = 2
        [sponsored, warning, domain, price, reviewCount, age].forEach {
            $0.font = .systemFont(ofSize: 11)
            $0.textColor = .secondaryLabel
        }
        [domain, price, reviewCount, rating].forEach {
            $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        cta.setTitleColor(.white, for: .normal)
        cta.backgroundColor = .tintColor
        cta.layer.cornerRadius = 8
        cta.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)

        icon.contentMode = .scaleAspectFill
        icon.clipsToBounds = true
        icon.layer.cornerRadius = 8
        favicon.contentMode = .scaleAspectFill
        favicon.clipsToBounds = true

        feedback.setImage(UIImage(systemName: "ellipsis.circle"), for: .normal)
        feedback.tintColor = .secondaryLabel

        if isCompact {
            setupCompactLayout()
        } else {
            assetViews.forEach(addSubview)
            setupFullLayout()
        }

        titleLabel = title
        bodyLabel = body
        callToActionButton = cta
        iconImageView = icon
        mediaView = media
        sponsoredLabel = sponsored
        warningLabel = warning
        domainLabel = domain
        priceLabel = price
        reviewCountLabel = reviewCount
        ageLabel = age
        faviconImageView = favicon
        feedbackButton = feedback
        ratingView = rating
    }

    private func setupFullLayout() {
        NSLayoutConstraint.activate([
            sponsored.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            sponsored.topAnchor.constraint(equalTo: topAnchor, constant: 10),

            feedback.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            feedback.centerYAnchor.constraint(equalTo: sponsored.centerYAnchor),
            feedback.widthAnchor.constraint(equalToConstant: 24),
            feedback.heightAnchor.constraint(equalToConstant: 24),
            warning.trailingAnchor.constraint(equalTo: feedback.leadingAnchor, constant: -8),
            warning.centerYAnchor.constraint(equalTo: sponsored.centerYAnchor),

            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.topAnchor.constraint(equalTo: sponsored.bottomAnchor, constant: 8),
            icon.widthAnchor.constraint(equalToConstant: 40),
            icon.heightAnchor.constraint(equalToConstant: 40),

            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            title.topAnchor.constraint(equalTo: icon.topAnchor),

            body.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            body.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 8),

            media.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            media.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            media.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 8),
            media.heightAnchor.constraint(equalToConstant: 160),

            cta.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            cta.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            cta.topAnchor.constraint(equalTo: media.bottomAnchor, constant: 8),
            cta.heightAnchor.constraint(equalToConstant: 40),

            domain.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            domain.topAnchor.constraint(equalTo: cta.bottomAnchor, constant: 6),
            domain.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -10),

            rating.leadingAnchor.constraint(equalTo: domain.trailingAnchor, constant: 8),
            rating.centerYAnchor.constraint(equalTo: domain.centerYAnchor),
            rating.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
            rating.heightAnchor.constraint(equalToConstant: 14),

            price.leadingAnchor.constraint(equalTo: rating.trailingAnchor, constant: 8),
            price.centerYAnchor.constraint(equalTo: domain.centerYAnchor),
            reviewCount.leadingAnchor.constraint(equalTo: price.trailingAnchor, constant: 8),
            reviewCount.centerYAnchor.constraint(equalTo: domain.centerYAnchor),
            age.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            age.centerYAnchor.constraint(equalTo: domain.centerYAnchor),

            favicon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            favicon.topAnchor.constraint(equalTo: icon.topAnchor),
            favicon.widthAnchor.constraint(equalToConstant: 20),
            favicon.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    private func setupCompactLayout() {
        layer.cornerRadius = 14
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        body.font = .systemFont(ofSize: 12)
        [title, body, warning, domain, price].forEach { $0.numberOfLines = 0 }
        icon.contentMode = .scaleAspectFit
        favicon.contentMode = .scaleAspectFit
        media.contentMode = .scaleAspectFit
        cta.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        cta.titleLabel?.numberOfLines = 0
        cta.titleLabel?.textAlignment = .center

        let attribution = UIStackView(arrangedSubviews: [sponsored, age, UIView(), feedback])
        let site = UIStackView(arrangedSubviews: [favicon, domain])
        let details = UIStackView(arrangedSubviews: [rating, reviewCount])
        let text = UIStackView(arrangedSubviews: [title, site, price])
        let headline = UIStackView(arrangedSubviews: [icon, text, cta])
        let content = UIStackView(arrangedSubviews: [attribution, headline, body, details, media, warning])

        [attribution, site, details, headline].forEach {
            $0.alignment = .center
            $0.spacing = 6
        }
        text.axis = .vertical
        text.spacing = 2
        content.axis = .vertical
        content.spacing = 4
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)

        let mediaHeight = media.heightAnchor.constraint(equalToConstant: 96)
        compactMediaHeight = mediaHeight
        let compactConstraints = [
            icon.widthAnchor.constraint(equalToConstant: 40),
            icon.heightAnchor.constraint(equalToConstant: 40),
            favicon.widthAnchor.constraint(equalToConstant: 14),
            favicon.heightAnchor.constraint(equalToConstant: 14),
            feedback.widthAnchor.constraint(equalToConstant: 24),
            feedback.heightAnchor.constraint(equalToConstant: 24),
            rating.widthAnchor.constraint(equalToConstant: 46),
            rating.heightAnchor.constraint(equalToConstant: 14),
            cta.widthAnchor.constraint(greaterThanOrEqualToConstant: 60),
            cta.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, multiplier: 0.4),
            cta.heightAnchor.constraint(greaterThanOrEqualToConstant: 30),
            mediaHeight
        ]
        // Let the stack collapse an asset that the SDK hides for this creative.
        compactConstraints.forEach { $0.priority = .required - 1 }
        NSLayoutConstraint.activate(compactConstraints + [
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            content.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }

    private func configureCompactVisibility(using assets: YandexMobileAds.NativeAdAssets) {
        hasVideo = assets.media?.hasVideo == true
        compactMediaHeight?.constant = hasVideo ? 160 : 96
        media.isHidden = assets.media == nil && assets.image == nil
        icon.isHidden = assets.icon == nil
        favicon.isHidden = assets.favicon == nil
        body.isHidden = assets.body == nil
        domain.isHidden = assets.domain == nil
        age.isHidden = assets.age == nil
        feedback.isHidden = !assets.feedbackAvailable
        warning.isHidden = assets.warning == nil
        price.isHidden = assets.price == nil
        cta.isHidden = assets.callToAction == nil
        rating.isHidden = assets.rating == nil
        reviewCount.isHidden = assets.reviewCount == nil
    }
}

private final class YandexNativeRatingView: UIView, YandexMobileAds.Rating {
    private let label = UILabel()
    private var value: NSNumber?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabel
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    var rating: NSNumber? {
        get { value }
        set {
            value = newValue
            guard let rating = newValue?.doubleValue, rating > 0 else {
                label.text = nil
                return
            }
            label.text = String(format: "★ %.1f", rating)
        }
    }
}
@MainActor
class NativeBoxViewModel: NSObject, ObservableObject {
    @Published var showView = false
    @Published var isLoading = true
    @Published private var cachedAd: CachedAd<GoogleMobileAds.NativeAd>?
    var nativeAd: GoogleMobileAds.NativeAd? {
        guard isActive, !AdFlowEntitlement.shared.hasActiveSubscription,
              !usesRemoteConfigAdUnit || adId == AdsId.shared.NATIVE_ID,
              let cachedAd, !cachedAd.isExpired(after: AdCacheLifetime.standard) else { return nil }
        return cachedAd.creative
    }

    private var adId: String
    private let usesRemoteConfigAdUnit: Bool
    private var requestToken: UUID?
    private var requestGeneration = 0
    private var isVisible = false
    @Published private var sceneActive = false
    private var isActive: Bool { isVisible && sceneActive }
    private var cancellables = Set<AnyCancellable>()

    override convenience init() {
        self.init(adId: AdsId.shared.NATIVE_ID, usesRemoteConfigAdUnit: true)
    }

    convenience init(adId: String) {
        self.init(adId: adId, usesRemoteConfigAdUnit: false)
    }

    private init(adId: String, usesRemoteConfigAdUnit: Bool) {
        self.adId = adId
        self.usesRemoteConfigAdUnit = usesRemoteConfigAdUnit
        super.init()
        observeAdUnitID()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAdsSDKDidInitialize),
            name: .adsSDKDidInitialize,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConsentStateDidChange),
            name: .adsConsentStateDidChange,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let requestToken {
            Task { @MainActor in NativeAdPool.shared.cancel(token: requestToken) }
        }
    }

    func setVisible(_ visible: Bool, sceneActive: Bool) {
        isVisible = visible
        self.sceneActive = sceneActive
        if visible {
            startIfPossible()
        } else {
            clearPlacement()
        }
    }

    func setSceneActive(_ active: Bool) {
        sceneActive = active
        if active { startIfPossible() }
    }

    func eligibilityChanged() {
        if AdFlowEntitlement.shared.hasActiveSubscription { clearPlacement(reason: .consentOrEntitlementChanged) }
        else { startIfPossible() }
    }

    private func clearPlacement(reason: AdTelemetryEvent.DiscardReason = .superseded) {
        AdDiagnostics.discard(cachedAd, reason: reason)
        cancelPendingRequest()
        cachedAd?.creative.delegate = nil
        cachedAd = nil
        showView = false
        isLoading = false
        NativeAdPool.shared.pruneStaleStates()
    }

    private func observeAdUnitID() {
        guard usesRemoteConfigAdUnit else { return }
        AdsId.shared.$NATIVE_ID
            .receive(on: DispatchQueue.main)
            .sink { [weak self] adId in
                self?.handleAdUnitIDChange(adId)
            }
            .store(in: &cancellables)
    }

    private func handleAdUnitIDChange(_ newAdId: String) {
        guard adId != newAdId else { return }
        clearPlacement()
        adId = newAdId
        startIfPossible()
    }

    @objc private func handleAdsSDKDidInitialize() {
        DispatchQueue.main.async { [weak self] in
            self?.startIfPossible()
        }
    }

    @objc private func handleConsentStateDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.clearPlacement(reason: .consentOrEntitlementChanged)
            self.startIfPossible()
        }
    }

    private func startIfPossible() {
        guard isActive else { return }

        guard TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              TrackingManager.shared.shouldUseGoogleAds,
              !AdFlowEntitlement.shared.hasActiveSubscription else {
            AdDiagnostics.event(
                "Google",
                "native load deferred servingAllowed=\(TrackingManager.shared.isAdServingAllowed), sdkReady=\(TrackingManager.shared.isAdsSDKReady), selected=\(TrackingManager.shared.shouldUseGoogleAds)"
            )
            isLoading = false
            return
        }

        guard !adId.isEmpty else {
            AdDiagnostics.event("Google", "native load deferred: ad unit ID is empty")
            isLoading = true
            return
        }

        if cachedAd?.isExpired(after: AdCacheLifetime.standard) == true { clearPlacement(reason: .expiredTTL) }
        if cachedAd != nil {
            showView = true
            isLoading = false
            return
        }

        guard requestToken == nil else { return }

        requestGeneration += 1
        let generation = requestGeneration
        let requestedAdUnitID = adId
        let privacyRevision = TrackingManager.shared.privacyRevision
        isLoading = true
        requestToken = NativeAdPool.shared.request(adUnitID: requestedAdUnitID) { [weak self] ad in
            guard let self else { return }
            guard privacyRevision == TrackingManager.shared.privacyRevision,
                  !AdFlowEntitlement.shared.hasActiveSubscription else { return }

            guard generation == self.requestGeneration else {
                if let ad, self.adId == requestedAdUnitID, self.isVisible {
                    NativeAdPool.shared.recycle(ad, adUnitID: requestedAdUnitID)
                }
                return
            }

            self.requestToken = nil
            self.isLoading = false

            guard self.isActive, self.adId == requestedAdUnitID,
                  !self.usesRemoteConfigAdUnit || AdsId.shared.NATIVE_ID == requestedAdUnitID else {
                if let ad {
                    NativeAdPool.shared.recycle(ad, adUnitID: requestedAdUnitID)
                }
                return
            }

            guard let ad, !ad.isExpired(after: AdCacheLifetime.standard) else {
                self.showView = false
                self.isLoading = false
                return
            }

            ad.creative.delegate = self
            self.cachedAd = ad
            self.showView = true
            self.isLoading = false
        }
    }

    private func cancelPendingRequest() {
        requestGeneration += 1
        guard let requestToken else { return }
        self.requestToken = nil
        NativeAdPool.shared.cancel(token: requestToken)
    }


}


extension NativeBoxViewModel: GoogleMobileAds.NativeAdDelegate {
    func nativeAdDidRecordImpression(_ nativeAd: GoogleMobileAds.NativeAd) {
        AdDiagnostics.confirmed(nativeAd)
        AdDiagnostics.event("Google", "impression format=Native")
    }

    func nativeAdDidRecordClick(_ nativeAd: GoogleMobileAds.NativeAd) {
        AdDiagnostics.event("Google", "click format=Native")
    }

    func nativeAd(_ nativeAd: GoogleMobileAds.NativeAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.paid(nativeAd, value: value)
        AdDiagnostics.logPaidEvent(value, format: "Native")
    }

    func nativeAdWillPresentScreen(_ nativeAd: GoogleMobileAds.NativeAd) {
        AdDiagnostics.event("Google", "will present full screen format=Native")
    }

    func nativeAdDidDismissScreen(_ nativeAd: GoogleMobileAds.NativeAd) {
        AdDiagnostics.event("Google", "dismissed full screen format=Native")
    }
}





// MARK: - SwiftUI → UIKit bridge
struct NativeAdCardWrapper: UIViewRepresentable {
    let nativeAd: GoogleMobileAds.NativeAd
    let canBind: () -> Bool

    func makeUIView(context: Context) -> NativeAdCardUIKitView {
        let view = NativeAdCardUIKitView()
        updateUIView(view, context: context)
        return view
    }

    static func dismantleUIView(_ uiView: NativeAdCardUIKitView, coordinator: ()) {
        uiView.nativeAd = nil
    }

    func updateUIView(_ uiView: NativeAdCardUIKitView, context: Context) {
        guard canBind() else { uiView.nativeAd = nil; return }
        guard uiView.nativeAd !== nativeAd else { return }
        AdDiagnostics.requestShow(AdDiagnostics.trace(for: nativeAd))
        uiView.configure(with: nativeAd)
        AdDiagnostics.presented(nativeAd)
    }
}

// MARK: - Native Ad View (UIKit)
class NativeAdCardUIKitView: GoogleMobileAds.NativeAdView {
    private let attributionLabel = UILabel()
    let headlineLabel = UILabel()
    let advertiserLabel = UILabel()
    let bodyLabel = UILabel()
    let iconImageView = UIImageView()
    let callToActionButton = UIButton(type: .system)

    private let adMediaView = GoogleMobileAds.MediaView()
    private let fallbackImageView = UIImageView()
    private let mediaContainer = UIView()

    private let starStack = UIStackView()
    private let contentStack = UIStackView()
    private let textVStack = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupLayout()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayout()
    }

    private func setupLayout() {
        self.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
            ? UIColor(red: 28/255, green: 28/255, blue: 30/255, alpha: 1)
            : UIColor.white
        }

        self.layer.cornerRadius = 16
        self.layer.shadowColor = UIColor.black.cgColor
        self.layer.shadowOpacity = 0.1
        self.layer.shadowRadius = 6
        self.layer.shadowOffset = CGSize(width: 0, height: 3)

        attributionLabel.translatesAutoresizingMaskIntoConstraints = false
        attributionLabel.text = String(localized: "Ad", bundle: .module, comment: "Native advertisement attribution")
        attributionLabel.font = .preferredFont(forTextStyle: .caption1)
        attributionLabel.adjustsFontForContentSizeCategory = true
        attributionLabel.textColor = .label
        attributionLabel.backgroundColor = .secondarySystemBackground
        attributionLabel.textAlignment = .center
        attributionLabel.layer.cornerRadius = 4
        attributionLabel.clipsToBounds = true
        addSubview(attributionLabel)

        // Icon
        iconImageView.translatesAutoresizingMaskIntoConstraints = false
        iconImageView.contentMode = .scaleAspectFill
        iconImageView.clipsToBounds = true
        iconImageView.layer.cornerRadius = 8
        NSLayoutConstraint.activate([
            iconImageView.widthAnchor.constraint(equalToConstant: 40),
            iconImageView.heightAnchor.constraint(equalToConstant: 40)
        ])

        // Labels
        headlineLabel.font = .boldSystemFont(ofSize: 16)
        advertiserLabel.font = .systemFont(ofSize: 14)
        advertiserLabel.textColor = .gray
        bodyLabel.font = .systemFont(ofSize: 14)
        bodyLabel.numberOfLines = 2

        // CTA Button
        // CTA Button
        callToActionButton.setTitleColor(.white, for: .normal)
        callToActionButton.backgroundColor = UIColor.tintColor
        callToActionButton.heightAnchor.constraint(equalToConstant: 44).isActive = true

        // Make capsule style
        callToActionButton.layer.masksToBounds = true
        callToActionButton.layer.cornerRadius = 22 // half of height

        // Media View
        adMediaView.translatesAutoresizingMaskIntoConstraints = false
        adMediaView.clipsToBounds = true
        adMediaView.contentMode = .scaleAspectFill

        fallbackImageView.translatesAutoresizingMaskIntoConstraints = false
        fallbackImageView.contentMode = .scaleAspectFill
        fallbackImageView.clipsToBounds = true

        mediaContainer.translatesAutoresizingMaskIntoConstraints = false
        mediaContainer.addSubview(adMediaView)
        mediaContainer.addSubview(fallbackImageView)

        NSLayoutConstraint.activate([
            adMediaView.topAnchor.constraint(equalTo: mediaContainer.topAnchor),
            adMediaView.leadingAnchor.constraint(equalTo: mediaContainer.leadingAnchor),
            adMediaView.trailingAnchor.constraint(equalTo: mediaContainer.trailingAnchor),
            adMediaView.bottomAnchor.constraint(equalTo: mediaContainer.bottomAnchor),

            fallbackImageView.topAnchor.constraint(equalTo: mediaContainer.topAnchor),
            fallbackImageView.leadingAnchor.constraint(equalTo: mediaContainer.leadingAnchor),
            fallbackImageView.trailingAnchor.constraint(equalTo: mediaContainer.trailingAnchor),
            fallbackImageView.bottomAnchor.constraint(equalTo: mediaContainer.bottomAnchor),

            mediaContainer.heightAnchor.constraint(equalToConstant: 180)
        ])

        // Stars
        starStack.axis = .horizontal
        starStack.spacing = 2
        starStack.alignment = .center
        starStack.translatesAutoresizingMaskIntoConstraints = false

        let starContainer = UIView()
        starContainer.translatesAutoresizingMaskIntoConstraints = false
        starContainer.addSubview(starStack)

        NSLayoutConstraint.activate([
            starStack.topAnchor.constraint(equalTo: starContainer.topAnchor),
            starStack.leadingAnchor.constraint(equalTo: starContainer.leadingAnchor),
            starStack.bottomAnchor.constraint(equalTo: starContainer.bottomAnchor),
            starStack.trailingAnchor.constraint(lessThanOrEqualTo: starContainer.trailingAnchor)
        ])

        // Text Stack
        textVStack.axis = .vertical
        textVStack.spacing = 4
        textVStack.addArrangedSubview(headlineLabel)
        textVStack.addArrangedSubview(advertiserLabel)
        textVStack.addArrangedSubview(starContainer)

        // Content Stack (Icon + Text)
        contentStack.axis = .horizontal
        contentStack.spacing = 8
        contentStack.alignment = .center
        contentStack.addArrangedSubview(iconImageView)
        contentStack.addArrangedSubview(textVStack)

        // Media + Button Stack
        let mediaAndButtonStack = UIStackView(arrangedSubviews: [mediaContainer, callToActionButton])
        mediaAndButtonStack.axis = .vertical
        mediaAndButtonStack.alignment = .fill
        mediaAndButtonStack.spacing = 8
        callToActionButton.widthAnchor.constraint(equalTo: mediaContainer.widthAnchor).isActive = true

        // Main Stack
        let mainStack = UIStackView(arrangedSubviews: [contentStack, bodyLabel, mediaAndButtonStack])
        mainStack.axis = .vertical
        mainStack.spacing = 12
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        self.addSubview(mainStack)

        // Keep the header clear for Google's top-right AdChoices overlay.
        let preferredTop = mainStack.topAnchor.constraint(equalTo: topAnchor, constant: 40)
        preferredTop.priority = .defaultHigh
        NSLayoutConstraint.activate([
            attributionLabel.leftAnchor.constraint(equalTo: leftAnchor, constant: 12),
            attributionLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            attributionLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 28),
            attributionLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 16),
            attributionLabel.rightAnchor.constraint(lessThanOrEqualTo: centerXAnchor),
            preferredTop,
            mainStack.topAnchor.constraint(greaterThanOrEqualTo: attributionLabel.bottomAnchor, constant: 8),
            mainStack.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: 12),
            mainStack.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -12),
            mainStack.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -12)
        ])

        // Assign NativeAdView asset views
        self.headlineView = headlineLabel
        self.advertiserView = advertiserLabel
        self.bodyView = bodyLabel
        self.iconView = iconImageView
        self.callToActionView = callToActionButton
        self.mediaView = adMediaView
        for assetView in [headlineLabel, advertiserLabel, bodyLabel, iconImageView, callToActionButton, adMediaView] as [UIView] {
            assetView.isUserInteractionEnabled = false
        }
    }

    func configure(with ad: GoogleMobileAds.NativeAd) {
        nativeAd = nil
        // Headline
        headlineLabel.text = ad.headline
        self.headlineView = headlineLabel

        // Advertiser
        if let advertiser = ad.advertiser {
            advertiserLabel.text = advertiser
            advertiserLabel.isHidden = false
            self.advertiserView = advertiserLabel
        } else {
            advertiserLabel.isHidden = true
            self.advertiserView = nil
        }

        // Body
        if let body = ad.body {
            bodyLabel.text = body
            bodyLabel.isHidden = false
            self.bodyView = bodyLabel
        } else {
            bodyLabel.isHidden = true
            self.bodyView = nil
        }

        callToActionButton.setTitle(ad.callToAction, for: .normal)
        self.callToActionView = callToActionButton
        self.mediaView = adMediaView
        adMediaView.mediaContent = ad.mediaContent
        if ad.mediaContent.hasVideoContent {
            adMediaView.isHidden = false
            fallbackImageView.isHidden = true
        } else if ad.mediaContent.mainImage != nil {
            adMediaView.isHidden = false
            fallbackImageView.isHidden = true
            // Or use fallbackImageView if you prefer:
            // fallbackImageView.image = image
            // fallbackImageView.isHidden = false
            // adMediaView.isHidden = true
        } else {
            adMediaView.isHidden = true
            fallbackImageView.isHidden = true
        }

        // Icon
        if let icon = ad.icon {
            iconImageView.image = icon.image
            iconImageView.isHidden = false
            self.iconView = iconImageView
        } else {
            iconImageView.isHidden = true
            self.iconView = nil
        }

        // Stars
        starStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let rating = min(max(ad.starRating?.doubleValue ?? 0.0, 0.0), 5.0)
        let fullStars = Int(rating)
        let hasHalfStar = (rating - Double(fullStars)) >= 0.5

        for i in 0..<5 {
            if i < fullStars {
                starStack.addArrangedSubview(makeStar(systemName: "star.fill", tint: .systemYellow))
            } else if i == fullStars && hasHalfStar {
                starStack.addArrangedSubview(makeStar(systemName: "star.leadinghalf.fill", tint: .systemYellow))
            } else {
                starStack.addArrangedSubview(makeStar(systemName: "star", tint: .lightGray))
            }
        }

        // Important: bind last
        self.nativeAd = ad
    }

    private func makeStar(systemName: String, tint: UIColor) -> UIImageView {
        let config = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
        let star = UIImageView(image: UIImage(systemName: systemName, withConfiguration: config))
        star.tintColor = tint
        star.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            star.widthAnchor.constraint(equalToConstant: 16),
            star.heightAnchor.constraint(equalToConstant: 16)
        ])
        return star
    }
}
