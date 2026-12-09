#if os(iOS)
import UIKit
import YandexMobileAds

@MainActor
final class YandexFullscreenAdManager: NSObject, InterstitialAdDelegate, AppOpenAdDelegate {
    static let shared = YandexFullscreenAdManager()
    enum Slot: String, Hashable, CaseIterable {
        case interstitial, frequencyInterstitial, splashAppOpen, frequencyAppOpen
        var placement: AdPlacement {
            switch self {
            case .interstitial: return .interstitial
            case .frequencyInterstitial: return .frequencyInterstitial
            case .splashAppOpen: return .splashAppOpen
            case .frequencyAppOpen: return .frequencyAppOpen
            }
        }
    }

    var cacheAges: [AdPlacement: [TimeInterval]] {
        var ages: [AdPlacement: [TimeInterval]] = [:]
        for (slot, cache) in interstitialAds { ages[slot.placement] = [cache.age] }
        for (slot, cache) in appOpenAds { ages[slot.placement] = [cache.age] }
        return ages
    }

    func retryEligible(_ placement: AdPlacement) -> Bool {
        !interstitialLoaders.keys.contains { $0.placement == placement } &&
            !appOpenLoaders.keys.contains { $0.placement == placement } &&
            !nextInterstitialLoadAt.contains { $0.key.placement == placement && $0.value > .now }
    }

    private var loadTraces: [Slot: AdRequestTrace] = [:]
    private var nextInterstitialLoadAt: [Slot: ContinuousClock.Instant] = [:]

    private var interstitialLoaders: [Slot: InterstitialAdLoader] = [:]
    private var interstitialAds: [Slot: CachedAd<YandexMobileAds.InterstitialAd>] = [:]
    // Keep a strong reference while an ad is on screen. The SDK delegate is the
    // only reliable point at which navigation continuations may be released.
    private var presentedInterstitialAds: [Slot: YandexMobileAds.InterstitialAd] = [:]
    private var appOpenLoaders: [Slot: AppOpenAdLoader] = [:]
    private var appOpenAds: [Slot: CachedAd<YandexMobileAds.AppOpenAd>] = [:]
    // Same as interstitials: the presented ad must outlive the show call,
    // otherwise the dismiss delegate never fires and continuations hang.
    private var presentedAppOpenAds: [Slot: YandexMobileAds.AppOpenAd] = [:]
    private var interstitialLoadCompletions: [Slot: [(Bool) -> Void]] = [:]
    private var appOpenLoadCompletions: [Slot: [(Bool) -> Void]] = [:]
    private var interstitialOpportunity: FullscreenOpportunity?
    private var appOpenOpportunity: FullscreenOpportunity?
    private var showingInterstitialSlot: Slot?
    private var showingAppOpenSlot: Slot?
    private var loadGeneration = 0

