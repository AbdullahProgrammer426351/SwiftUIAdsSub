import Foundation
import SwiftUI
import GoogleMobileAds
import UIKit


class FrequncyAppOpenAdManager: NSObject, FullScreenContentDelegate {
    static let shared = FrequncyAppOpenAdManager()
    private var appOpenAd: AppOpenAd?
    private var isLoadingAd = false
    private var loadGeneration = 0
    private var isShowingAd = false
    private var loadTime: Date?
    private override init() {
        super.init()
    }
    func loadAd() {
        if TrackingManager.shared.shouldUseYandexAds {
            Task { @MainActor in
                YandexFullscreenAdManager.shared.loadAppOpen(slot: .frequencyAppOpen, unitID: AdsId.shared.YANDEX_FREQUENCY_APP_OPEN_ID)
            }
            return
        }
        Task { @MainActor in
            guard TrackingManager.shared.isAdServingAllowed,
                  TrackingManager.shared.isAdsSDKReady,
                  TrackingManager.shared.shouldUseGoogleAds else { return }
            guard !AdsId.shared.FREQUENCY_APP_OPEN_ID.isEmpty else {
                print("🚫 Ad disabled via Remote Config")
                return
            }
            guard !isLoadingAd else { return }
            guard !AdFlowEntitlement.shared.hasActiveSubscription else { return }

            isLoadingAd = true
            loadGeneration += 1
            let generation = loadGeneration

            do {
                let request = AdRequestHelper.createRequest()
                AdDiagnostics.googleRequest(format: "FrequencyAppOpen", adUnitID: AdsId.shared.FREQUENCY_APP_OPEN_ID)

                let ad = try await AppOpenAd.load(
                    with: AdsId.shared.FREQUENCY_APP_OPEN_ID,
                    request: request
                )

                guard self.loadGeneration == generation else { return }
                guard TrackingManager.shared.isAdServingAllowed,
                      TrackingManager.shared.isAdsSDKReady,
                      TrackingManager.shared.shouldUseGoogleAds else {
                    self.isLoadingAd = false
                    return
                }
                self.appOpenAd = ad
                self.appOpenAd?.fullScreenContentDelegate = self
                self.loadTime = Date()   // ✅ FIX HERE
                self.isLoadingAd = false

                print("✅ App Open Ad loaded successfully Frequency")
                AdDiagnostics.logLoaded(ad.responseInfo, format: "FrequencyAppOpen")

            } catch {
                guard self.loadGeneration == generation else { return }
                isLoadingAd = false
                AdDiagnostics.logFailure(error, format: "FrequencyAppOpen")
            }
        }
    }


    func showAdIfAvailable() {
        if TrackingManager.shared.shouldUseYandexAds {
            Task { @MainActor in
                guard let root = UIApplication.shared.topViewController() else { return }
                YandexFullscreenAdManager.shared.showAppOpen(slot: .frequencyAppOpen, from: root) {}
            }
            return
        }
        Task { @MainActor in
            guard TrackingManager.shared.isAdServingAllowed,
                  TrackingManager.shared.isAdsSDKReady,
                  TrackingManager.shared.shouldUseGoogleAds else { return }
            guard !AdFlowEntitlement.shared.hasActiveSubscription else { return }
            guard !isShowingAd else {
                AdDiagnostics.event("Google", "show skipped format=FrequencyAppOpen, reason=alreadyShowing")
                return
            }
            guard let ad = appOpenAd, isAdAvailable else {
                AdDiagnostics.event("Google", "show waiting format=FrequencyAppOpen, reason=notLoadedOrExpired")
                loadAd()
                return
            }

            if let topVC = UIApplication.shared.topViewController() {
                isShowingAd = true
                AdDiagnostics.event("Google", "show requested format=FrequencyAppOpen")
                ad.present(from: topVC)
            } else {
                AdDiagnostics.event("Google", "show skipped format=FrequencyAppOpen, reason=noTopViewController")
            }
        }
    }

    private var isAdAvailable: Bool {
        guard let loadTime = loadTime else { return false }
        return Date().timeIntervalSince(loadTime) < 3600
    }

    @MainActor
    func invalidateCachedAd() {
        loadGeneration += 1
        appOpenAd = nil
        loadTime = nil
        isLoadingAd = false
    }

    // MARK: - FullScreenContentDelegate
    func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "will present format=FrequencyAppOpen")
    }

    func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "impression format=FrequencyAppOpen")
    }

    func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "click format=FrequencyAppOpen")
    }

    func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.logPaidEvent(value, format: "FrequencyAppOpen")
    }

    func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "dismissed format=FrequencyAppOpen")
        appOpenAd = nil
        isShowingAd = false
        loadAd()
    }

    func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        AdDiagnostics.error(provider: "Google", format: "FrequencyAppOpen", action: "presentation", error: error)
        appOpenAd = nil
        isShowingAd = false
    }
}
