import Combine
import FirebaseCore
import Foundation
import UIKit

@MainActor
public final class Monetization {
    public let subscriptions: SubscriptionStore
    private var entitlementObserver: AnyCancellable?
    private var consentObserver: AnyCancellable?
    private var didStart = false

    public init(ads: AdSettings, productIDs: [String]) {
        AdSettings.current = ads
        AdFrequencyGovernor.shared.policy = ads.frequencyPolicy
        AdDiagnostics.telemetrySink = ads.telemetrySink
        _ = AdDemand.shared
        subscriptions = SubscriptionStore(productIDs: productIDs)
        RegionDetectionManager.shared.selectProviderAtLaunch()
        entitlementObserver = subscriptions.$activeProductIDs.sink { ids in
            let hasSubscription = !ids.isEmpty
            guard AdFlowEntitlement.shared.hasActiveSubscription != hasSubscription else { return }
            AdFlowEntitlement.shared.hasActiveSubscription = hasSubscription
            if hasSubscription { AdCacheInvalidator.invalidateAll() }
            else { AdDemand.shared.warmReachablePlacements() }
        }
    }

    public var usesAdsInsteadOfSubscription: Bool {
        AdSettings.current.russianMarketUsesAdsInsteadOfSubscription && TrackingManager.shared.shouldUseYandexAds
    }
    public var hasPremiumAccess: Bool { subscriptions.hasActiveSubscription || usesAdsInsteadOfSubscription }
    public var isPrivacyOptionsRequired: Bool { ConsentManager.shared.isPrivacyOptionsRequired }
    /// True once UMP/ATT and ad SDK initialization have finished and the splash window has opened.
    public var isReadyForSplashPresentation: Bool { AdDemand.shared.isReadyForSplashPresentation }

    /// Waits for consent, ATT, and SDK initialization before a bounded splash attempt.
    public func waitUntilConsentAndSDKReady(timeout: TimeInterval = 10) async -> Bool {
        await AdDemand.shared.waitUntilSplashReady(timeout: timeout)
    }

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
        let scene = FullscreenCoordinator.unambiguousActiveWindow?.windowScene
        let eligibleReturn = AdDemand.shared.consumeForeground(scene)
        await subscriptions.refreshEntitlements()
        TrackingManager.shared.refreshATTOnActivation()
        AppOpenAdViewModel.shared.discardExpiredAd()
        InterstitialAdViewModel.shared.refreshExpiredAd()
        InterstitialAdViewModel.f_shared.refreshExpiredAd()
        RewardedAdManager.shared.refreshExpiredAd()
        NativeAdPool.shared.pruneStaleStates()
        if eligibleReturn, let scene,
           FullscreenCoordinator.unambiguousActiveWindow?.windowScene === scene,
           AdDemand.shared.launchFinished, !subscriptions.hasActiveSubscription {
            FrequncyAppOpenAdManager.shared.showAdIfAvailable()
        } else if AdDemand.shared.launchFinished {
            AdDiagnostics.opportunityDiscarded(.frequencyAppOpen, reason: scene == nil ? .noActiveScene : .insufficientBackgroundTime)
        }
        AdDemand.shared.warmReachablePlacements()
    }

    /// Optional for hosts with custom scene lifecycle wiring. UIKit scene notifications are observed automatically.
    public func sceneDidEnterBackground(_ scene: UIWindowScene) {
        AdDemand.shared.noteBackground(scene)
    }

    /// Call when the host leaves its launch screen, including launches that omit a splash ad.
    public func completeLaunch() { AppOpenAdViewModel.shared.endLaunchOpportunity() }

    public func setInterstitialPlacementActive(_ active: Bool, frequency: Bool = false, placementID: String = "default") {
        AdDemand.shared.setActive(active, placement: frequency ? .frequencyInterstitial : .interstitial, identifier: placementID)
    }

    public func prepareRewarded(placementID: String = "default") {
        setRewardedPlacementActive(true, placementID: placementID)
    }

    public func setRewardedPlacementActive(_ active: Bool, placementID: String = "default") {
        AdDemand.shared.setActive(active, placement: .rewarded, identifier: placementID)
    }

    public func setAdTelemetrySink(_ sink: (@MainActor (AdTelemetryEvent) -> Void)?) {
        AdDiagnostics.telemetrySink = sink
    }

    public func debugStateSnapshot() -> AdDebugStateSnapshot {
        let tracking = TrackingManager.shared
        var ages = tracking.shouldUseYandexAds ? YandexFullscreenAdManager.shared.cacheAges : [:]
        func put(_ placement: AdPlacement, _ age: TimeInterval?) {
            if let age { ages[placement, default: []].append(age) }
        }
        put(.splashAppOpen, AppOpenAdViewModel.shared.cacheAge)
        put(.frequencyAppOpen, FrequncyAppOpenAdManager.shared.cacheAge)
        put(.interstitial, InterstitialAdViewModel.shared.cacheAge)
        put(.frequencyInterstitial, InterstitialAdViewModel.f_shared.cacheAge)
        put(.rewarded, tracking.shouldUseYandexAds ? YandexRewardedAds.shared.cacheAge : RewardedAdManager.shared.cacheAge)
        ages[.native] = NativeAdPool.shared.cacheAges
        let governor = AdFrequencyGovernor.shared
        let fullscreen = AdPlacement.allCases.filter(\.isFullscreen)
        let serving = tracking.isAdsSDKReady && tracking.isAdServingAllowed && !subscriptions.hasActiveSubscription
        let retries: [AdPlacement: Bool] = [
            .splashAppOpen: AppOpenAdViewModel.shared.retryEligible,
            .frequencyAppOpen: FrequncyAppOpenAdManager.shared.retryEligible,
            .interstitial: InterstitialAdViewModel.shared.retryEligible,
            .frequencyInterstitial: InterstitialAdViewModel.f_shared.retryEligible,
            .rewarded: tracking.shouldUseYandexAds ? YandexRewardedAds.shared.retryEligible : RewardedAdManager.shared.retryEligible
        ]
        return .init(cacheAges: ages, activeReservation: FullscreenCoordinator.shared.activePlacement,
                     capCounters: Dictionary(uniqueKeysWithValues: fullscreen.map { ($0, governor.counts(for: $0)) }),
                     retryEligible: Dictionary(uniqueKeysWithValues: fullscreen.map { placement in
                        let armed = placement == .splashAppOpen ? AdDemand.shared.splashAllowed : AdDemand.shared.isArmed(placement)
                        let lifetime = placement == .splashAppOpen || placement == .frequencyAppOpen
                            ? AdCacheLifetime.appOpen : AdCacheLifetime.standard
                        let hasFreshCache = ages[placement]?.contains { $0 < lifetime.adSeconds } == true
                        return (placement, serving && armed && !hasFreshCache &&
                                AdLoadPolicy.isConfigured(placement) && retries[placement] == true &&
                                (!tracking.shouldUseYandexAds || YandexFullscreenAdManager.shared.retryEligible(placement)) &&
                                governor.block(for: placement) == nil)
                     }))
    }

    public func showRewardedAd(onReward: @escaping () -> Void) {
        RewardedAdManager.shared.show(onReward: onReward)
    }

    public func showPrivacyOptions() { ConsentManager.shared.presentPrivacyOptions() }

    private func startAds() {
        TrackingManager.shared.startAds {
            AdDemand.shared.markSplashReady()
            AppOpenAdViewModel.shared.configureAndLoad()
            if AdDemand.shared.launchFinished {
                Task { @MainActor in AdDemand.shared.warmReachablePlacements() }
            }
        }
    }
}
