import Foundation
import GoogleMobileAds
import UIKit
import SwiftUI
import Combine

public final class InterstitialAdViewModel: NSObject, ObservableObject, FullScreenContentDelegate {
    private var interstitial: InterstitialAd?
    private var adCloseCallback: (() -> Void)?
    private var adCompletedCallback: (() -> Void)?   // ✅ New callback
    private var adDismissedCallback: (() -> Void)?

    public static let shared = InterstitialAdViewModel(adType: .normal)
    public static let f_shared = InterstitialAdViewModel(adType: .frequency)

    enum AdType {
        case normal
        case frequency
    }

    private let adType: AdType
    private var isShowingAd = false
    private var isLoading = false
    private var loadGeneration = 0
    private var failureCount = 0
    private var nextLoadAllowedAt: Date?
    private var retryWorkItem: DispatchWorkItem?
    private var readyPresentationTimeout: DispatchWorkItem?
    private var pendingReadyPresentation: (
        onClose: (() -> Void)?,
        onCompleted: (() -> Void)?,
        onAdDismissed: (() -> Void)?
    )?

    init(adType: AdType) {
        self.adType = adType
        super.init()
    }

    deinit {
        retryWorkItem?.cancel()
        readyPresentationTimeout?.cancel()
    }

    private var adUnitId: String {
        switch adType {
        case .normal:
            return AdsId.shared.INTERSTITIAL_ID
        case .frequency:
            return AdsId.shared.FREQUENCY_INTERSTITIAL_ID
        }
    }

    // MARK: - Ad Loading
    func loadInterstitial() {
        if TrackingManager.shared.shouldUseYandexAds {
            let slot: YandexFullscreenAdManager.Slot = adType == .normal ? .interstitial : .frequencyInterstitial
            let unitID = adType == .normal ? AdsId.shared.YANDEX_INTERSTITIAL_ID : AdsId.shared.YANDEX_FREQUENCY_INTERSTITIAL_ID
            Task { @MainActor in
                guard !AdFlowEntitlement.shared.hasActiveSubscription else { return }
                YandexFullscreenAdManager.shared.loadInterstitial(slot: slot, unitID: unitID)
            }
            return
        }

        Task { @MainActor [weak self] in
            self?.loadInterstitialOnMainActor()
        }
    }

