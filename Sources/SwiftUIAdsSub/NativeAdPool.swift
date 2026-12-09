import Foundation
import GoogleMobileAds
import UIKit

@MainActor
final class NativeAdPool: NSObject {
    static let shared = NativeAdPool()

    @MainActor
    private final class UnitState {
        var isLoading = false
        var waiters: [UUID: (CachedAd<GoogleMobileAds.NativeAd>?) -> Void] = [:]
        var loader: GoogleMobileAds.AdLoader?
        var trace: AdRequestTrace?
        var cachedAd: CachedAd<GoogleMobileAds.NativeAd>?
        var failureCount = 0
        var nextLoadAllowedAt: Date?
        var retryWorkItem: DispatchWorkItem?
    }

    private let maxCachedUnits = 2
    private let maxRetries = AdLoadPolicy.maxAutomaticRetries

    private var states: [String: UnitState] = [:]
    private var cacheOrder: [String] = []
    private var loaderUnits: [ObjectIdentifier: String] = [:]
    private var tokenUnits: [UUID: String] = [:]

    var cacheAges: [TimeInterval] { states.values.compactMap { $0.cachedAd?.age } }

    @discardableResult
    func request(
        adUnitID: String,
        completion: @escaping (CachedAd<GoogleMobileAds.NativeAd>?) -> Void
    ) -> UUID {
        pruneStaleStates()
        let token = UUID()
        let state = state(for: adUnitID)

        if let cachedAd = takeCachedAd(for: adUnitID, state: state) {
            #if DEBUG
            AdDiagnostics.event("Native", "cache hit unit=\(adUnitID)")
            #endif
            DispatchQueue.main.async {
                completion(cachedAd)
            }
            return token
        }

        state.waiters[token] = completion
        tokenUnits[token] = adUnitID

        #if DEBUG
        AdDiagnostics.event(
            "Native",
            "request queued unit=\(adUnitID), waiters=\(state.waiters.count), loading=\(state.isLoading), retryPending=\(state.retryWorkItem != nil)"
        )
        #endif

        guard !state.isLoading, state.retryWorkItem == nil else { return token }

        startLoad(adUnitID: adUnitID, state: state)
        return token
    }

    func cancel(token: UUID) {
        guard let adUnitID = tokenUnits.removeValue(forKey: token),
              let state = states[adUnitID] else { return }

        state.waiters.removeValue(forKey: token)

        #if DEBUG
        AdDiagnostics.event(
            "Native",
            "request cancelled unit=\(adUnitID), waiters=\(state.waiters.count), loading=\(state.isLoading)"
        )
        #endif

        if state.waiters.isEmpty {
            detachLoader(state)
            pruneStaleStates()
        }
    }

    func recycle(_ nativeAd: CachedAd<GoogleMobileAds.NativeAd>, adUnitID: String) {
        cache(nativeAd, for: adUnitID)
    }

    func invalidateAll() {
        let completions = states.values.flatMap { Array($0.waiters.values) }
        for state in states.values {
            AdDiagnostics.discard(state.cachedAd, reason: .consentOrEntitlementChanged)
            detachLoader(state, reason: .consentOrEntitlementChanged)
        }
        states.removeAll()
        tokenUnits.removeAll()
        cacheOrder.removeAll()
        completions.forEach { $0(nil) }
    }

    private func detachLoader(_ state: UnitState, reason: AdTelemetryEvent.DiscardReason = .cancelled) {
        state.trace?.discard(reason)
        state.trace = nil
        state.retryWorkItem?.cancel()
        state.retryWorkItem = nil
        if let loader = state.loader {
            loaderUnits.removeValue(forKey: ObjectIdentifier(loader))
            loader.delegate = nil
        }
        state.loader = nil
        state.isLoading = false
    }

