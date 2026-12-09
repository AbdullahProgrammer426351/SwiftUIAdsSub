#if os(iOS)
import Foundation
import GoogleMobileAds
import UIKit

@MainActor
final class RewardedAdManager: NSObject, FullScreenContentDelegate {
    static let shared = RewardedAdManager()

    private var rewardedAd: CachedAd<RewardedAd>?
    private var presentedAd: RewardedAd?
    private var presentation: FullscreenOpportunity?
    private var pending: (opportunity: FullscreenOpportunity, delivery: RewardDelivery)?
    private var isLoading = false
    private var loadGeneration = 0

    private override init() {
        super.init()
    }

    var cacheAge: TimeInterval? { rewardedAd?.age }
    private var nextLoadAt: ContinuousClock.Instant?
    var retryEligible: Bool { !isLoading && presentedAd == nil && (nextLoadAt.map { $0 <= .now } ?? true) }

    func load(onDemand: Bool = false) {
        Task { @MainActor in
            guard AdDemand.shared.launchFinished, (onDemand || AdDemand.shared.isArmed(.rewarded)),
                  AdLoadPolicy.permitsFullscreenLoad(.rewarded) else { return }
            if TrackingManager.shared.shouldUseYandexAds {
                YandexRewardedAds.shared.load()
                return
            }
            guard TrackingManager.shared.isAdServingAllowed,
                  TrackingManager.shared.isAdsSDKReady,
                  TrackingManager.shared.shouldUseGoogleAds else { return }
            guard !AdsId.shared.REWARDED_ID.isEmpty else {
                print("🚫 Rewarded ad disabled via Remote Config")
                return
            }
            discardExpiredAd()
            guard !AdFlowEntitlement.shared.hasActiveSubscription, !isLoading, presentedAd == nil, rewardedAd == nil else { return }
            guard retryEligible else {
                rewardedLoadFinished(.skipped(.policy(.cooldownActive)))
                return
            }

            isLoading = true
            loadGeneration += 1
            let generation = loadGeneration
            let unitID = AdsId.shared.REWARDED_ID
            AdDiagnostics.googleRequest(format: "Rewarded", adUnitID: unitID)
            let trace = AdDiagnostics.begin(.rewarded, provider: .google)
            do {
                let ad = try await RewardedAd.load(with: unitID, request: AdRequestHelper.createRequest())
                guard loadGeneration == generation else { trace?.discard(.superseded); return }
                isLoading = false
                nextLoadAt = nil
                AdDiagnostics.filled(trace, creative: ad, response: ad.responseInfo)
                rewardedAd = CachedAd(ad)
                ad.fullScreenContentDelegate = self
                AdDiagnostics.logLoaded(ad.responseInfo, format: "Rewarded")
                rewardedLoadFinished()
            } catch {
                trace?.loadFailed(error)
                guard loadGeneration == generation else { return }
                isLoading = false
                nextLoadAt = ContinuousClock.now.advanced(by: .seconds(AdLoadPolicy.delayAfterFailure(error: error, failureCount: 1)))
                rewardedLoadFinished(.failed(error))
                AdDiagnostics.logFailure(error, format: "Rewarded")
            }
        }
    }

    func show(onReward: @escaping () -> Void) {
        if !AdDemand.shared.launchFinished, !AppOpenAdViewModel.shared.isShowingAd {
            AppOpenAdViewModel.shared.endLaunchOpportunity()
        }
        let useYandex = TrackingManager.shared.shouldUseYandexAds
        let delivery = RewardDelivery(onReward)
        let coordinator = FullscreenCoordinator.shared
        let status = currentCacheStatus
        let opportunity = coordinator.makeOpportunity(placement: .rewarded, timeout: status == .missing ? 4 : nil) { [weak self] outcome in
            if self?.pending?.opportunity.isPending == false { self?.pending = nil }
            let finishedGooglePresentation = self?.presentation?.isPending == false
            if finishedGooglePresentation {
                self?.presentation = nil
                self?.presentedAd = nil
            }
            switch outcome {
            case .dismissed:
                // Some mediation adapters deliver the reward after dismissal.
                AdDemand.shared.warm(.rewarded)
            case .failed:
                delivery.discard()
                if finishedGooglePresentation || useYandex { AdDemand.shared.warm(.rewarded) }
            default:
                delivery.discard()
            }
        }
        guard opportunity.isPending else { return }
        if let reason = AdFrequencyGovernor.shared.block(for: .rewarded) {
            coordinator.resolve(opportunity, .skipped(.policy(reason)))
            return
        }
        guard TrackingManager.shared.isAdServingAllowed, TrackingManager.shared.isAdsSDKReady,
              !AdFlowEntitlement.shared.hasActiveSubscription, AdLoadPolicy.isConfigured(.rewarded) else {
            coordinator.resolve(opportunity, .skipped(.ineligible))
            return
        }
        guard pending == nil else {
            coordinator.resolve(opportunity, .skipped(.busy))
            return
        }
        switch status {
        case .expired:
            discardExpiredAd()
            coordinator.resolve(opportunity, .skipped(.expired))
            load(onDemand: true)
        case .missing:
            pending = (opportunity, delivery)
            load(onDemand: true)
        case .fresh:
            present(opportunity, delivery: delivery)
        }
    }

