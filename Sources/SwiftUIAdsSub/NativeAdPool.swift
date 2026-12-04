import Foundation
import GoogleMobileAds
import UIKit

final class NativeAdPool: NSObject {
    static let shared = NativeAdPool()

    private final class UnitState {
        var isLoading = false
        var waiters: [UUID: (GoogleMobileAds.NativeAd?) -> Void] = [:]
        var loader: GoogleMobileAds.AdLoader?
        var cachedAd: GoogleMobileAds.NativeAd?
        var cachedAt: Date?
        var failureCount = 0
        var nextLoadAllowedAt: Date?
        var retryWorkItem: DispatchWorkItem?
    }

    private let maxCachedUnits = 2
    private let maxRetries = AdLoadPolicy.maxAutomaticRetries
    private let cacheTTL: TimeInterval = 300

    private var states: [String: UnitState] = [:]
    private var cacheOrder: [String] = []
    private var loaderUnits: [ObjectIdentifier: String] = [:]
    private var tokenUnits: [UUID: String] = [:]

    @discardableResult
    func request(
        adUnitID: String,
        completion: @escaping (GoogleMobileAds.NativeAd?) -> Void
    ) -> UUID {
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
            state.retryWorkItem?.cancel()
            state.retryWorkItem = nil
        }
    }

    func recycle(_ nativeAd: GoogleMobileAds.NativeAd, adUnitID: String) {
        cache(nativeAd, for: adUnitID)
    }

    @MainActor
    func invalidateAll() {
        let completions = states.values.flatMap { Array($0.waiters.values) }
        states.values.forEach {
            $0.retryWorkItem?.cancel()
            $0.retryWorkItem = nil
            $0.waiters.removeAll()
            $0.loader?.delegate = nil
            $0.loader = nil
            $0.isLoading = false
            $0.cachedAd = nil
            $0.cachedAt = nil
            $0.failureCount = 0
            $0.nextLoadAllowedAt = nil
        }
        loaderUnits.removeAll()
        tokenUnits.removeAll()
        cacheOrder.removeAll()
        completions.forEach { $0(nil) }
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
            rootViewController: UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.windows.first?.rootViewController }
                .first,
            adTypes: [.native],
            options: [options]
        )
        loader.delegate = self
        state.loader = loader
        loaderUnits[ObjectIdentifier(loader)] = adUnitID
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

        AdDiagnostics.logLoaded(nativeAd.responseInfo, format: "Native")

        guard let (token, completion) = state.waiters.first else {
            cache(nativeAd, for: adUnitID)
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
            completion(nativeAd)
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
            let state = self.state(for: adUnitID)
            state.retryWorkItem = nil
            guard !state.waiters.isEmpty, !state.isLoading else { return }
            self.startLoad(adUnitID: adUnitID, state: state)
        }

        state.retryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0), execute: workItem)
    }

    private func takeCachedAd(for adUnitID: String, state: UnitState) -> GoogleMobileAds.NativeAd? {
        guard let cachedAd = state.cachedAd else { return nil }

        if let cachedAt = state.cachedAt, Date().timeIntervalSince(cachedAt) > cacheTTL {
            state.cachedAd = nil
            state.cachedAt = nil
            cacheOrder.removeAll { $0 == adUnitID }
            return nil
        }

        state.cachedAd = nil
        state.cachedAt = nil
        cacheOrder.removeAll { $0 == adUnitID }
        return cachedAd
    }

    private func cache(_ nativeAd: GoogleMobileAds.NativeAd, for adUnitID: String) {
        let state = state(for: adUnitID)
        guard state.cachedAd == nil else { return }

        state.cachedAd = nativeAd
        state.cachedAt = Date()
        cacheOrder.removeAll { $0 == adUnitID }
        cacheOrder.append(adUnitID)

        while cacheOrder.count > maxCachedUnits {
            let evictedAdUnitID = cacheOrder.removeFirst()
            states[evictedAdUnitID]?.cachedAd = nil
            states[evictedAdUnitID]?.cachedAt = nil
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