    func pruneStaleStates() {
        for (unitID, state) in states {
            if state.cachedAd?.isExpired(after: AdCacheLifetime.standard) == true {
                AdDiagnostics.discard(state.cachedAd, reason: .expiredTTL)
                state.cachedAd = nil
                cacheOrder.removeAll { $0 == unitID }
            }
            if state.waiters.isEmpty, !state.isLoading, state.cachedAd == nil,
               state.nextLoadAllowedAt.map({ $0 <= Date() }) ?? true {
                states[unitID] = nil
            }
        }
    }

    private func state(for adUnitID: String) -> UnitState {
        if let state = states[adUnitID] {
            return state
        }
        let state = UnitState()
        states[adUnitID] = state
        return state
    }

    private func startLoad(adUnitID: String, state: UnitState) {
        guard !state.isLoading, !state.waiters.isEmpty else { return }

        if let nextLoadAllowedAt = state.nextLoadAllowedAt,
           nextLoadAllowedAt > Date() {
            scheduleRetry(
                adUnitID: adUnitID,
                state: state,
                delay: nextLoadAllowedAt.timeIntervalSinceNow
            )
            return
        }

        guard TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              TrackingManager.shared.shouldUseGoogleAds,
              !AdFlowEntitlement.shared.hasActiveSubscription,
              !adUnitID.isEmpty else {
            #if DEBUG
            AdDiagnostics.event("Native", "load deferred unit=\(adUnitID), sdkOrProviderNotReady")
            #endif
            return
        }

        state.retryWorkItem?.cancel()
        state.retryWorkItem = nil
        state.isLoading = true

        AdDiagnostics.googleRequest(format: "Native", adUnitID: adUnitID)

        let options = GoogleMobileAds.NativeAdMediaAdLoaderOptions()
        options.mediaAspectRatio = .any

        let loader = GoogleMobileAds.AdLoader(
            adUnitID: adUnitID,
            rootViewController: FullscreenCoordinator.unambiguousActiveWindow?.rootViewController,
            adTypes: [.native],
            options: [options]
        )
        loader.delegate = self
        state.loader = loader
        loaderUnits[ObjectIdentifier(loader)] = adUnitID
        state.trace = AdDiagnostics.begin(.native, provider: .google)
        loader.load(AdRequestHelper.createRequest())
    }

    private func handleLoaded(adUnitID: String, nativeAd: GoogleMobileAds.NativeAd) {
        let state = state(for: adUnitID)
        state.isLoading = false
        state.loader = nil
        state.failureCount = 0
        state.nextLoadAllowedAt = Date().addingTimeInterval(
            AdLoadPolicy.intervalAfterSuccess(responseInfo: nativeAd.responseInfo)
        )
        state.retryWorkItem?.cancel()
        state.retryWorkItem = nil

        AdDiagnostics.filled(state.trace, creative: nativeAd, response: nativeAd.responseInfo)
        state.trace = nil
        AdDiagnostics.logLoaded(nativeAd.responseInfo, format: "Native")

        let cachedAd = CachedAd(nativeAd)
        guard let (token, completion) = state.waiters.first else {
            cache(cachedAd, for: adUnitID)
            return
        }

        state.waiters.removeValue(forKey: token)
        tokenUnits.removeValue(forKey: token)

        #if DEBUG
        AdDiagnostics.event(
            "Native",
            "loaded unit=\(adUnitID), delivering=true, remainingWaiters=\(state.waiters.count)"
        )
        #endif

        DispatchQueue.main.async {
            completion(cachedAd)
        }

        if !state.waiters.isEmpty {
            startLoad(adUnitID: adUnitID, state: state)
        }
    }

