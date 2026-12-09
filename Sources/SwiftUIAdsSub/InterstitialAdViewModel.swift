import Foundation
import GoogleMobileAds
import UIKit
import SwiftUI
import Combine

@MainActor
public final class InterstitialAdViewModel: NSObject, ObservableObject, FullScreenContentDelegate {
    private var interstitial: CachedAd<InterstitialAd>?
    private var presentedInterstitial: InterstitialAd?
    private var presentation: FullscreenOpportunity?

    public nonisolated static let shared = InterstitialAdViewModel(adType: .normal)
    public nonisolated static let f_shared = InterstitialAdViewModel(adType: .frequency)

    enum AdType {
        case normal
        case frequency
    }

    private let adType: AdType
    private var isLoading = false
    private var loadGeneration = 0
    private var failureCount = 0
    private var nextLoadAllowedAt: Date?
    private var retryWorkItem: DispatchWorkItem?
    private var pendingReadyPresentation: FullscreenOpportunity?

    nonisolated init(adType: AdType) {
        self.adType = adType
        super.init()
    }

    deinit {
        retryWorkItem?.cancel()
    }

    private var placement: AdPlacement { adType == .normal ? .interstitial : .frequencyInterstitial }
    var cacheAge: TimeInterval? { interstitial?.age }
    var retryEligible: Bool { !isLoading && (nextLoadAllowedAt.map { $0 <= Date() } ?? true) }

    private var adUnitId: String {
        switch adType {
        case .normal:
            return AdsId.shared.INTERSTITIAL_ID
        case .frequency:
            return AdsId.shared.FREQUENCY_INTERSTITIAL_ID
        }
    }

