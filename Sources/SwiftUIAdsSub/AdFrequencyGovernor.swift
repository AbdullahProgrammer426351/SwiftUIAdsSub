import Foundation

public struct AdFrequencyPolicy: Sendable {
    public struct Cap: Sendable {
        public let perSession: Int?
        public let per24Hours: Int?

        public init(perSession: Int? = nil, per24Hours: Int? = nil) {
            self.perSession = perSession.map { max(0, $0) }
            self.per24Hours = per24Hours.map { max(0, $0) }
        }
    }

    public let caps: [AdPlacement: Cap]
    /// Minimum time between forced fullscreen impressions.
    public let fullscreenMinimumInterval: TimeInterval
    /// Minimum time between rewarded impressions. Defaults to zero.
    public let rewardedCooldownInterval: TimeInterval
    public let foregroundMinimumBackgroundDuration: TimeInterval
    public let splashOpportunityDuration: TimeInterval

    public static let defaultCaps: [AdPlacement: Cap] = [
        .splashAppOpen: .init(perSession: 1, per24Hours: 3),
        .frequencyAppOpen: .init(perSession: 2, per24Hours: 5),
        .interstitial: .init(perSession: 4, per24Hours: 10),
        .frequencyInterstitial: .init(perSession: 2, per24Hours: 5)
    ]

    public init(caps: [AdPlacement: Cap] = Self.defaultCaps,
                fullscreenMinimumInterval: TimeInterval = 35,
                foregroundMinimumBackgroundDuration: TimeInterval = 30,
                splashOpportunityDuration: TimeInterval = 10) {
        self.init(caps: caps, fullscreenMinimumInterval: fullscreenMinimumInterval,
                  foregroundMinimumBackgroundDuration: foregroundMinimumBackgroundDuration,
                  splashOpportunityDuration: splashOpportunityDuration, rewardedCooldownInterval: 0)
    }

    public init(caps: [AdPlacement: Cap] = Self.defaultCaps,
                fullscreenMinimumInterval: TimeInterval = 35,
                foregroundMinimumBackgroundDuration: TimeInterval = 30,
                splashOpportunityDuration: TimeInterval = 10,
                rewardedCooldownInterval: TimeInterval) {
        self.caps = caps.filter { $0.key.isFullscreen }
        self.fullscreenMinimumInterval = Self.interval(fullscreenMinimumInterval, fallback: 35)
        self.rewardedCooldownInterval = Self.interval(rewardedCooldownInterval, fallback: 0)
        self.foregroundMinimumBackgroundDuration = Self.interval(foregroundMinimumBackgroundDuration, fallback: 30)
        self.splashOpportunityDuration = Self.interval(splashOpportunityDuration, fallback: 10)
    }

    private static func interval(_ value: TimeInterval, fallback: TimeInterval) -> TimeInterval {
        value.isFinite ? max(0, value) : fallback
    }
}

@MainActor
final class AdFrequencyGovernor {
    static let shared = AdFrequencyGovernor()

    private enum PacingGroup: String {
        case forced, rewarded

        init(placement: AdPlacement) {
            self = placement == .rewarded ? .rewarded : .forced
        }
    }

    private let defaults: UserDefaults
    private let storageKey = "SwiftUIAdsSub.fullscreenImpressions.v1"
    private var history: [String: [TimeInterval]]
    private var session: [AdPlacement: Int] = [:]
    private var lastImpressions: [PacingGroup: ContinuousClock.Instant] = [:]
    private var lastPersistedImpressions: [String: TimeInterval]
    var policy = AdFrequencyPolicy()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.dictionary(forKey: storageKey)
        history = stored?["history"] as? [String: [TimeInterval]] ?? [:]
        if let saved = stored?["lastByPacingGroup"] as? [String: TimeInterval] {
            lastPersistedImpressions = saved
        } else {
            // Older versions used a shared timestamp. Recover each format group's time from its history.
            lastPersistedImpressions = [:]
            for placement in AdPlacement.allCases where placement.isFullscreen {
                guard let latest = history[placement.rawValue]?.max() else { continue }
                let key = PacingGroup(placement: placement).rawValue
                lastPersistedImpressions[key] = max(lastPersistedImpressions[key] ?? latest, latest)
            }
        }
    }

    func block(for placement: AdPlacement) -> AdTelemetryEvent.DiscardReason? {
        guard placement.isFullscreen else { return nil }
        let counts = counts(for: placement)
        if let cap = policy.caps[placement],
           cap.perSession.map({ counts.session >= $0 }) == true ||
            cap.per24Hours.map({ counts.rolling24Hours >= $0 }) == true {
            return .frequencyCapped
        }
        return cooldown(for: placement) > 0 ? .cooldownActive : nil
    }

    func cooldown(for placement: AdPlacement) -> TimeInterval {
        guard placement.isFullscreen else { return 0 }
        let group = PacingGroup(placement: placement)
        let minimum = group == .rewarded ? policy.rewardedCooldownInterval : policy.fullscreenMinimumInterval
        guard minimum > 0 else { return 0 }
        if let lastImpression = lastImpressions[group] {
            return max(0, minimum - lastImpression.duration(to: .now).adSeconds)
        }
        guard let lastWall = lastPersistedImpressions[group.rawValue] else { return 0 }
        return max(0, minimum - max(0, Date().timeIntervalSince1970 - lastWall))
    }

    func recordImpression(_ placement: AdPlacement) {
        guard placement.isFullscreen else { return }
        let now = Date().timeIntervalSince1970
        prune(now: now)
        session[placement, default: 0] += 1
        let group = PacingGroup(placement: placement)
        lastImpressions[group] = .now
        lastPersistedImpressions[group.rawValue] = now
        history[placement.rawValue, default: []].append(now)
        defaults.set(["history": history, "lastByPacingGroup": lastPersistedImpressions], forKey: storageKey)
    }

    func counts(for placement: AdPlacement) -> AdDebugStateSnapshot.Counts {
        prune(now: Date().timeIntervalSince1970)
        return .init(session: session[placement, default: 0], rolling24Hours: history[placement.rawValue]?.count ?? 0)
    }

    private func prune(now: TimeInterval) {
        for (placement, timestamps) in history {
            let remaining = timestamps.filter { $0 > now - 86_400 }
            if remaining.count != timestamps.count { history[placement] = remaining.isEmpty ? nil : remaining }
        }
    }
}

extension Duration {
    var adSeconds: TimeInterval {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
