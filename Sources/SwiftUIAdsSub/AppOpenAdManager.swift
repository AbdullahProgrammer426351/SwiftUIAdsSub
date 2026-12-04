import Foundation
import GoogleMobileAds
import UIKit
import SwiftUI
import Combine
public final class AppOpenAdViewModel: NSObject, ObservableObject, FullScreenContentDelegate {
    private var appOpenAd: AppOpenAd?
    // Keep the ad alive for the whole presentation; otherwise the full-screen
    // delegate can be released before dismissal and the close callback is lost.
    private var presentedAppOpenAd: AppOpenAd?
    private var adCloseCallback: (() -> Void)?
    private var adDismissedCallback: (() -> Void)?
    private var pendingShowCallback: (() -> Void)?
    private var pendingAdDismissedCallback: (() -> Void)?
    private var pendingShowTimeout: DispatchWorkItem?
    private var isLoadingAd = false
    private var loadGeneration = 0
    private var hasResolvedAdConfiguration = false
    @Published private(set) var isShowingAd = false

    public static let shared = AppOpenAdViewModel()


    // MARK: - Load
    func configureAndLoad() {
        Task { @MainActor in
            hasResolvedAdConfiguration = true
            loadAdIfNeededOnMainActor()
        }
    }

    func markAdUnavailableForCurrentLaunch() {
        Task { @MainActor in
            hasResolvedAdConfiguration = true
            finishPendingShowWithoutAd()
        }
    }

    public func loadAdIfNeeded() {
        Task { @MainActor in
            loadAdIfNeededOnMainActor()
        }
    }

    @MainActor
    private func loadAdIfNeededOnMainActor() {
        if TrackingManager.shared.shouldUseYandexAds {
            YandexFullscreenAdManager.shared.loadAppOpen(
                slot: .splashAppOpen,
                unitID: AdsId.shared.YANDEX_APP_OPEN_ID
            ) { [weak self] loaded in
                guard loaded else { return }
                self?.presentPendingAdIfPossible()
            }
            return
        }
        guard TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              TrackingManager.shared.shouldUseGoogleAds else {
            if hasResolvedAdConfiguration {
                finishPendingShowWithoutAd()
            }
            return
        }
        guard !AdsId.shared.APP_OPEN_ID.isEmpty else {
            print("🚫 AppOpenAd disabled via Remote Config")
            finishPendingShowWithoutAd()
            return
        }
        guard !isLoadingAd else { return }

        Task { @MainActor in
            guard !AdFlowEntitlement.shared.hasActiveSubscription else {
                print("🚫 Skipping AppOpenAd (user subscribed)")
                finishPendingShowWithoutAd()
                return
            }

            if appOpenAd != nil {
                print("ℹ️ AppOpenAd already loaded, skipping load")
                presentPendingAdIfPossible()
                return
            }

            isLoadingAd = true
            loadGeneration += 1
            let generation = loadGeneration
            do {
                let request = AdRequestHelper.createRequest()
                AdDiagnostics.googleRequest(format: "AppOpen", adUnitID: AdsId.shared.APP_OPEN_ID)

                let ad = try await AppOpenAd.load(
                    with: AdsId.shared.APP_OPEN_ID,
                    request: request
                )

                guard self.loadGeneration == generation else { return }
                guard TrackingManager.shared.isAdServingAllowed,
                      TrackingManager.shared.isAdsSDKReady,
                      TrackingManager.shared.shouldUseGoogleAds else {
                    self.isLoadingAd = false
                    self.finishPendingShowWithoutAd()
                    return
                }
                self.appOpenAd = ad
                self.appOpenAd?.fullScreenContentDelegate = self
                self.isLoadingAd = false
                print("✅ App Open Ad loaded successfully")
                AdDiagnostics.logLoaded(ad.responseInfo, format: "AppOpen")
                self.presentPendingAdIfPossible()

            } catch {
                guard self.loadGeneration == generation else { return }
                self.isLoadingAd = false
                AdDiagnostics.logFailure(error, format: "AppOpen")
                self.retryInitialAdLoadIfPending()
            }
        }
    }

    // MARK: - Show
    public func showAdIfAvailable(
        onClose: (() -> Void)? = nil,
        onAdDismissed: (() -> Void)? = nil
    ) {
        Task { @MainActor in
            guard TrackingManager.shared.isAdServingAllowed,
                  TrackingManager.shared.isAdsSDKReady else {
                if hasResolvedAdConfiguration {
                    AdDiagnostics.event("AppOpen", "launch skipped reason=adsNotReady")
                    onClose?()
                } else {
                    AdDiagnostics.event("AppOpen", "launch waiting reason=initializationOrConfiguration")
                    waitForInitialAdLoad(onClose: onClose, onAdDismissed: onAdDismissed)
                }
                return
            }
            guard !AdFlowEntitlement.shared.hasActiveSubscription else {
                onClose?()
                return
            }

            if TrackingManager.shared.shouldUseYandexAds {
                showYandexAdIfAvailable(onClose: onClose)
                return
            }

            guard TrackingManager.shared.shouldUseGoogleAds else {
                AdDiagnostics.event("AppOpen", "launch skipped reason=noSelectedProvider")
                onClose?()
                return
            }

            guard !isShowingAd else {
                AdDiagnostics.event("Google", "show skipped format=AppOpen, reason=alreadyShowing")
                onClose?()
                return
            }

            guard let root = UIApplication.shared.topViewController() else {
                AdDiagnostics.event("Google", "show skipped format=AppOpen, reason=noTopViewController")
                onClose?()
                return
            }

            guard let ad = appOpenAd else {
                AdDiagnostics.event("Google", "show waiting format=AppOpen, reason=notLoaded")
                waitForInitialAdLoad(onClose: onClose, onAdDismissed: onAdDismissed)
                if hasResolvedAdConfiguration {
                    loadAdIfNeededOnMainActor()
                }
                return
            }

            AdDiagnostics.event("Google", "show requested format=AppOpen")
            present(ad, from: root, onClose: onClose, onAdDismissed: onAdDismissed)
        }
    }

