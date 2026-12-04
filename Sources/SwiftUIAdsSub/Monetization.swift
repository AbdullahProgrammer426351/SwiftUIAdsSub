import Combine
import FirebaseCore
import Foundation

@MainActor
public final class Monetization {
    public let subscriptions: SubscriptionStore
    private var entitlementObserver: AnyCancellable?
    private var consentObserver: AnyCancellable?
    private var didStart = false

    public init(ads: AdSettings, productIDs: [String]) {
        AdSettings.current = ads
        subscriptions = SubscriptionStore(productIDs: productIDs)
        RegionDetectionManager.shared.selectProviderAtLaunch()
        entitlementObserver = subscriptions.$activeProductIDs.sink { ids in
            let hasSubscription = !ids.isEmpty
            guard AdFlowEntitlement.shared.hasActiveSubscription != hasSubscription else { return }
            AdFlowEntitlement.shared.hasActiveSubscription = hasSubscription
            if hasSubscription { AdCacheInvalidator.invalidateAll() }
        }
    }

    public var usesAdsInsteadOfSubscription: Bool {
        AdSettings.current.russianMarketUsesAdsInsteadOfSubscription && TrackingManager.shared.shouldUseYandexAds
    }
    public var hasPremiumAccess: Bool { subscriptions.hasActiveSubscription || usesAdsInsteadOfSubscription }
    public var isPrivacyOptionsRequired: Bool { ConsentManager.shared.isPrivacyOptionsRequired }

    /// Call when the first SwiftUI scene has appeared.
    public func start() async {
        guard !didStart else { return }
        didStart = true
        if FirebaseApp.app() == nil, Bundle.main.url(forResource: "GoogleService-Info", withExtension: "plist") != nil {
            FirebaseApp.configure()
        }
        await subscriptions.refreshEntitlements()
        await AdConfigurationLoader.load()
        consentObserver = NotificationCenter.default.publisher(for: .adsConsentDidBecomeAvailable)
            .sink { [weak self] _ in self?.startAds() }
        ConsentManager.shared.requestConsent { [weak self] canRequestAds, _ in
            guard canRequestAds else {
                AppOpenAdViewModel.shared.markAdUnavailableForCurrentLaunch()
                return
            }
            self?.startAds()
        }
    }

    public func sceneDidBecomeActive() async {
        guard didStart else { return }
        await subscriptions.refreshEntitlements()
        guard !subscriptions.hasActiveSubscription,
              !AppOpenAdViewModel.shared.isShowingAd else { return }
        FrequncyAppOpenAdManager.shared.showAdIfAvailable()
    }

    public func showRewardedAd(onReward: @escaping () -> Void) {
        RewardedAdManager.shared.show(onReward: onReward)
    }

    public func showPrivacyOptions() { ConsentManager.shared.presentPrivacyOptions() }

    private func startAds() {
        TrackingManager.shared.startAds {
            InterstitialAdViewModel.shared.loadInterstitial()
            InterstitialAdViewModel.f_shared.loadInterstitial()
            FrequncyAppOpenAdManager.shared.loadAd()
            RewardedAdManager.shared.load()
            AppOpenAdViewModel.shared.configureAndLoad()
        }
    }
}
