import Foundation
import GoogleMobileAds
import UIKit

@MainActor
final class FrequncyAppOpenAdManager: NSObject, FullScreenContentDelegate {
    static let shared = FrequncyAppOpenAdManager()

    private var appOpenAd: CachedAd<AppOpenAd>?
    private var presentedAd: AppOpenAd?
    private var presentation: FullscreenOpportunity?
    private var isLoadingAd = false
    private var loadGeneration = 0
    private var yandexWarmTask: Task<Void, Never>?
    private var nextYandexLoadAt: ContinuousClock.Instant?
    private var nextGoogleLoadAt: ContinuousClock.Instant?

    private override init() {
        super.init()
    }

    var cacheAge: TimeInterval? { appOpenAd?.age }
    var retryEligible: Bool {
        let deadline = TrackingManager.shared.shouldUseYandexAds ? nextYandexLoadAt : nextGoogleLoadAt
        return !isLoadingAd && presentedAd == nil && yandexWarmTask == nil && (deadline.map { $0 <= .now } ?? true)
    }

    func loadAd() {
        guard AdDemand.shared.isArmed(.frequencyAppOpen),
              AdLoadPolicy.permitsFullscreenLoad(.frequencyAppOpen) else { return }
        if TrackingManager.shared.shouldUseYandexAds {
            loadYandexAd()
            return
        }
        guard TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              !AdsId.shared.FREQUENCY_APP_OPEN_ID.isEmpty,
              !AdFlowEntitlement.shared.hasActiveSubscription,
              retryEligible, cacheStatus(appOpenAd, lifetime: AdCacheLifetime.appOpen) != .fresh else { return }
        AdDiagnostics.discard(appOpenAd, reason: .expiredTTL)
        appOpenAd = nil

        isLoadingAd = true
        loadGeneration += 1
        let generation = loadGeneration
        let unitID = AdsId.shared.FREQUENCY_APP_OPEN_ID

        Task { @MainActor in
            guard loadGeneration == generation else { return }
            guard AdLoadPolicy.permitsFullscreenLoad(.frequencyAppOpen) else {
                isLoadingAd = false
                AdDemand.shared.warm(.frequencyAppOpen)
                return
            }
            let trace = AdDiagnostics.begin(.frequencyAppOpen, provider: .google)
            do {
                let request = AdRequestHelper.createRequest()
                AdDiagnostics.googleRequest(format: "FrequencyAppOpen", adUnitID: unitID)
                let ad = try await AppOpenAd.load(with: unitID, request: request)
                guard loadGeneration == generation else { trace?.discard(.superseded); return }
                isLoadingAd = false
                nextGoogleLoadAt = nil
                AdDiagnostics.filled(trace, creative: ad, response: ad.responseInfo)
                appOpenAd = CachedAd(ad)
                ad.fullScreenContentDelegate = self
                AdDiagnostics.logLoaded(ad.responseInfo, format: "FrequencyAppOpen")
            } catch {
                guard loadGeneration == generation else { trace?.discard(.superseded); return }
                trace?.loadFailed(error)
                isLoadingAd = false
                nextGoogleLoadAt = ContinuousClock.now.advanced(by: .seconds(AdLoadPolicy.delayAfterFailure(error: error, failureCount: 1)))
                AdDiagnostics.logFailure(error, format: "FrequencyAppOpen")
            }
        }
    }

    func showAdIfAvailable() {
        let useYandex = TrackingManager.shared.shouldUseYandexAds
        let coordinator = FullscreenCoordinator.shared
        let opportunity = coordinator.makeOpportunity(placement: .frequencyAppOpen) { [weak self] outcome in
            guard let self else { return }
            if self.presentation?.isPending == false {
                self.presentation = nil
                self.presentedAd = nil
            }
            switch outcome {
            case .dismissed:
                if useYandex {
                    self.scheduleYandexWarmLoad(after: .seconds(5), retryOnFailure: true)
                } else {
                    AdDemand.shared.warm(.frequencyAppOpen)
                }
            case .failed where useYandex:
                self.scheduleYandexWarmLoad(after: .seconds(30), retryOnFailure: false)
            default: break
            }
        }
        guard opportunity.isPending else { return }
        if let reason = AdFrequencyGovernor.shared.block(for: .frequencyAppOpen) {
            coordinator.resolve(opportunity, .skipped(.policy(reason)))
            return
        }
        guard TrackingManager.shared.isAdServingAllowed, TrackingManager.shared.isAdsSDKReady,
              !AdFlowEntitlement.shared.hasActiveSubscription else {
            coordinator.resolve(opportunity, .skipped(.ineligible))
            return
        }

        if useYandex {
            let manager = YandexFullscreenAdManager.shared
            let status = manager.appOpenCacheStatus(slot: .frequencyAppOpen)
            manager.showAppOpen(slot: .frequencyAppOpen, opportunity: opportunity)
            if status != .fresh { loadYandexAd() }
            return
        }

        let status = cacheStatus(appOpenAd, lifetime: AdCacheLifetime.appOpen)
        if status == .expired {
            AdDiagnostics.discard(appOpenAd, reason: .expiredTTL)
            appOpenAd = nil
        }
        guard let ad = appOpenAd?.creative else {
            coordinator.resolve(opportunity, .skipped(status == .expired ? .expired : .unavailable))
            loadAd()
            return
        }
        guard let presenter = coordinator.reserve(opportunity, creative: ad) else { return }
        appOpenAd = nil
        presentedAd = ad
        presentation = opportunity
        ad.present(from: presenter)
    }

