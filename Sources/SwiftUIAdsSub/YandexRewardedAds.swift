import UIKit
import YandexMobileAds

@MainActor
final class YandexRewardedAds: NSObject, RewardedAdDelegate {
    static let shared = YandexRewardedAds()

    private let loader = RewardedAdLoader()
    private var loadTask: Task<Void, Never>?
    private var cachedAd: RewardedAd?
    private var presentedAd: RewardedAd?
    private var rewardAction: (() -> Void)?

    private var isEligible: Bool {
        let tracking = TrackingManager.shared
        return tracking.shouldUseYandexAds && tracking.isAdsSDKReady && tracking.isAdServingAllowed
            && !AdFlowEntitlement.shared.hasActiveSubscription
            && !AdsId.shared.YANDEX_REWARDED_ID.isEmpty
    }

    func load() {
        guard isEligible, loadTask == nil, cachedAd == nil, presentedAd == nil else { return }
        let request = AdRequest(adUnitID: AdsId.shared.YANDEX_REWARDED_ID)
        loadTask = Task {
            do {
                let ad = try await loader.loadAd(with: request)
                guard !Task.isCancelled else { return }
                if isEligible { cachedAd = ad }
            } catch {
                guard !Task.isCancelled else { return }
                AdDiagnostics.error(provider: "Yandex", format: "Rewarded", action: "load", error: error)
            }
            loadTask = nil
        }
    }

    func show(onReward: @escaping () -> Void) {
        guard isEligible, presentedAd == nil else { return }
        guard let ad = cachedAd, let root = UIApplication.shared.topViewController() else {
            load()
            return
        }
        cachedAd = nil
        presentedAd = ad
        rewardAction = onReward
        ad.delegate = self
        ad.show(from: root)
    }

    func invalidate() {
        loadTask?.cancel()
        loadTask = nil
        loader.cancelLoading()
        cachedAd = nil
    }

    func rewardedAd(_ rewardedAd: RewardedAd, didReward reward: any Reward) {
        guard rewardedAd === presentedAd else { return }
        let action = rewardAction
        rewardAction = nil
        action?()
    }

    func rewardedAdDidDismiss(_ rewardedAd: RewardedAd) { finish(rewardedAd) }
    func rewardedAd(_ rewardedAd: RewardedAd, didFailToShow error: Error) {
        AdDiagnostics.error(provider: "Yandex", format: "Rewarded", action: "presentation", error: error)
        finish(rewardedAd)
    }
    func rewardedAdDidShow(_ rewardedAd: RewardedAd) {}
    func rewardedAdDidClick(_ rewardedAd: RewardedAd) {}
    func rewardedAd(_ rewardedAd: RewardedAd, didTrackImpression impressionData: (any ImpressionData)?) {}

    private func finish(_ ad: RewardedAd) {
        guard ad === presentedAd else { return }
        presentedAd = nil
        rewardAction = nil
        load()
    }
}