    func loadInterstitial(slot: Slot, unitID: String, completion: ((Bool) -> Void)? = nil) {
        if let completion {
            interstitialLoadCompletions[slot, default: []].append(completion)
        }
        if interstitialCacheStatus(slot: slot) == .expired {
            AdDiagnostics.discard(interstitialAds[slot], reason: .expiredTTL)
            interstitialAds[slot] = nil
        }
        if interstitialAds[slot] != nil {
            resolveInterstitialLoad(for: slot, success: true)
            return
        }
        guard canRequest, !unitID.isEmpty else {
            AdDiagnostics.event("Yandex", "load skipped format=\(slot), servingAllowed=\(TrackingManager.shared.isAdServingAllowed), sdkReady=\(TrackingManager.shared.isAdsSDKReady), selected=\(TrackingManager.shared.shouldUseYandexAds), unitIDPresent=\(!unitID.isEmpty), alreadyLoaded=\(interstitialAds[slot] != nil)")
            resolveInterstitialLoad(for: slot, success: false)
            return
        }
        // A request is already in flight. Its completion will resolve all callers.
        guard interstitialLoaders[slot] == nil else { return }
        guard retryEligible(slot.placement), AdLoadPolicy.permitsFullscreenLoad(slot.placement) else {
            resolveInterstitialLoad(for: slot, success: false)
            return
        }
        loadTraces[slot] = AdDiagnostics.begin(slot.placement, provider: .yandex)
        AdDiagnostics.request(provider: "Yandex", format: "\(slot)", idMode: unitID.hasPrefix("demo-") ? "demo" : "production")
        let loader = InterstitialAdLoader()
        let generation = loadGeneration
        interstitialLoaders[slot] = loader
        loader.loadAd(with: AdRequest(adUnitID: unitID)) { [weak self, weak loader] ad, error in
            guard let self, let loader, self.loadGeneration == generation,
                  self.interstitialLoaders[slot] === loader else { return }
            self.interstitialLoaders[slot] = nil
            let trace = self.loadTraces.removeValue(forKey: slot)
            if let error {
                trace?.loadFailed(error)
                self.nextInterstitialLoadAt[slot] = ContinuousClock.now.advanced(by: .seconds(AdLoadPolicy.baseFailureDelay))
                AdDiagnostics.error(provider: "Yandex", format: "\(slot)", action: "load", error: error)
                self.resolveInterstitialLoad(for: slot, success: false)
                return
            }
            guard self.canRequest else {
                self.resolveInterstitialLoad(for: slot, success: false)
                return
            }
            if let ad { AdDiagnostics.filled(trace, creative: ad) }
            else { trace?.discard(.unavailable) }
            self.nextInterstitialLoadAt[slot] = nil
            self.interstitialAds[slot] = ad.map { CachedAd($0) }
            ad?.delegate = self
            AdDiagnostics.event("Yandex", "loaded format=\(slot)")
            self.resolveInterstitialLoad(for: slot, success: ad != nil)
        }
    }

    @discardableResult
    func showInterstitial(slot: Slot, opportunity: FullscreenOpportunity) -> Bool {
        let coordinator = FullscreenCoordinator.shared
        guard canRequest else {
            coordinator.resolve(opportunity, .skipped(.ineligible))
            return false
        }
        let status = interstitialCacheStatus(slot: slot)
        if status == .expired {
            AdDiagnostics.discard(interstitialAds[slot], reason: .expiredTTL)
            interstitialAds[slot] = nil
        }
        guard let ad = interstitialAds[slot]?.creative else {
            coordinator.resolve(opportunity, .skipped(status == .expired ? .expired : .unavailable))
            return false
        }
        guard let presenter = coordinator.reserve(opportunity, creative: ad) else { return false }
        interstitialOpportunity = opportunity
        interstitialAds[slot] = nil
        presentedInterstitialAds[slot] = ad
        showingInterstitialSlot = slot
        opportunity.releasePresentation = { [weak self] in
            self?.showingInterstitialSlot = nil
            self?.presentedInterstitialAds[slot] = nil
            self?.interstitialOpportunity = nil
        }
        ad.show(from: presenter)
        return true
    }