    @MainActor
    private func loadInterstitialOnMainActor() {
        guard !isLoading, interstitial == nil else { return }
        guard TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              TrackingManager.shared.shouldUseGoogleAds else { return }
        guard !adUnitId.isEmpty else {
            print("🚫 Ad disabled via Remote Config (\(adType))")
            return
        }
        guard !AdFlowEntitlement.shared.hasActiveSubscription else {
            print("🚫 Skipping Ad (user subscribed)")
            return
        }

        if let nextLoadAllowedAt, nextLoadAllowedAt > Date() {
            #if DEBUG
            AdDiagnostics.event(
                "Google",
                "load deferred format=Interstitial \(adType), reason=cooldown, retryIn=\(String(format: "%.1fs", nextLoadAllowedAt.timeIntervalSinceNow))"
            )
            #endif
            scheduleRetry(after: nextLoadAllowedAt.timeIntervalSinceNow)
            return
        }

        retryWorkItem?.cancel()
        retryWorkItem = nil
        isLoading = true
        loadGeneration += 1
        let generation = loadGeneration

        let unitID = adUnitId
        let request = AdRequestHelper.createRequest()
        AdDiagnostics.googleRequest(format: "Interstitial \(adType)", adUnitID: unitID)

        Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                let ad = try await InterstitialAd.load(
                    with: unitID,
                    request: request
                )

                guard self.loadGeneration == generation else { return }
                self.isLoading = false
                guard TrackingManager.shared.isAdServingAllowed,
                      TrackingManager.shared.isAdsSDKReady,
                      TrackingManager.shared.shouldUseGoogleAds else { return }
                self.failureCount = 0
                self.nextLoadAllowedAt = Date().addingTimeInterval(
                    AdLoadPolicy.intervalAfterSuccess(responseInfo: ad.responseInfo)
                )
                self.interstitial = ad
                self.interstitial?.fullScreenContentDelegate = self
                print("✅ Interstitial ad loaded successfully (\(self.adType))")
                AdDiagnostics.logLoaded(ad.responseInfo, format: "Interstitial \(self.adType)")
                self.presentPendingAdWhenReadyIfPossible()
            } catch {
                guard self.loadGeneration == generation else { return }
                self.isLoading = false
                self.handleLoadFailure(error)
            }
        }
    }

    @MainActor
    private func handleLoadFailure(_ error: Error) {
        failureCount += 1

        let delay = AdLoadPolicy.delayAfterFailure(
            error: error,
            failureCount: failureCount
        )
        nextLoadAllowedAt = Date().addingTimeInterval(delay)

        AdDiagnostics.logFailure(error, format: "Interstitial \(adType)")

        let shouldStop = AdLoadPolicy.isMetaRateLimited(error) || failureCount > AdLoadPolicy.maxAutomaticRetries

        if shouldStop {
            failureCount = 0
            #if DEBUG
            AdDiagnostics.event(
                "Google",
                "load retries stopped format=Interstitial \(adType), cooldown=\(String(format: "%.1fs", delay))"
            )
            #endif
            return
        }

        #if DEBUG
        AdDiagnostics.event(
            "Google",
            "load retry scheduled format=Interstitial \(adType), attempt=\(failureCount), retryIn=\(String(format: "%.1fs", delay))"
        )
        #endif
        scheduleRetry(after: delay)
    }

    @MainActor
    private func scheduleRetry(after delay: TimeInterval) {
        retryWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.loadInterstitial()
        }
        retryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0), execute: workItem)
    }

    // MARK: - Ad Presentation
    /// Waits briefly for an interstitial and presents it when ready, without
    /// requiring the caller to delay its own navigation action.
    public func showAdWhenReady(
        timeout: TimeInterval = 4,
        onClose: (() -> Void)? = nil,
        onCompleted: (() -> Void)? = nil,
        onAdDismissed: (() -> Void)? = nil
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let provider = TrackingManager.shared.shouldUseYandexAds ? "Yandex" : "Google"
            guard TrackingManager.shared.isAdServingAllowed,
                  TrackingManager.shared.isAdsSDKReady else {
                AdDiagnostics.event(provider, "interstitial skipped reason=adsNotReady")
                onClose?()
                return
            }
            guard !AdFlowEntitlement.shared.hasActiveSubscription else {
                AdDiagnostics.event(provider, "interstitial skipped reason=subscribed")
                onClose?()
                return
            }
            guard !self.isShowingAd else {
                AdDiagnostics.event(provider, "interstitial skipped reason=alreadyShowing")
                onClose?()
                return
            }

            let selectedUnitID = TrackingManager.shared.shouldUseYandexAds
                ? (self.adType == .normal ? AdsId.shared.YANDEX_INTERSTITIAL_ID : AdsId.shared.YANDEX_FREQUENCY_INTERSTITIAL_ID)
                : self.adUnitId
            guard !selectedUnitID.isEmpty else {
                AdDiagnostics.event(provider, "interstitial skipped reason=disabledByRemoteConfig")
                onClose?()
                return
            }

            if self.isAdReadyForSelectedProvider {
                self.showAd(onClose: onClose, onCompleted: onCompleted, onAdDismissed: onAdDismissed)
                return
            }

            // Keep one pending presentation per ad type to prevent repeated
            // taps from opening multiple full-screen ads.
            self.pendingReadyPresentation = (onClose, onCompleted, onAdDismissed)
            self.readyPresentationTimeout?.cancel()
            let timeoutWorkItem = DispatchWorkItem { [weak self] in
                guard let self, let pending = self.pendingReadyPresentation else { return }
                self.pendingReadyPresentation = nil
                AdDiagnostics.event(provider, "interstitial skipped reason=loadTimeout")
                pending.onClose?()
            }
            self.readyPresentationTimeout = timeoutWorkItem
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)

            AdDiagnostics.event(provider, "interstitial waiting reason=notLoaded, timeout=\(String(format: "%.1fs", timeout))")
            self.loadAdForPendingPresentation()
        }
    }

    public func showAd(
        onClose: (() -> Void)? = nil,
        onCompleted: (() -> Void)? = nil,
        onAdDismissed: (() -> Void)? = nil
    ) {
        if TrackingManager.shared.shouldUseYandexAds {
            Task { @MainActor in
                guard TrackingManager.shared.isAdServingAllowed,
                      TrackingManager.shared.isAdsSDKReady,
                      TrackingManager.shared.shouldUseYandexAds else {
                    onClose?()
                    return
                }
                guard !AdFlowEntitlement.shared.hasActiveSubscription else { onClose?(); return }
                guard let root = UIApplication.shared.topViewController() else { onClose?(); return }
                let slot: YandexFullscreenAdManager.Slot = adType == .normal ? .interstitial : .frequencyInterstitial
                YandexFullscreenAdManager.shared.showInterstitial(slot: slot, from: root) { [weak self] in
                    onClose?()
                    onCompleted?()
                    self?.loadInterstitial()
                }
            }
            return
        }
        Task { @MainActor in
            guard TrackingManager.shared.isAdServingAllowed,
                  TrackingManager.shared.isAdsSDKReady,
                  TrackingManager.shared.shouldUseGoogleAds else {
                onClose?()
                return
            }
            guard !AdFlowEntitlement.shared.hasActiveSubscription else {
                onClose?()
                return
            }

            guard !isShowingAd else {
                print("⚠️ Already showing an ad (\(adType))")
                onClose?()
                return
            }

            guard let ad = interstitial else {
                AdDiagnostics.event("Google", "show waiting format=Interstitial \(adType), reason=notLoaded")
                loadInterstitial()
                onClose?()
                return
            }

            guard let root = UIApplication.shared.topViewController() else {
                AdDiagnostics.event("Google", "show skipped format=Interstitial \(adType), reason=noTopViewController")
                onClose?()
                return
            }

            isShowingAd = true
            adCloseCallback = onClose
            adCompletedCallback = onCompleted
            adDismissedCallback = onAdDismissed

            var topVC = root
            while let presented = topVC.presentedViewController {
                topVC = presented
            }

            AdDiagnostics.event("Google", "show requested format=Interstitial \(adType)")
            ad.present(from: topVC)
        }
    }

    @MainActor
    private var isAdReadyForSelectedProvider: Bool {
        if TrackingManager.shared.shouldUseYandexAds {
            let slot: YandexFullscreenAdManager.Slot = adType == .normal ? .interstitial : .frequencyInterstitial
            return YandexFullscreenAdManager.shared.hasLoadedInterstitial(slot: slot)
        }
        return interstitial != nil
    }

    @MainActor
    private func loadAdForPendingPresentation() {
        if TrackingManager.shared.shouldUseYandexAds {
            let slot: YandexFullscreenAdManager.Slot = adType == .normal ? .interstitial : .frequencyInterstitial
            let unitID = adType == .normal ? AdsId.shared.YANDEX_INTERSTITIAL_ID : AdsId.shared.YANDEX_FREQUENCY_INTERSTITIAL_ID
            YandexFullscreenAdManager.shared.loadInterstitial(slot: slot, unitID: unitID) { [weak self] loaded in
                guard loaded else { return }
                self?.presentPendingAdWhenReadyIfPossible()
            }
        } else {
            loadInterstitialOnMainActor()
        }
    }

    @MainActor
    private func presentPendingAdWhenReadyIfPossible() {
        guard let pending = pendingReadyPresentation, isAdReadyForSelectedProvider else { return }
        pendingReadyPresentation = nil
        readyPresentationTimeout?.cancel()
        readyPresentationTimeout = nil
        showAd(
            onClose: pending.onClose,
            onCompleted: pending.onCompleted,
            onAdDismissed: pending.onAdDismissed
        )
    }

    @MainActor
    func invalidateCachedAd() {
        loadGeneration += 1
        retryWorkItem?.cancel()
        retryWorkItem = nil
        readyPresentationTimeout?.cancel()
        readyPresentationTimeout = nil
        interstitial = nil
        isLoading = false
        failureCount = 0
        nextLoadAllowedAt = nil
        let pending = pendingReadyPresentation
        pendingReadyPresentation = nil
        pending?.onClose?()
    }

    // MARK: - FullScreenContentDelegate
    public func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "will present format=Interstitial \(adType)")
    }

    public func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "impression format=Interstitial \(adType)")
    }

    public func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "click format=Interstitial \(adType)")
    }

    public func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.logPaidEvent(value, format: "Interstitial \(adType)")
    }

    public func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        isShowingAd = false
        interstitial = nil
        adCloseCallback?()       // 👈 Always called when closed
        adCompletedCallback?()   // ✅ Called only after full dismissal
        adDismissedCallback?()
        adCloseCallback = nil
        adCompletedCallback = nil
        adDismissedCallback = nil
        AdDiagnostics.event("Google", "dismissed format=Interstitial \(adType)")
        loadInterstitial()
    }

    public func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        isShowingAd = false
        interstitial = nil
        adCloseCallback?()
        adCompletedCallback?()
        adCloseCallback = nil
        adCompletedCallback = nil
        adDismissedCallback = nil
        AdDiagnostics.error(provider: "Google", format: "Interstitial \(adType)", action: "presentation", error: error)
        loadInterstitial()
    }
}
extension InterstitialAdViewModel {
    // MARK: - Convenience overload
    public func showAd(_ onClose: @escaping () -> Void) {
        showAd(onClose: onClose)
    }
}
