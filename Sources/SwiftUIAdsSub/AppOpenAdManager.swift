import Foundation
import GoogleMobileAds
import UIKit
import Combine

@MainActor
public final class AppOpenAdViewModel: NSObject, ObservableObject, FullScreenContentDelegate {
    private enum LoadState: Equatable { case idle, loading, ready, finished }

    var retryEligible: Bool { loadState == .idle }
    var cacheAge: TimeInterval? { appOpenAd?.age }
    private var loadState = LoadState.idle
    private var loadGeneration = 0
    private var hasResolvedAdConfiguration = false
    private var appOpenAd: CachedAd<AppOpenAd>?
    private var presentedAppOpenAd: AppOpenAd?
    private var presentation: FullscreenOpportunity?
    private var pendingShow: FullscreenOpportunity?
    private var loadingTrace: AdRequestTrace?
    @Published private(set) var isShowingAd = false

    public nonisolated static let shared = AppOpenAdViewModel()

    public nonisolated override init() {
        super.init()
    }

    func configureAndLoad() {
        hasResolvedAdConfiguration = true
        loadAdIfNeededOnMainActor()
    }

    func markAdUnavailableForCurrentLaunch() {
        hasResolvedAdConfiguration = true
        finishLaunch()
    }

    public nonisolated func loadAdIfNeeded() {
        Task { @MainActor in
            loadAdIfNeededOnMainActor()
        }
    }

    private func loadAdIfNeededOnMainActor() {
        switch loadState {
        case .loading, .finished: return
        case .ready:
            presentPendingAdIfPossible()
            return
        case .idle: break
        }

        let tracking = TrackingManager.shared
        guard tracking.isAdServingAllowed, tracking.isAdsSDKReady else {
            if hasResolvedAdConfiguration { finishLaunch() }
            return
        }
        let useYandex = tracking.shouldUseYandexAds
        let unitID = useYandex ? AdsId.shared.YANDEX_APP_OPEN_ID : AdsId.shared.APP_OPEN_ID
        guard !unitID.isEmpty, !AdFlowEntitlement.shared.hasActiveSubscription else {
            finishLaunch()
            return
        }

        guard AdDemand.shared.splashAllowed else {
            finishLaunch(.skipped(.splashTimeout))
            return
        }
        if let reason = AdFrequencyGovernor.shared.block(for: .splashAppOpen) {
            AdDiagnostics.opportunityDiscarded(.splashAppOpen, reason: reason)
            finishLaunch(.skipped(.policy(reason)))
            return
        }

        loadState = .loading
        loadGeneration += 1
        let generation = loadGeneration

        if useYandex {
            YandexFullscreenAdManager.shared.loadAppOpen(slot: .splashAppOpen, unitID: unitID) { [weak self] loaded in
                guard let self, self.loadGeneration == generation else { return }
                guard loaded else { self.finishLaunch(); return }
                self.loadState = .ready
                self.presentPendingAdIfPossible()
            }
            return
        }

        Task { @MainActor in
            guard loadGeneration == generation, AdDemand.shared.splashAllowed else { return }
            if let reason = AdFrequencyGovernor.shared.block(for: .splashAppOpen) {
                finishLaunch(.skipped(.policy(reason)))
                return
            }
            let trace = AdDiagnostics.begin(.splashAppOpen, provider: .google)
            loadingTrace = trace
            do {
                let request = AdRequestHelper.createRequest()
                AdDiagnostics.googleRequest(format: "AppOpen", adUnitID: unitID)
                let ad = try await AppOpenAd.load(with: unitID, request: request)
                guard loadGeneration == generation else { trace?.discard(.superseded); return }
                loadingTrace = nil
                AdDiagnostics.filled(trace, creative: ad, response: ad.responseInfo)
                appOpenAd = CachedAd(ad)
                ad.fullScreenContentDelegate = self
                loadState = .ready
                AdDiagnostics.logLoaded(ad.responseInfo, format: "AppOpen")
                presentPendingAdIfPossible()
            } catch {
                guard loadGeneration == generation else { return }
                loadingTrace = nil
                trace?.loadFailed(error)
                AdDiagnostics.logFailure(error, format: "AppOpen")
                finishLaunch(.failed(error))
            }
        }
    }

    public nonisolated func showAdIfAvailable(
        onClose: (() -> Void)? = nil,
        onAdDismissed: (() -> Void)? = nil
    ) {
        Task { @MainActor [self] in
            let ready = await AdDemand.shared.waitUntilSplashReady(timeout: 8)
            guard ready, AdDemand.shared.splashAllowed,
                  !AdFlowEntitlement.shared.hasActiveSubscription else {
                if pendingShow == nil, presentation == nil { finishLaunch() }
                onClose?()
                return
            }
            let coordinator = FullscreenCoordinator.shared
            let opportunity = coordinator.makeOpportunity(placement: .splashAppOpen, timeout: loadState == .ready ? nil : 4) { [weak self] outcome in
                self?.completeShow(outcome)
                onClose?()
                if case .dismissed = outcome { onAdDismissed?() }
            }
            guard opportunity.isPending else {
                if pendingShow == nil, presentation == nil { finishLaunch() }
                return
            }
            guard loadState != .finished, pendingShow?.isPending != true,
                  !AdFlowEntitlement.shared.hasActiveSubscription else {
                coordinator.resolve(opportunity, .skipped(.ineligible))
                return
            }
            pendingShow = opportunity
            loadAdIfNeededOnMainActor()
        }
    }