    func loadAppOpen(slot: Slot, unitID: String, completion: ((Bool) -> Void)? = nil) {
        if let completion {
            appOpenLoadCompletions[slot, default: []].append(completion)
        }
        if appOpenCacheStatus(slot: slot) == .expired {
            AdDiagnostics.discard(appOpenAds[slot], reason: .expiredTTL)
            appOpenAds[slot] = nil
        }
        if appOpenAds[slot] != nil {
            resolveAppOpenLoad(for: slot, success: true)
            return
        }
        guard canRequest, !unitID.isEmpty else {
            AdDiagnostics.event("Yandex", "load skipped format=\(slot), servingAllowed=\(TrackingManager.shared.isAdServingAllowed), sdkReady=\(TrackingManager.shared.isAdsSDKReady), selected=\(TrackingManager.shared.shouldUseYandexAds), unitIDPresent=\(!unitID.isEmpty), alreadyLoaded=\(appOpenAds[slot] != nil)")
            resolveAppOpenLoad(for: slot, success: false)
            return
        }
        // A request is already in flight. Its completion will resolve all callers.
        guard appOpenLoaders[slot] == nil else { return }
        guard AdLoadPolicy.permitsFullscreenLoad(slot.placement) else {
            resolveAppOpenLoad(for: slot, success: false)
            return
        }
        loadTraces[slot] = AdDiagnostics.begin(slot.placement, provider: .yandex)
        AdDiagnostics.event("AppOpen", "eligible format=\(slot), provider=Yandex")
        AdDiagnostics.request(provider: "Yandex", format: "\(slot)", idMode: unitID.hasPrefix("demo-") ? "demo" : "production")
        let loader = AppOpenAdLoader()
        let generation = loadGeneration
        appOpenLoaders[slot] = loader
        loader.loadAd(with: AdRequest(adUnitID: unitID)) { [weak self, weak loader] ad, error in
            guard let self, let loader, self.loadGeneration == generation,
                  self.appOpenLoaders[slot] === loader else { return }
            self.appOpenLoaders[slot] = nil
            let trace = self.loadTraces.removeValue(forKey: slot)
            if let error {
                trace?.loadFailed(error)
                AdDiagnostics.error(provider: "Yandex", format: "\(slot)", action: "load", error: error)
                self.resolveAppOpenLoad(for: slot, success: false)
                return
            }
            guard self.canRequest else {
                self.resolveAppOpenLoad(for: slot, success: false)
                return
            }
            if let ad { AdDiagnostics.filled(trace, creative: ad) }
            else { trace?.discard(.unavailable) }
            self.appOpenAds[slot] = ad.map { CachedAd($0) }
            ad?.delegate = self
            AdDiagnostics.event("Yandex", "loaded format=\(slot)")
            self.resolveAppOpenLoad(for: slot, success: ad != nil)
        }
    }

    func interstitialCacheStatus(slot: Slot) -> AdCacheStatus {
        cacheStatus(interstitialAds[slot], lifetime: AdCacheLifetime.standard)
    }

    func appOpenCacheStatus(slot: Slot) -> AdCacheStatus {
        cacheStatus(appOpenAds[slot], lifetime: AdCacheLifetime.appOpen)
    }

    func discardExpiredInterstitial(slot: Slot) {
        if interstitialCacheStatus(slot: slot) == .expired {
            AdDiagnostics.discard(interstitialAds[slot], reason: .expiredTTL)
            interstitialAds[slot] = nil
        }
    }

    func hasLoadedAppOpen(slot: Slot) -> Bool { appOpenCacheStatus(slot: slot) == .fresh }
    func isPresentingAppOpen(slot: Slot) -> Bool { showingAppOpenSlot == slot }

    @discardableResult
    func showAppOpen(slot: Slot, opportunity: FullscreenOpportunity) -> Bool {
        let coordinator = FullscreenCoordinator.shared
        guard canRequest else {
            coordinator.resolve(opportunity, .skipped(.ineligible))
            return false
        }
        let status = appOpenCacheStatus(slot: slot)
        if status == .expired {
            AdDiagnostics.discard(appOpenAds[slot], reason: .expiredTTL)
            appOpenAds[slot] = nil
        }
        guard let ad = appOpenAds[slot]?.creative else {
            coordinator.resolve(opportunity, .skipped(status == .expired ? .expired : .unavailable))
            return false
        }
        guard let presenter = coordinator.reserve(opportunity, creative: ad) else { return false }
        appOpenOpportunity = opportunity
        appOpenAds[slot] = nil
        presentedAppOpenAds[slot] = ad
        showingAppOpenSlot = slot
        opportunity.releasePresentation = { [weak self] in
            self?.showingAppOpenSlot = nil
            self?.presentedAppOpenAds[slot] = nil
            self?.appOpenOpportunity = nil
        }
        ad.show(from: presenter)
        return true
    }

