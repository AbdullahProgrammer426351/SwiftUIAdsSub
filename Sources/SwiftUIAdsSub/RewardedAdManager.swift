#if os(iOS)
import Foundation
import GoogleMobileAds
import UIKit

final class RewardedAdManager: NSObject, FullScreenContentDelegate {
    static let shared = RewardedAdManager()

    private var rewardedAd: RewardedAd?
    private var isLoading = false
    private var loadGeneration = 0

    private override init() {
        super.init()
    }

    func load() {
        Task { @MainActor in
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
            guard !AdFlowEntitlement.shared.hasActiveSubscription, !isLoading else { return }

            isLoading = true
            loadGeneration += 1
            let generation = loadGeneration
            AdDiagnostics.googleRequest(format: "Rewarded", adUnitID: AdsId.shared.REWARDED_ID)
            RewardedAd.load(
                with: AdsId.shared.REWARDED_ID,
                request: AdRequestHelper.createRequest()
            ) { [weak self] ad, error in
                Task { @MainActor in
                    guard let self else { return }
                    guard self.loadGeneration == generation else { return }
                    self.isLoading = false

                    if let error {
                        AdDiagnostics.logFailure(error, format: "Rewarded")
                        return
                    }

                    guard TrackingManager.shared.isAdServingAllowed,
                          TrackingManager.shared.isAdsSDKReady,
                          TrackingManager.shared.shouldUseGoogleAds else { return }

                    self.rewardedAd = ad
                    self.rewardedAd?.fullScreenContentDelegate = self
                    print("✅ Rewarded ad loaded")
                    AdDiagnostics.logLoaded(ad?.responseInfo, format: "Rewarded")
                }
            }
        }
    }

    func show(onReward: @escaping () -> Void) {
        Task { @MainActor in
            if TrackingManager.shared.shouldUseYandexAds {
                YandexRewardedAds.shared.show(onReward: onReward)
                return
            }
            guard TrackingManager.shared.isAdServingAllowed,
                  TrackingManager.shared.isAdsSDKReady,
                  TrackingManager.shared.shouldUseGoogleAds,
                  !AdFlowEntitlement.shared.hasActiveSubscription else { return }
            guard let rewardedAd else {
                AdDiagnostics.event("Google", "show waiting format=Rewarded, reason=notLoaded")
                load()
                return
            }
            guard let rootViewController = UIApplication.shared.topViewController() else {
                AdDiagnostics.event("Google", "show skipped format=Rewarded, reason=noTopViewController")
                return
            }

            self.rewardedAd = nil
            AdDiagnostics.event("Google", "show requested format=Rewarded")
            rewardedAd.present(from: rootViewController) { [weak self] in
                AdDiagnostics.event("Google", "user earned reward format=Rewarded")
                onReward()
                self?.load()
            }
        }
    }

    @MainActor
    func invalidateCachedAd() {
        YandexRewardedAds.shared.invalidate()
        loadGeneration += 1
        rewardedAd = nil
        isLoading = false
    }

    func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "will present format=Rewarded")
    }

    func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "impression format=Rewarded")
    }

    func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "click format=Rewarded")
    }

    func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.logPaidEvent(value, format: "Rewarded")
    }

    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "dismissed format=Rewarded")
        load()
    }

    func ad(
        _ ad: FullScreenPresentingAd,
        didFailToPresentFullScreenContentWithError error: Error
    ) {
        AdDiagnostics.error(provider: "Google", format: "Rewarded", action: "presentation", error: error)
        load()
    }
}
#endif