    private func handleFailure(adUnitID: String, error: Error) {
        let state = state(for: adUnitID)
        state.isLoading = false
        state.loader = nil
        state.failureCount += 1

        let delay = AdLoadPolicy.delayAfterFailure(
            error: error,
            failureCount: state.failureCount
        )
        state.nextLoadAllowedAt = Date().addingTimeInterval(delay)
        let shouldStop = AdLoadPolicy.isMetaRateLimited(error) || state.failureCount > maxRetries

        state.trace?.loadFailed(error)
        state.trace = nil
        AdDiagnostics.logFailure(error, format: "Native")

        guard !state.waiters.isEmpty else {
            if shouldStop {
                state.failureCount = 0
            }
            return
        }

        if shouldStop {
            let waiters = state.waiters
            state.waiters.removeAll()
            waiters.keys.forEach { tokenUnits.removeValue(forKey: $0) }
            state.failureCount = 0

            #if DEBUG
            AdDiagnostics.event(
                "Native",
                "failed unit=\(adUnitID), retriesExhausted=true, cooldown=\(String(format: "%.1fs", delay)), waiters=\(waiters.count)"
            )
            #endif

            DispatchQueue.main.async {
                waiters.values.forEach { $0(nil) }
            }
            return
        }

        #if DEBUG
        AdDiagnostics.event(
            "Native",
            "failed unit=\(adUnitID), attempt=\(state.failureCount), retryIn=\(String(format: "%.1fs", delay))"
        )
        #endif

        scheduleRetry(adUnitID: adUnitID, state: state, delay: delay)
    }

    private func scheduleRetry(adUnitID: String, state: UnitState, delay: TimeInterval) {
        state.retryWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard let state = self.states[adUnitID] else { return }
            state.retryWorkItem = nil
            guard !state.waiters.isEmpty, !state.isLoading else { return }
            self.startLoad(adUnitID: adUnitID, state: state)
        }

        state.retryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0), execute: workItem)
    }

    private func takeCachedAd(for adUnitID: String, state: UnitState) -> CachedAd<GoogleMobileAds.NativeAd>? {
        guard let cachedAd = state.cachedAd else { return nil }
        state.cachedAd = nil
        cacheOrder.removeAll { $0 == adUnitID }
        return cachedAd.isExpired(after: AdCacheLifetime.standard) ? nil : cachedAd
    }

    private func cache(_ nativeAd: CachedAd<GoogleMobileAds.NativeAd>, for adUnitID: String) {
        guard !nativeAd.isExpired(after: AdCacheLifetime.standard) else {
            AdDiagnostics.discard(nativeAd, reason: .expiredTTL)
            return
        }
        pruneStaleStates()
        let state = state(for: adUnitID)
        guard state.cachedAd == nil else {
            AdDiagnostics.discard(nativeAd, reason: .superseded)
            return
        }

        state.cachedAd = nativeAd
        cacheOrder.removeAll { $0 == adUnitID }
        cacheOrder.append(adUnitID)

        while cacheOrder.count > maxCachedUnits {
            let evictedAdUnitID = cacheOrder.removeFirst()
            AdDiagnostics.discard(states[evictedAdUnitID]?.cachedAd, reason: .superseded)
            states[evictedAdUnitID]?.cachedAd = nil
            pruneStaleStates()
        }

        #if DEBUG
        AdDiagnostics.event("Native", "cached unit=\(adUnitID), cachedUnits=\(cacheOrder.count)")
        #endif
    }
}

extension NativeAdPool: GoogleMobileAds.AdLoaderDelegate, GoogleMobileAds.NativeAdLoaderDelegate {
    func adLoader(
        _ adLoader: GoogleMobileAds.AdLoader,
        didReceive nativeAd: GoogleMobileAds.NativeAd
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let adUnitID = self.loaderUnits.removeValue(forKey: ObjectIdentifier(adLoader)) else {
                return
            }
            self.handleLoaded(adUnitID: adUnitID, nativeAd: nativeAd)
        }
    }

    func adLoader(
        _ adLoader: GoogleMobileAds.AdLoader,
        didFailToReceiveAdWithError error: Error
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let adUnitID = self.loaderUnits.removeValue(forKey: ObjectIdentifier(adLoader)) else {
                return
            }
            self.handleFailure(adUnitID: adUnitID, error: error)
        }
    }
}