    // MARK: - Ad Loading
    func loadInterstitial(onDemand: Bool = false) {
        guard (onDemand || AdDemand.shared.isArmed(placement)),
              AdDemand.shared.launchFinished, AdLoadPolicy.permitsFullscreenLoad(placement) else { return }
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
            self?.loadInterstitialOnMainActor(onDemand: onDemand)
        }
    }

    @MainActor
    private func loadInterstitialOnMainActor(onDemand: Bool) {
        guard (onDemand || AdDemand.shared.isArmed(placement)),
              AdDemand.shared.launchFinished, AdLoadPolicy.permitsFullscreenLoad(placement) else { return }
        discardExpiredAd()
        guard !isLoading, presentedInterstitial == nil, interstitial == nil else { return }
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
            if AdDemand.shared.isArmed(placement) { scheduleRetry(after: nextLoadAllowedAt.timeIntervalSinceNow) }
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

            let trace = AdDiagnostics.begin(placement, provider: .google)
            do {
                let ad = try await InterstitialAd.load(
                    with: unitID,
                    request: request
                )

                guard self.loadGeneration == generation else { trace?.discard(.superseded); return }
                self.isLoading = false
                guard TrackingManager.shared.isAdServingAllowed,
                      TrackingManager.shared.isAdsSDKReady,
                      TrackingManager.shared.shouldUseGoogleAds else { return }
                self.failureCount = 0
                self.nextLoadAllowedAt = Date().addingTimeInterval(
                    AdLoadPolicy.intervalAfterSuccess(responseInfo: ad.responseInfo)
                )
                AdDiagnostics.filled(trace, creative: ad, response: ad.responseInfo)
                self.interstitial = CachedAd(ad)
                ad.fullScreenContentDelegate = self
                print("✅ Interstitial ad loaded successfully (\(self.adType))")
                AdDiagnostics.logLoaded(ad.responseInfo, format: "Interstitial \(self.adType)")
                self.presentPendingAdWhenReadyIfPossible()
            } catch {
                guard self.loadGeneration == generation else { trace?.discard(.superseded); return }
                trace?.loadFailed(error)
                self.isLoading = false
                self.handleLoadFailure(error)
                if let pending = self.pendingReadyPresentation {
                    FullscreenCoordinator.shared.resolve(pending, .failed(error))
                }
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
        if AdDemand.shared.isArmed(placement) { scheduleRetry(after: delay) }
    }

    @MainActor
    private func scheduleRetry(after delay: TimeInterval) {
        retryWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            if let self { AdDemand.shared.warm(self.placement) }
        }
        retryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0), execute: workItem)
    }

    // MARK: - Ad Presentation
    /// Waits briefly for an interstitial and presents it when ready, without
    /// requiring the caller to delay its own navigation action.
    public nonisolated func showAdWhenReady(
        timeout: TimeInterval = 4,
        onClose: (() -> Void)? = nil,
        onCompleted: (() -> Void)? = nil,
        onAdDismissed: (() -> Void)? = nil
    ) {
        enqueueShow(timeout: timeout, onClose: onClose, onCompleted: onCompleted, onAdDismissed: onAdDismissed)
    }

    public nonisolated func showAd(
        onClose: (() -> Void)? = nil,
        onCompleted: (() -> Void)? = nil,
        onAdDismissed: (() -> Void)? = nil
    ) {
        enqueueShow(timeout: nil, onClose: onClose, onCompleted: onCompleted, onAdDismissed: onAdDismissed)
    }

    private nonisolated func enqueueShow(timeout: TimeInterval?, onClose: (() -> Void)?,
                                         onCompleted: (() -> Void)?, onAdDismissed: (() -> Void)?) {
        Task { @MainActor [self] in
            if !AdDemand.shared.launchFinished, !AppOpenAdViewModel.shared.isShowingAd {
                AppOpenAdViewModel.shared.endLaunchOpportunity()
            }
            let coordinator = FullscreenCoordinator.shared
            let status = currentCacheStatus
            let opportunity = coordinator.makeOpportunity(placement: placement, timeout: status == .missing ? timeout : nil) { [weak self] outcome in
                self?.completeShow(outcome)
                onClose?()
                if case .dismissed = outcome {
                    onCompleted?()
                    onAdDismissed?()
                }
            }
            guard opportunity.isPending else { return }
            if let reason = AdFrequencyGovernor.shared.block(for: placement) {
                coordinator.resolve(opportunity, .skipped(.policy(reason)))
                return
            }
            guard isEligible else {
                coordinator.resolve(opportunity, .skipped(.ineligible))
                return
            }
            guard pendingReadyPresentation?.isPending != true else {
                coordinator.resolve(opportunity, .skipped(.busy))
                return
            }
            switch status {
            case .fresh:
                present(opportunity)
            case .expired:
                discardExpiredAd()
                coordinator.resolve(opportunity, .skipped(.expired))
                loadInterstitial(onDemand: true)
            case .missing:
                if TrackingManager.shared.shouldUseGoogleAds, !isLoading, !retryEligible {
                    coordinator.resolve(opportunity, .skipped(.policy(.cooldownActive)))
                    if AdDemand.shared.isArmed(placement) { loadInterstitial() }
                    return
                }
                if let timeout, timeout > 0 {
                    pendingReadyPresentation = opportunity
                    loadAdForPendingPresentation(opportunity)
                } else {
                    coordinator.resolve(opportunity, .skipped(.unavailable))
                    loadInterstitial(onDemand: true)
                }
            }
        }
    }

    private var yandexSlot: YandexFullscreenAdManager.Slot {
        adType == .normal ? .interstitial : .frequencyInterstitial
    }

    private var selectedUnitID: String {
        if TrackingManager.shared.shouldUseYandexAds {
            return adType == .normal ? AdsId.shared.YANDEX_INTERSTITIAL_ID : AdsId.shared.YANDEX_FREQUENCY_INTERSTITIAL_ID
        }
        return adUnitId
    }

    private var isEligible: Bool {
        TrackingManager.shared.isAdServingAllowed && TrackingManager.shared.isAdsSDKReady &&
            !AdFlowEntitlement.shared.hasActiveSubscription && !selectedUnitID.isEmpty
    }

    private var currentCacheStatus: AdCacheStatus {
        if TrackingManager.shared.shouldUseYandexAds {
            return YandexFullscreenAdManager.shared.interstitialCacheStatus(slot: yandexSlot)
        }
        return cacheStatus(interstitial, lifetime: AdCacheLifetime.standard)
    }

    func discardExpiredAd() {
        if TrackingManager.shared.shouldUseYandexAds {
            YandexFullscreenAdManager.shared.discardExpiredInterstitial(slot: yandexSlot)
        } else if currentCacheStatus == .expired {
            AdDiagnostics.discard(interstitial, reason: .expiredTTL)
            interstitial = nil
        }
    }

    func refreshExpiredAd() {
        if currentCacheStatus == .expired {
            discardExpiredAd()
            AdDemand.shared.warm(placement)
        }
    }

    private func present(_ opportunity: FullscreenOpportunity) {
        let coordinator = FullscreenCoordinator.shared
        guard isEligible else {
            coordinator.resolve(opportunity, .skipped(.ineligible))
            return
        }
        if currentCacheStatus == .expired {
            discardExpiredAd()
            coordinator.resolve(opportunity, .skipped(.expired))
            loadInterstitial()
            return
        }
        if TrackingManager.shared.shouldUseYandexAds {
            YandexFullscreenAdManager.shared.showInterstitial(slot: yandexSlot, opportunity: opportunity)
        } else {
            guard let ad = interstitial?.creative else {
                coordinator.resolve(opportunity, .skipped(.unavailable))
                return
            }
            guard let presenter = coordinator.reserve(opportunity, creative: ad) else { return }
            interstitial = nil
            presentedInterstitial = ad
            presentation = opportunity
            ad.present(from: presenter)
        }
    }

    private func loadAdForPendingPresentation(_ opportunity: FullscreenOpportunity) {
        if TrackingManager.shared.shouldUseYandexAds {
            YandexFullscreenAdManager.shared.loadInterstitial(slot: yandexSlot, unitID: selectedUnitID) { [weak self, weak opportunity] loaded in
                guard let opportunity, opportunity.isPending else { return }
                if loaded {
                    self?.presentPendingAdWhenReadyIfPossible()
                } else {
                    FullscreenCoordinator.shared.resolve(opportunity, .skipped(.unavailable))
                }
            }
        } else {
            loadInterstitialOnMainActor(onDemand: true)
        }
    }

    private func presentPendingAdWhenReadyIfPossible() {
        guard let pending = pendingReadyPresentation, pending.isPending else { return }
        pendingReadyPresentation = nil
        present(pending)
    }

    private func completeShow(_ outcome: FullscreenOutcome) {
        if pendingReadyPresentation?.isPending == false { pendingReadyPresentation = nil }
        let finishedGooglePresentation = presentation?.isPending == false
        if finishedGooglePresentation {
            presentation = nil
            presentedInterstitial = nil
        }
        switch outcome {
        case .dismissed:
            AdDemand.shared.warm(placement)
        case .failed where finishedGooglePresentation || TrackingManager.shared.shouldUseYandexAds:
            AdDemand.shared.warm(placement)
        default: break
        }
    }

    func invalidateCachedAd() {
        loadGeneration += 1
        retryWorkItem?.cancel()
        retryWorkItem = nil
        AdDiagnostics.discard(interstitial, reason: .consentOrEntitlementChanged)
        interstitial = nil
        isLoading = false
        failureCount = 0
        nextLoadAllowedAt = nil
        if let pending = pendingReadyPresentation {
            pendingReadyPresentation = nil
            FullscreenCoordinator.shared.resolve(pending, .cancelled)
        }
    }

    // MARK: - FullScreenContentDelegate
    public nonisolated func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.onMain { AdDiagnostics.presented(ad as AnyObject) }
        AdDiagnostics.event("Google", "will present format=Interstitial \(adType)")
    }

    public nonisolated func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.onMain { AdDiagnostics.confirmed(ad as AnyObject) }
        AdDiagnostics.event("Google", "impression format=Interstitial \(adType)")
    }

    public nonisolated func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "click format=Interstitial \(adType)")
    }

    public nonisolated func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.onMain { AdDiagnostics.paid(ad as AnyObject, value: value) }
        AdDiagnostics.logPaidEvent(value, format: "Interstitial \(adType)")
    }

    public nonisolated func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in
            AdDiagnostics.event("Google", "dismissed format=Interstitial \(adType)")
            finishPresentation(ad, outcome: .dismissed)
        }
    }

    public nonisolated func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        Task { @MainActor in
            AdDiagnostics.error(provider: "Google", format: "Interstitial \(adType)", action: "presentation", error: error)
            finishPresentation(ad, outcome: .failed(error))
        }
    }

    private func finishPresentation(_ ad: FullScreenPresentingAd, outcome: FullscreenOutcome) {
        guard (ad as AnyObject) === presentedInterstitial, let presentation else { return }
        FullscreenCoordinator.shared.resolve(presentation, outcome)
    }
}
extension InterstitialAdViewModel {
    // MARK: - Convenience overload
    public nonisolated func showAd(_ onClose: @escaping () -> Void) {
        showAd(onClose: onClose)
    }
}
