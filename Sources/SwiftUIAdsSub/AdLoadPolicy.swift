import Foundation
import GoogleMobileAds

enum AdLoadPolicy {
    static let maxAutomaticRetries = 1
    static let successInterval: TimeInterval = 5
    static let metaSuccessInterval: TimeInterval = 30
    static let baseFailureDelay: TimeInterval = 30
    static let maxFailureDelay: TimeInterval = 300
    static let metaRateLimitDelay: TimeInterval = 1800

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
