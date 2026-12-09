import Foundation
import GoogleMobileAds

enum AdLoadPolicy {
    static let maxAutomaticRetries = 1
    static let successInterval: TimeInterval = 5
    static let metaSuccessInterval: TimeInterval = 30
    static let baseFailureDelay: TimeInterval = 30
    static let maxFailureDelay: TimeInterval = 300
    static let metaRateLimitDelay: TimeInterval = 1800

    @MainActor
    static func isConfigured(_ placement: AdPlacement) -> Bool {
        let ids = AdsId.shared
        let useYandex = TrackingManager.shared.shouldUseYandexAds
        let unit: String
        switch placement {
        case .splashAppOpen: unit = useYandex ? ids.YANDEX_APP_OPEN_ID : ids.APP_OPEN_ID
        case .frequencyAppOpen: unit = useYandex ? ids.YANDEX_FREQUENCY_APP_OPEN_ID : ids.FREQUENCY_APP_OPEN_ID
        case .interstitial: unit = useYandex ? ids.YANDEX_INTERSTITIAL_ID : ids.INTERSTITIAL_ID
        case .frequencyInterstitial: unit = useYandex ? ids.YANDEX_FREQUENCY_INTERSTITIAL_ID : ids.FREQUENCY_INTERSTITIAL_ID
        case .rewarded: unit = useYandex ? ids.YANDEX_REWARDED_ID : ids.REWARDED_ID
        case .banner: unit = useYandex ? ids.YANDEX_BANNER_ID : ids.BANNER_ID
        case .native: unit = useYandex ? ids.YANDEX_NATIVE_ID : ids.NATIVE_ID
        }
        return !unit.isEmpty
    }

    @MainActor
    static func permitsFullscreenLoad(_ placement: AdPlacement) -> Bool {
        guard let reason = AdFrequencyGovernor.shared.block(for: placement) else { return true }
        AdDiagnostics.opportunityDiscarded(placement, reason: reason)
        return false
    }

    static func isMetaRateLimited(_ error: Error) -> Bool {
        AdDiagnostics.metaErrorCode(in: error) == 1002
    }

    static func delayAfterFailure(error: Error, failureCount: Int) -> TimeInterval {
        if isMetaRateLimited(error) { return metaRateLimitDelay }
        let exponent = max(failureCount - 1, 0)
        let delay = baseFailureDelay * pow(2, Double(exponent))
        return min(delay, maxFailureDelay)
    }

    static func intervalAfterSuccess(responseInfo: ResponseInfo?) -> TimeInterval {
        guard let winner = responseInfo?.loadedAdNetworkResponseInfo else { return successInterval }
        let names = [winner.adSourceName, winner.adNetworkClassName].compactMap { $0?.lowercased() }
        return names.contains { $0.contains("facebook") || $0.contains("meta") } ? metaSuccessInterval : successInterval
    }
}