    private func completeShow(_ outcome: FullscreenOutcome) {
        if pendingShow?.isPending == false {
            pendingShow = nil
            finishLaunch(outcome)
        }
        if presentation?.isPending == false {
            presentation = nil
            presentedAppOpenAd = nil
            isShowingAd = false
            AdDemand.shared.finishLaunch()
        }
    }

    func discardExpiredAd() {
        guard loadState == .ready else { return }
        let status = TrackingManager.shared.shouldUseYandexAds
            ? YandexFullscreenAdManager.shared.appOpenCacheStatus(slot: .splashAppOpen)
            : cacheStatus(appOpenAd, lifetime: AdCacheLifetime.appOpen)
        if status == .expired { finishLaunch(.skipped(.expired)) }
    }

    private func presentPendingAdIfPossible() {
        discardExpiredAd()
        guard loadState == .ready, let pendingShow, pendingShow.isPending else { return }
        guard AdDemand.shared.splashAllowed, TrackingManager.shared.isAdServingAllowed,
              !AdFlowEntitlement.shared.hasActiveSubscription else {
            finishLaunch(.skipped(.ineligible))
            return
        }

        self.pendingShow = nil
        loadState = .finished
        presentation = pendingShow
        isShowingAd = true
        if TrackingManager.shared.shouldUseYandexAds {
            if !YandexFullscreenAdManager.shared.showAppOpen(slot: .splashAppOpen, opportunity: pendingShow) {
                YandexFullscreenAdManager.shared.discardAppOpen(slot: .splashAppOpen)
            }
        } else if let ad = appOpenAd?.creative {
            appOpenAd = nil
            guard let presenter = FullscreenCoordinator.shared.reserve(pendingShow, creative: ad) else { return }
            presentedAppOpenAd = ad
            ad.present(from: presenter)
        } else {
            FullscreenCoordinator.shared.resolve(pendingShow, .skipped(.unavailable))
        }
    }

    func invalidateCachedAd() {
        guard loadState == .loading || loadState == .ready ||
                (pendingShow != nil && AdFlowEntitlement.shared.hasActiveSubscription) else { return }
        finishLaunch(.skipped(.ineligible))
    }

    func endLaunchOpportunity(_ outcome: FullscreenOutcome = .cancelled) {
        if !isShowingAd { finishLaunch(outcome) }
    }

    private func finishLaunch(_ outcome: FullscreenOutcome = .skipped(.unavailable)) {
        guard loadState != .finished else { return }
        loadGeneration += 1
        loadState = .finished
        let reason = outcome.telemetryDiscardReason(for: .splashAppOpen) ?? .cancelled
        loadingTrace?.discard(reason)
        loadingTrace = nil
        AdDiagnostics.discard(appOpenAd, reason: reason)
        appOpenAd = nil
        let opportunity = pendingShow
        pendingShow = nil
        if TrackingManager.shared.shouldUseYandexAds {
            YandexFullscreenAdManager.shared.discardAppOpen(slot: .splashAppOpen, reason: reason)
        }
        AdDemand.shared.finishLaunch()
        if let opportunity { FullscreenCoordinator.shared.resolve(opportunity, outcome) }
    }

    private func finishPresentation(_ ad: FullScreenPresentingAd, outcome: FullscreenOutcome) {
        guard (ad as AnyObject) === presentedAppOpenAd, let presentation else { return }
        FullscreenCoordinator.shared.resolve(presentation, outcome)
    }

    public nonisolated func adWillPresentFullScreenContent(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.onMain { AdDiagnostics.presented(ad as AnyObject) }
        AdDiagnostics.event("Google", "will present format=AppOpen")
    }

    public nonisolated func adDidRecordImpression(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.onMain { AdDiagnostics.confirmed(ad as AnyObject) }
        AdDiagnostics.event("Google", "impression format=AppOpen")
    }

    public nonisolated func adDidRecordClick(_ ad: FullScreenPresentingAd) {
        AdDiagnostics.event("Google", "click format=AppOpen")
    }

    public nonisolated func ad(_ ad: FullScreenPresentingAd, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.onMain { AdDiagnostics.paid(ad as AnyObject, value: value) }
        AdDiagnostics.logPaidEvent(value, format: "AppOpen")
    }

    public nonisolated func adDidDismissFullScreenContent(_ ad: FullScreenPresentingAd) {
        Task { @MainActor in
            AdDiagnostics.event("Google", "dismissed format=AppOpen")
            finishPresentation(ad, outcome: .dismissed)
        }
    }

    public nonisolated func ad(_ ad: FullScreenPresentingAd, didFailToPresentFullScreenContentWithError error: Error) {
        Task { @MainActor in
            AdDiagnostics.error(provider: "Google", format: "AppOpen", action: "presentation", error: error)
            finishPresentation(ad, outcome: .failed(error))
        }
    }
}

extension AppOpenAdViewModel {
    public nonisolated func showAdIfAvailable(_ onClose: @escaping () -> Void) {
        showAdIfAvailable(onClose: onClose)
    }
}