    func interstitialAd(_ ad: YandexMobileAds.InterstitialAd, didFailToShow error: Error) { AdDiagnostics.error(provider: "Yandex", format: "interstitial", action: "presentation", error: error); finishInterstitial(ad, outcome: .failed(error)) }
    func interstitialAdDidShow(_ ad: YandexMobileAds.InterstitialAd) { AdDiagnostics.presented(ad) }
    func interstitialAdDidDismiss(_ ad: YandexMobileAds.InterstitialAd) { finishInterstitial(ad, outcome: .dismissed) }
    func interstitialAdDidClick(_ ad: YandexMobileAds.InterstitialAd) {}
    func interstitialAd(_ ad: YandexMobileAds.InterstitialAd, didTrackImpression impressionData: (any ImpressionData)?) { AdDiagnostics.yandexImpression(ad, data: impressionData) }
    func appOpenAd(_ ad: YandexMobileAds.AppOpenAd, didFailToShow error: Error) { AdDiagnostics.error(provider: "Yandex", format: "appOpen", action: "presentation", error: error); finishAppOpen(ad, outcome: .failed(error)) }
    func appOpenAdDidShow(_ ad: YandexMobileAds.AppOpenAd) { AdDiagnostics.presented(ad) }
    func appOpenAdDidDismiss(_ ad: YandexMobileAds.AppOpenAd) { finishAppOpen(ad, outcome: .dismissed) }
    func appOpenAdDidClick(_ ad: YandexMobileAds.AppOpenAd) {}
    func appOpenAd(_ ad: YandexMobileAds.AppOpenAd, didTrackImpression impressionData: (any ImpressionData)?) { AdDiagnostics.yandexImpression(ad, data: impressionData) }

    private var canRequest: Bool {
        TrackingManager.shared.isAdServingAllowed && TrackingManager.shared.isAdsSDKReady &&
            TrackingManager.shared.shouldUseYandexAds && !AdFlowEntitlement.shared.hasActiveSubscription
    }

    func discardAppOpen(slot: Slot, reason: AdTelemetryEvent.DiscardReason = .superseded) {
        AdDiagnostics.discard(appOpenAds[slot], reason: reason)
        loadTraces.removeValue(forKey: slot)?.discard(reason)
        appOpenAds[slot] = nil
        appOpenLoaders.removeValue(forKey: slot)?.cancelLoading()
        resolveAppOpenLoad(for: slot, success: false)
    }

    func invalidateAll() {
        loadGeneration += 1
        loadTraces.values.forEach { $0.discard(.consentOrEntitlementChanged) }
        loadTraces.removeAll()
        nextInterstitialLoadAt.removeAll()
        interstitialAds.values.forEach { AdDiagnostics.discard($0, reason: .consentOrEntitlementChanged) }
        appOpenAds.values.forEach { AdDiagnostics.discard($0, reason: .consentOrEntitlementChanged) }
        interstitialAds.removeAll()
        appOpenAds.removeAll()
        interstitialLoaders.values.forEach { $0.cancelLoading() }
        appOpenLoaders.values.forEach { $0.cancelLoading() }
        interstitialLoaders.removeAll()
        appOpenLoaders.removeAll()
        let interstitialCompletions = interstitialLoadCompletions.values.flatMap { $0 }
        let appOpenCompletions = appOpenLoadCompletions.values.flatMap { $0 }
        interstitialLoadCompletions.removeAll()
        appOpenLoadCompletions.removeAll()
        interstitialCompletions.forEach { $0(false) }
        appOpenCompletions.forEach { $0(false) }
    }

    private func resolveInterstitialLoad(for slot: Slot, success: Bool) {
        let completions = interstitialLoadCompletions.removeValue(forKey: slot) ?? []
        completions.forEach { $0(success) }
    }

    private func resolveAppOpenLoad(for slot: Slot, success: Bool) {
        let completions = appOpenLoadCompletions.removeValue(forKey: slot) ?? []
        completions.forEach { $0(success) }
    }
    private func finishInterstitial(_ ad: YandexMobileAds.InterstitialAd, outcome: FullscreenOutcome) {
        guard let slot = showingInterstitialSlot, presentedInterstitialAds[slot] === ad,
              let opportunity = interstitialOpportunity else { return }
        FullscreenCoordinator.shared.resolve(opportunity, outcome)
    }

    private func finishAppOpen(_ ad: YandexMobileAds.AppOpenAd, outcome: FullscreenOutcome) {
        guard let slot = showingAppOpenSlot, presentedAppOpenAds[slot] === ad,
              let opportunity = appOpenOpportunity else { return }
        FullscreenCoordinator.shared.resolve(opportunity, outcome)
    }
}
#endif