    private var canLoadYandex: Bool {
        let tracking = TrackingManager.shared
        return tracking.shouldUseYandexAds && tracking.isAdsSDKReady && tracking.isAdServingAllowed &&
            !AdFlowEntitlement.shared.hasActiveSubscription && !AdsId.shared.YANDEX_FREQUENCY_APP_OPEN_ID.isEmpty
    }

    private func loadYandexAd(retryOnFailure: Bool = true) {
        guard canLoadYandex, AdDemand.shared.isArmed(.frequencyAppOpen),
              AdLoadPolicy.permitsFullscreenLoad(.frequencyAppOpen), !isLoadingAd, yandexWarmTask == nil else { return }
        if let nextYandexLoadAt, ContinuousClock.now < nextYandexLoadAt { return }
        let manager = YandexFullscreenAdManager.shared
        guard !manager.hasLoadedAppOpen(slot: .frequencyAppOpen),
              !manager.isPresentingAppOpen(slot: .frequencyAppOpen) else { return }

        isLoadingAd = true
        loadGeneration += 1
        let generation = loadGeneration
        manager.loadAppOpen(slot: .frequencyAppOpen, unitID: AdsId.shared.YANDEX_FREQUENCY_APP_OPEN_ID) { [weak self] loaded in
            guard let self, self.loadGeneration == generation else { return }
            self.isLoadingAd = false
            if loaded {
                self.nextYandexLoadAt = nil
            } else if retryOnFailure {
                self.scheduleYandexWarmLoad(after: .seconds(30), retryOnFailure: false)
            } else {
                self.nextYandexLoadAt = ContinuousClock.now.advanced(by: .seconds(60))
            }
        }
    }

    private func scheduleYandexWarmLoad(after delay: Duration, retryOnFailure: Bool) {
        guard canLoadYandex, yandexWarmTask == nil,
              AdFrequencyGovernor.shared.block(for: .frequencyAppOpen) != .frequencyCapped else { return }
        let deadline = ContinuousClock.now.advanced(by: delay)
        nextYandexLoadAt = deadline
        yandexWarmTask = Task { @MainActor [weak self] in
            do {
                try await ContinuousClock().sleep(until: deadline)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.yandexWarmTask = nil
            if AdFrequencyGovernor.shared.block(for: .frequencyAppOpen) == .cooldownActive {
                AdDemand.shared.warm(.frequencyAppOpen)
            } else {
                self.loadYandexAd(retryOnFailure: retryOnFailure)
            }
        }
    }

    func invalidateCachedAd() {
        loadGeneration += 1
        AdDiagnostics.discard(appOpenAd, reason: .consentOrEntitlementChanged)
        appOpenAd = nil
        isLoadingAd = false
        yandexWarmTask?.cancel()
        yandexWarmTask = nil
        nextYandexLoadAt = nil
        nextGoogleLoadAt = nil
    }

    func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.onMain { AdDiagnostics.presented(ad as AnyObject) }
        AdDiagnostics.event("Google", "will present format=FrequencyAppOpen")
    }

    func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.onMain { AdDiagnostics.confirmed(ad as AnyObject) }
        AdDiagnostics.event("Google", "impression format=FrequencyAppOpen")
    }

    func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "click format=FrequencyAppOpen")
    }

    func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.onMain { AdDiagnostics.paid(ad as AnyObject, value: value) }
        AdDiagnostics.logPaidEvent(value, format: "FrequencyAppOpen")
    }

    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        guard (ad as AnyObject) === presentedAd, let presentation else { return }
        AdDiagnostics.event("Google", "dismissed format=FrequencyAppOpen")
        FullscreenCoordinator.shared.resolve(presentation, .dismissed)
    }

    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        guard (ad as AnyObject) === presentedAd, let presentation else { return }
        AdDiagnostics.error(provider: "Google", format: "FrequencyAppOpen", action: "presentation", error: error)
        FullscreenCoordinator.shared.resolve(presentation, .failed(error))
    }
}