    func rewardedLoadFinished(_ failure: FullscreenOutcome? = nil) {
        guard let pending, pending.opportunity.isPending else { return }
        self.pending = nil
        if let failure {
            FullscreenCoordinator.shared.resolve(pending.opportunity, failure)
        } else {
            present(pending.opportunity, delivery: pending.delivery)
        }
    }

    private func present(_ opportunity: FullscreenOpportunity, delivery: RewardDelivery) {
        let coordinator = FullscreenCoordinator.shared
        guard TrackingManager.shared.isAdServingAllowed, !AdFlowEntitlement.shared.hasActiveSubscription else {
            coordinator.resolve(opportunity, .skipped(.ineligible))
            return
        }
        if TrackingManager.shared.shouldUseYandexAds {
            YandexRewardedAds.shared.show(opportunity: opportunity, delivery: delivery)
            return
        }
        let status = currentCacheStatus
        discardExpiredAd()
        guard let ad = rewardedAd?.creative else {
            coordinator.resolve(opportunity, .skipped(status == .expired ? .expired : .unavailable))
            return
        }
        guard let presenter = coordinator.reserve(opportunity, creative: ad) else { return }
        rewardedAd = nil
        presentedAd = ad
        presentation = opportunity
        ad.present(from: presenter) {
            Task { @MainActor in delivery.grant() }
        }
    }

    private var currentCacheStatus: AdCacheStatus {
        TrackingManager.shared.shouldUseYandexAds
            ? YandexRewardedAds.shared.currentCacheStatus
            : cacheStatus(rewardedAd, lifetime: AdCacheLifetime.standard)
    }

    func refreshExpiredAd() {
        if currentCacheStatus == .expired {
            discardExpiredAd()
            AdDemand.shared.warm(.rewarded)
        }
    }

    func discardExpiredAd() {
        if TrackingManager.shared.shouldUseYandexAds {
            YandexRewardedAds.shared.discardExpiredAd()
        } else if cacheStatus(rewardedAd, lifetime: AdCacheLifetime.standard) == .expired {
            AdDiagnostics.discard(rewardedAd, reason: .expiredTTL)
            rewardedAd = nil
        }
    }

    @MainActor
    func invalidateCachedAd() {
        YandexRewardedAds.shared.invalidate()
        loadGeneration += 1
        rewardedLoadFinished(.skipped(.ineligible))
        nextLoadAt = nil
        AdDiagnostics.discard(rewardedAd, reason: .consentOrEntitlementChanged)
        rewardedAd = nil
        isLoading = false
    }

    func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.onMain { AdDiagnostics.presented(ad as AnyObject) }
        AdDiagnostics.event("Google", "will present format=Rewarded")
    }

    func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.onMain { AdDiagnostics.confirmed(ad as AnyObject) }
        AdDiagnostics.event("Google", "impression format=Rewarded")
    }

    func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "click format=Rewarded")
    }

    func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.onMain { AdDiagnostics.paid(ad as AnyObject, value: value) }
        AdDiagnostics.logPaidEvent(value, format: "Rewarded")
    }

    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        guard (ad as AnyObject) === presentedAd, let presentation else { return }
        AdDiagnostics.event("Google", "dismissed format=Rewarded")
        FullscreenCoordinator.shared.resolve(presentation, .dismissed)
    }

    func ad(
        _ ad: FullScreenPresentingAd,
        didFailToPresentFullScreenContentWithError error: Error
    ) {
        guard (ad as AnyObject) === presentedAd, let presentation else { return }
        AdDiagnostics.error(provider: "Google", format: "Rewarded", action: "presentation", error: error)
        FullscreenCoordinator.shared.resolve(presentation, .failed(error))
    }
}
#endif