    @MainActor
    private func waitForInitialAdLoad(onClose: (() -> Void)?, onAdDismissed: (() -> Void)?) {
        pendingShowCallback = onClose
        pendingAdDismissedCallback = onAdDismissed
        pendingShowTimeout?.cancel()

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !self.isShowingAd else { return }
            print("⚠️ Timed out waiting for AppOpenAd; continuing launch")
            self.finishPendingShowWithoutAd()
        }
        pendingShowTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: timeout)
    }

    @MainActor
    private func showYandexAdIfAvailable(onClose: (() -> Void)?) {
        guard let root = UIApplication.shared.topViewController() else {
            AdDiagnostics.event("AppOpen", "launch skipped provider=Yandex, reason=noTopViewController")
            onClose?()
            return
        }

        if YandexFullscreenAdManager.shared.hasLoadedAppOpen(slot: .splashAppOpen) {
            AdDiagnostics.event("Yandex", "show requested format=splashAppOpen")
            YandexFullscreenAdManager.shared.showAppOpen(slot: .splashAppOpen, from: root) { onClose?() }
            return
        }

        AdDiagnostics.event("Yandex", "show waiting format=splashAppOpen, reason=notLoaded")
        waitForInitialAdLoad(onClose: onClose, onAdDismissed: nil)
        YandexFullscreenAdManager.shared.loadAppOpen(
            slot: .splashAppOpen,
            unitID: AdsId.shared.YANDEX_APP_OPEN_ID
        ) { [weak self] loaded in
            guard loaded else { return }
            self?.presentPendingAdIfPossible()
        }
    }

    @MainActor
    private func presentPendingAdIfPossible() {
        guard TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              (pendingShowCallback != nil || pendingAdDismissedCallback != nil),
              let root = UIApplication.shared.topViewController() else { return }

        if TrackingManager.shared.shouldUseYandexAds {
            guard YandexFullscreenAdManager.shared.hasLoadedAppOpen(slot: .splashAppOpen) else { return }
            let callback = pendingShowCallback
            pendingShowCallback = nil
            pendingAdDismissedCallback = nil
            pendingShowTimeout?.cancel()
            pendingShowTimeout = nil
            AdDiagnostics.event("Yandex", "show requested format=splashAppOpen")
            YandexFullscreenAdManager.shared.showAppOpen(slot: .splashAppOpen, from: root) { callback?() }
            return
        }

        guard let ad = appOpenAd else { return }

        let callback = pendingShowCallback
        pendingShowCallback = nil
        let dismissedCallback = pendingAdDismissedCallback
        pendingAdDismissedCallback = nil
        pendingShowTimeout?.cancel()
        pendingShowTimeout = nil
        present(ad, from: root, onClose: callback, onAdDismissed: dismissedCallback)
    }

    @MainActor
    func invalidateCachedAd() {
        loadGeneration += 1
        appOpenAd = nil
        presentedAppOpenAd = nil
        isLoadingAd = false
        finishPendingShowWithoutAd()
    }

    @MainActor
    private func retryInitialAdLoadIfPending() {
        guard pendingShowCallback != nil else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self, self.pendingShowCallback != nil else { return }
            print("🔁 Retrying AppOpenAd while launch is waiting")
            self.loadAdIfNeededOnMainActor()
        }
    }

    @MainActor
    private func present(
        _ ad: AppOpenAd,
        from root: UIViewController,
        onClose: (() -> Void)?,
        onAdDismissed: (() -> Void)?
    ) {
        isShowingAd = true
        adCloseCallback = onClose
        adDismissedCallback = onAdDismissed

        var topVC = root
        while let presented = topVC.presentedViewController {
            topVC = presented
        }

        appOpenAd = nil
        presentedAppOpenAd = ad
        ad.present(from: topVC)
    }

    @MainActor
    private func finishPendingShowWithoutAd() {
        pendingShowTimeout?.cancel()
        pendingShowTimeout = nil
        let callback = pendingShowCallback
        pendingShowCallback = nil
        pendingAdDismissedCallback = nil
        callback?()
    }

    // MARK: - FullScreenContentDelegate
    public func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "will present format=AppOpen")
    }

    public func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "impression format=AppOpen")
    }

    public func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "click format=AppOpen")
    }

    public func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.logPaidEvent(value, format: "AppOpen")
    }

    public func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        isShowingAd = false
        presentedAppOpenAd = nil
        adCloseCallback?()
        adCloseCallback = nil
        adDismissedCallback?()
        adDismissedCallback = nil
        AdDiagnostics.event("Google", "dismissed format=AppOpen")
        loadAdIfNeeded()
    }

    public func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        isShowingAd = false
        presentedAppOpenAd = nil
        adCloseCallback?()
        adCloseCallback = nil
        adDismissedCallback = nil
        AdDiagnostics.error(provider: "Google", format: "AppOpen", action: "presentation", error: error)
        loadAdIfNeeded()
    }
}

extension AppOpenAdViewModel {
    // Preserve the original trailing-closure API as an `onClose` callback.
    public func showAdIfAvailable(_ onClose: @escaping () -> Void) {
        showAdIfAvailable(onClose: onClose)
    }
}
