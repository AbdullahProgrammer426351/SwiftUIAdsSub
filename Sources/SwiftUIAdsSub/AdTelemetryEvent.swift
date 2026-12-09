import Foundation

public enum AdPlacement: String, CaseIterable, Hashable, Sendable {
    case splashAppOpen, frequencyAppOpen, interstitial, frequencyInterstitial, rewarded, banner, native

    var isFullscreen: Bool { self != .banner && self != .native }
}

public struct AdTelemetryEvent: Sendable {
    public enum Provider: String, Sendable { case google, metaMediated, yandex }
    public enum Origin: String, Sendable { case libraryRequest, sdkRefresh, opportunity }
    public enum DiscardReason: String, Sendable {
        case expiredTTL, frequencyCapped, cooldownActive, noActiveScene
        case consentOrEntitlementChanged, superseded, splashTimeout
        case busy, unavailable, cancelled, presentationFailed, timeout, insufficientBackgroundTime
    }

    public enum Kind: Sendable {
        case requestStarted, filled, loadFailed(code: Int, domain: String)
        case showRequested, presented, impressionConfirmed
        case paidValue(value: Decimal, currency: String, precision: String)
        case discarded(reason: DiscardReason)
    }

    public let requestID: UUID
    public let placement: AdPlacement
    public let provider: Provider
    public let origin: Origin
    public let configRevision: UInt64
    /// Seconds since request start or first observed SDK activity.
    public let elapsed: TimeInterval
    public let kind: Kind
}

public struct AdDebugStateSnapshot: Sendable {
    public struct Counts: Sendable {
        public let session: Int
        public let rolling24Hours: Int
    }
    public let cacheAges: [AdPlacement: [TimeInterval]]
    public let activeReservation: AdPlacement?
    public let capCounters: [AdPlacement: Counts]
    public let retryEligible: [AdPlacement: Bool]
}
