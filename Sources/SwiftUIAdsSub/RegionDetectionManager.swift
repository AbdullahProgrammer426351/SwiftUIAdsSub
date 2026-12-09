import Foundation

struct AdProviderSelection {
    struct Decision {
        let candidate: RegionDetectionManager.AdProvider
        let active: RegionDetectionManager.AdProvider
        let regionMatch: Bool
        let timezoneMatch: Bool
        let languageMatch: Bool
        let didApplyCandidate: Bool
    }

    static func decide(
        regionIdentifier: String,
        timezoneIdentifier: String,
        languageCode: String,
        russianTimeZones: Set<String>,
        overrideProvider: RegionDetectionManager.AdProvider?,
        currentProvider: RegionDetectionManager.AdProvider,
        hasSelectedProvider: Bool,
        isLocked: Bool
    ) -> Decision {
        let regionMatch = regionIdentifier.uppercased() == "RU"
        let timezoneMatch = russianTimeZones.contains(timezoneIdentifier)
        let languageMatch = languageCode.lowercased() == "ru"
        let automaticCandidate: RegionDetectionManager.AdProvider = regionMatch || timezoneMatch
            ? .yandex
            : .googleMediation
        let candidate = overrideProvider ?? automaticCandidate
        let canApplyCandidate = !hasSelectedProvider || !isLocked

        return Decision(
            candidate: candidate,
            active: canApplyCandidate ? candidate : currentProvider,
            regionMatch: regionMatch,
            timezoneMatch: timezoneMatch,
            languageMatch: languageMatch,
            didApplyCandidate: canApplyCandidate
        )
    }
}

/// Classifies device settings only; it does not determine physical location.
@MainActor
final class RegionDetectionManager {
    static let shared = RegionDetectionManager()

    enum AdProvider: String { case googleMediation, yandex }

    private let russianTimeZones: Set<String> = [
        "Europe/Kaliningrad", "Europe/Moscow", "Europe/Simferopol", "Europe/Kirov", "Europe/Volgograd",
        "Asia/Yekaterinburg", "Asia/Omsk", "Asia/Novosibirsk", "Asia/Barnaul", "Asia/Tomsk", "Asia/Novokuznetsk",
        "Asia/Krasnoyarsk", "Asia/Irkutsk", "Asia/Chita", "Asia/Yakutsk", "Asia/Khandyga", "Asia/Vladivostok",
        "Asia/Ust-Nera", "Asia/Magadan", "Asia/Sakhalin", "Asia/Srednekolymsk", "Asia/Kamchatka", "Asia/Anadyr"
    ]

    private(set) var provider: AdProvider = .googleMediation
    private var didSelectProvider = false
    private init() {}

    @discardableResult
    func selectProviderAtLaunch() -> AdProvider {
        evaluate(allowChange: !TrackingManager.shared.isAdsSessionActive)
    }

    @discardableResult
    func reevaluateForForeground() -> AdProvider {
        evaluate(allowChange: !TrackingManager.shared.isAdsSessionActive)
    }

    private func evaluate(allowChange: Bool) -> AdProvider {
        let timezone = TimeZone.current.identifier
        let region = Locale.current.region?.identifier ?? ""
        let language = Locale.preferredLanguages.first.flatMap {
            Locale(identifier: $0).language.languageCode?.identifier
        } ?? ""
        let debugOverride = debugProviderOverride()
        let decision = AdProviderSelection.decide(
            regionIdentifier: region,
            timezoneIdentifier: timezone,
            languageCode: language,
            russianTimeZones: russianTimeZones,
            overrideProvider: debugOverride,
            currentProvider: provider,
            hasSelectedProvider: didSelectProvider,
            isLocked: !allowChange
        )
        let displayedRegion = region.isEmpty ? "unavailable" : region
        let displayedLanguage = language.isEmpty ? "unavailable" : language

        if decision.didApplyCandidate {
            provider = decision.active == .yandex && !AdSettings.current.canUseYandex ? .googleMediation : decision.active
            didSelectProvider = true
        }
        let reason: String
        if debugOverride != nil {
            reason = "DEBUG scheme override selected the candidate"
        } else if decision.regionMatch && decision.timezoneMatch {
            reason = "Russian region and recognized Russian timezone matched"
        } else if decision.regionMatch {
            reason = "Russian region matched"
        } else if decision.timezoneMatch {
            reason = "recognized Russian timezone matched"
        } else {
            reason = "neither Russian region nor recognized Russian timezone matched; language is diagnostic only"
        }
        AdDiagnostics.event("Region", "timezone=\(timezone), region=\(displayedRegion), language=\(displayedLanguage)")
        AdDiagnostics.event("Region", "russiaSignals timezone=\(decision.timezoneMatch), region=\(decision.regionMatch), languageDiagnosticOnly=\(decision.languageMatch)")
        AdDiagnostics.event(
            "Provider",
            "selectionRule=regionRU_OR_recognizedRussianTimezone, debugOverride=\(debugOverride != nil), candidate=\(decision.candidate.rawValue), active=\(provider.rawValue), locked=\(!decision.didApplyCandidate), candidateReason=\(reason)"
        )
        return provider
    }

    func debugProviderOverride() -> AdProvider? {
        #if DEBUG
        switch ProcessInfo.processInfo.environment[AdIntegrationKit.Testing.providerOverrideEnvironmentKey]?.lowercased() {
        case AdIntegrationKit.Testing.yandexOverride:
            return .yandex
        case AdIntegrationKit.Testing.googleOverride:
            return .googleMediation
        default:
            return nil
        }
        #else
        return nil
        #endif
    }
}
