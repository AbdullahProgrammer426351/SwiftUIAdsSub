import UIKit
import YandexMobileAds

@MainActor
final class YandexRewardedAds: NSObject, RewardedAdDelegate {
    static let shared = YandexRewardedAds()

    private let loader = RewardedAdLoader()
    private var loadTask: Task<Void, Never>?
    private var cachedAd: CachedAd<RewardedAd>?
    private var presentedAd: RewardedAd?
    private var presentation: FullscreenOpportunity?
    private let rewards = NSMapTable<RewardedAd, RewardDelivery>(keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

    private var isEligible: Bool {
        let tracking = TrackingManager.shared
        return tracking.shouldUseYandexAds && tracking.isAdsSDKReady && tracking.isAdServingAllowed
            && !AdFlowEntitlement.shared.hasActiveSubscription
            && !AdsId.shared.YANDEX_REWARDED_ID.isEmpty
    }

    var cacheAge: TimeInterval? { cachedAd?.age }
    private var nextLoadAt: ContinuousClock.Instant?
    var retryEligible: Bool { loadTask == nil && presentedAd == nil && (nextLoadAt.map { $0 <= .now } ?? true) }

    func load() {
        discardExpiredAd()
        guard isEligible, loadTask == nil, cachedAd == nil, presentedAd == nil,
              AdLoadPolicy.permitsFullscreenLoad(.rewarded) else { return }
        guard retryEligible else {
            RewardedAdManager.shared.rewardedLoadFinished(.skipped(.policy(.cooldownActive)))
            return
        }
        let request = AdRequest(adUnitID: AdsId.shared.YANDEX_REWARDED_ID)
        loadTask = Task {
            guard !Task.isCancelled else { return }
            let trace = AdDiagnostics.begin(.rewarded, provider: .yandex)
            do {
                let ad = try await loader.loadAd(with: request)
                guard !Task.isCancelled else { trace?.discard(.superseded); return }
                loadTask = nil
                if isEligible {
                    nextLoadAt = nil
                    AdDiagnostics.filled(trace, creative: ad)
                    cachedAd = CachedAd(ad)
                    RewardedAdManager.shared.rewardedLoadFinished()
                } else {
                    trace?.discard(.consentOrEntitlementChanged)
                    RewardedAdManager.shared.rewardedLoadFinished(.skipped(.ineligible))
                }
            } catch {
                trace?.loadFailed(error)
                guard !Task.isCancelled else { return }
                loadTask = nil
                nextLoadAt = ContinuousClock.now.advanced(by: .seconds(AdLoadPolicy.delayAfterFailure(error: error, failureCount: 1)))
                RewardedAdManager.shared.rewardedLoadFinished(.failed(error))
                AdDiagnostics.error(provider: "Yandex", format: "Rewarded", action: "load", error: error)
            }
        }
    }

    var currentCacheStatus: AdCacheStatus { cacheStatus(cachedAd, lifetime: AdCacheLifetime.standard) }

    func discardExpiredAd() {
        if currentCacheStatus == .expired {
            AdDiagnostics.discard(cachedAd, reason: .expiredTTL)
            cachedAd = nil
        }
    }

    func show(opportunity: FullscreenOpportunity, delivery: RewardDelivery) {
        let coordinator = FullscreenCoordinator.shared
        guard isEligible else {
            coordinator.resolve(opportunity, .skipped(.ineligible))
            return
        }
        let status = currentCacheStatus
        discardExpiredAd()
        guard let ad = cachedAd?.creative else {
            coordinator.resolve(opportunity, .skipped(status == .expired ? .expired : .unavailable))
            load()
            return
        }
        guard let presenter = coordinator.reserve(opportunity, creative: ad) else { return }
        cachedAd = nil
        presentedAd = ad
        presentation = opportunity
        rewards.setObject(delivery, forKey: ad)
        opportunity.releasePresentation = { [weak self] in
            self?.presentedAd = nil
            self?.presentation = nil
        }
        ad.delegate = self
        ad.show(from: presenter)
    }

    func invalidate() {
        loadTask?.cancel()
        loadTask = nil
        loader.cancelLoading()
        nextLoadAt = nil
        AdDiagnostics.discard(cachedAd, reason: .consentOrEntitlementChanged)
        cachedAd = nil
    }

    func rewardedAd(_ rewardedAd: RewardedAd, didReward reward: any Reward) {
        let delivery = rewards.object(forKey: rewardedAd)
        rewards.removeObject(forKey: rewardedAd)
        delivery?.grant()
    }

    func rewardedAdDidDismiss(_ rewardedAd: RewardedAd) {
        finish(rewardedAd, outcome: .dismissed)
    }
    func rewardedAd(_ rewardedAd: RewardedAd, didFailToShow error: Error) {
        AdDiagnostics.error(provider: "Yandex", format: "Rewarded", action: "presentation", error: error)
        finish(rewardedAd, outcome: .failed(error))
    }
    func rewardedAdDidShow(_ rewardedAd: RewardedAd) { AdDiagnostics.presented(rewardedAd) }
    func rewardedAdDidClick(_ rewardedAd: RewardedAd) {}
    func rewardedAd(_ rewardedAd: RewardedAd, didTrackImpression impressionData: (any ImpressionData)?) { AdDiagnostics.yandexImpression(rewardedAd, data: impressionData) }

    private func finish(_ ad: RewardedAd, outcome: FullscreenOutcome) {
        guard ad === presentedAd, let presentation else { return }
        FullscreenCoordinator.shared.resolve(presentation, outcome)
    }
}
