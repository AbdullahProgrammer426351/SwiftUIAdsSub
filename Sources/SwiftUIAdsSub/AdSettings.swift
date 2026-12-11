import Foundation
import FirebaseCore
import FirebaseRemoteConfig

public struct AdUnits {
    public let banner, native, interstitial, frequencyInterstitial, appOpen, frequencyAppOpen, rewarded: String

    public init(banner: String = "", native: String = "", interstitial: String = "",
                frequencyInterstitial: String = "", appOpen: String = "",
                frequencyAppOpen: String = "", rewarded: String = "") {
        self.banner = banner
        self.native = native
        self.interstitial = interstitial
        self.frequencyInterstitial = frequencyInterstitial
        self.appOpen = appOpen
        self.frequencyAppOpen = frequencyAppOpen
        self.rewarded = rewarded
    }
}

public enum AdAudienceTreatment: Sendable {
    case generalAudience
    case underAgeOfConsent
    case childDirected

    var isAgeRestricted: Bool { self != .generalAudience }
}

public struct AdSettings {
    public let google: AdUnits
    public let yandex: AdUnits?
    public let enableYandex: Bool
    public let enableMetaMediation: Bool
    public let russianMarketUsesAdsInsteadOfSubscription: Bool
    public let remoteConfigSuffix: String?
    public let audienceTreatment: AdAudienceTreatment
    /// Whether the host's AdMob setup includes Meta as an ad source.
    public let isMetaMediationConfigured: Bool
    /// Impression caps and independent cooldowns for forced fullscreen and rewarded ads.
    public let frequencyPolicy: AdFrequencyPolicy
    public let telemetrySink: (@MainActor (AdTelemetryEvent) -> Void)?

    public init(google: AdUnits, yandex: AdUnits? = nil, enableYandex: Bool = true,
                enableMetaMediation: Bool = true,
                russianMarketUsesAdsInsteadOfSubscription: Bool = false,
                remoteConfigSuffix: String? = nil) {
        self.init(google: google, yandex: yandex, enableYandex: enableYandex,
                  enableMetaMediation: enableMetaMediation,
                  russianMarketUsesAdsInsteadOfSubscription: russianMarketUsesAdsInsteadOfSubscription,
                  remoteConfigSuffix: remoteConfigSuffix, audienceTreatment: .generalAudience)
    }

    public init(google: AdUnits, yandex: AdUnits? = nil, enableYandex: Bool = true,
                enableMetaMediation: Bool = true,
                russianMarketUsesAdsInsteadOfSubscription: Bool = false,
                remoteConfigSuffix: String? = nil,
                audienceTreatment: AdAudienceTreatment,
                isMetaMediationConfigured: Bool = false) {
        self.init(google: google, yandex: yandex, enableYandex: enableYandex,
                  enableMetaMediation: enableMetaMediation,
                  russianMarketUsesAdsInsteadOfSubscription: russianMarketUsesAdsInsteadOfSubscription,
                  remoteConfigSuffix: remoteConfigSuffix, audienceTreatment: audienceTreatment,
                  isMetaMediationConfigured: isMetaMediationConfigured, frequencyPolicy: .init())
    }

    public init(google: AdUnits, yandex: AdUnits? = nil, enableYandex: Bool = true,
                enableMetaMediation: Bool = true, russianMarketUsesAdsInsteadOfSubscription: Bool = false,
                remoteConfigSuffix: String? = nil, audienceTreatment: AdAudienceTreatment = .generalAudience,
                isMetaMediationConfigured: Bool = false, frequencyPolicy: AdFrequencyPolicy,
                telemetrySink: (@MainActor (AdTelemetryEvent) -> Void)? = nil) {
        self.google = google
        self.yandex = yandex
        self.enableYandex = enableYandex
        self.enableMetaMediation = enableMetaMediation
        self.russianMarketUsesAdsInsteadOfSubscription = russianMarketUsesAdsInsteadOfSubscription
        self.remoteConfigSuffix = remoteConfigSuffix
        self.audienceTreatment = audienceTreatment
        self.isMetaMediationConfigured = isMetaMediationConfigured
        self.frequencyPolicy = frequencyPolicy
        self.telemetrySink = telemetrySink
    }

    @MainActor static var current = AdSettings(google: AdUnits())

    var usesMetaMediation: Bool { enableMetaMediation && isMetaMediationConfigured }

    @MainActor
    var canUseYandex: Bool {
        enableYandex && (yandex != nil || RegionDetectionManager.shared.debugProviderOverride() == .yandex)
    }
}

@MainActor
enum AdConfigurationLoader {
    private static let googleTest = AdUnits(
        banner: "ca-app-pub-3940256099942544/2435281174",
        native: "ca-app-pub-3940256099942544/3986624511",
        interstitial: "ca-app-pub-3940256099942544/4411468910",
        frequencyInterstitial: "ca-app-pub-3940256099942544/4411468910",
        appOpen: "ca-app-pub-3940256099942544/5575463023",
        frequencyAppOpen: "ca-app-pub-3940256099942544/5575463023",
        rewarded: "ca-app-pub-3940256099942544/1712485313"
    )
    private static let yandexTest = AdUnits(
        banner: "demo-banner-yandex", native: "demo-native-app-yandex",
        interstitial: "demo-interstitial-yandex", frequencyInterstitial: "demo-interstitial-yandex",
        appOpen: "demo-appopenad-yandex", frequencyAppOpen: "demo-appopenad-yandex",
        rewarded: "demo-rewarded-yandex"
    )
    private static let formats = [
        "bannerAdStatus", "nativeAdStatus", "interstitialAdStatus", "frequencyinterstitialAdStatus",
        "appOpenAdStatus", "frequency_appOpenAdStatus", "rewardedAdStatus"
    ]

    private enum CapOverride: Equatable {
        case absent
        case unlimited
        case capped(Int)
    }

    private static let capKeys: [(AdPlacement, String, String)] = [
        (.splashAppOpen, "splashAppOpen_sessionCap", "splashAppOpen_24hCap"),
        (.frequencyAppOpen, "frequencyAppOpen_sessionCap", "frequencyAppOpen_24hCap"),
        (.interstitial, "interstitial_sessionCap", "interstitial_24hCap"),
        (.frequencyInterstitial, "frequencyInterstitial_sessionCap", "frequencyInterstitial_24hCap")
    ]

    private static func applyFrequencyPolicyOverrides(number: (String) -> Double?) {
        func capOverride(_ key: String) -> CapOverride {
            guard let value = number(key), value.isFinite else { return .absent }
            if value < 0 { return .unlimited }
            if value >= Double(Int.max) { return .capped(Int.max) }
            return .capped(Int(value))
        }

        func resolved(_ override: CapOverride, current: Int?) -> Int? {
            switch override {
            case .absent: return current
            case .unlimited: return nil
            case .capped(let value): return value
            }
        }

        func intervalOverride(_ key: String, current: TimeInterval) -> TimeInterval {
            guard let value = number(key), value.isFinite, value >= 0 else { return current }
            return value
        }

        let current = AdFrequencyGovernor.shared.policy
        var caps = current.caps
        for (placement, sessionKey, dayKey) in capKeys {
            let sessionOverride = capOverride(sessionKey)
            let dayOverride = capOverride(dayKey)
            guard sessionOverride != .absent || dayOverride != .absent else { continue }
            let existing = caps[placement]
            let session = resolved(sessionOverride, current: existing?.perSession)
            let day = resolved(dayOverride, current: existing?.per24Hours)
            caps[placement] = session == nil && day == nil ? nil : .init(perSession: session, per24Hours: day)
        }

        AdFrequencyGovernor.shared.policy = AdFrequencyPolicy(
            caps: caps,
            fullscreenMinimumInterval: intervalOverride("fullscreenMinimumInterval", current: current.fullscreenMinimumInterval),
            foregroundMinimumBackgroundDuration: intervalOverride("foregroundMinimumBackgroundDuration", current: current.foregroundMinimumBackgroundDuration),
            splashOpportunityDuration: current.splashOpportunityDuration,
            rewardedCooldownInterval: intervalOverride("rewardedCooldownInterval", current: current.rewardedCooldownInterval)
        )
    }

    static func load() async {
        let settings = AdSettings.current
        let remote: RemoteConfig?
        if let suffix = settings.remoteConfigSuffix, FirebaseApp.app() != nil {
            let config = RemoteConfig.remoteConfig()
            var defaults = Dictionary(uniqueKeysWithValues: formats.map { ("\($0)_\(suffix)", NSNumber(value: true)) })
            defaults["enableTestAds_\(suffix)"] = NSNumber(value: false)
            defaults["enableYandexTestAds_\(suffix)"] = NSNumber(value: false)
            config.setDefaults(defaults)
            let fetchSettings = RemoteConfigSettings()
            fetchSettings.fetchTimeout = 5
            config.configSettings = fetchSettings
            remote = config
            do {
                _ = try await config.fetchAndActivate()
            } catch {
                AdDiagnostics.error(provider: "RemoteConfig", format: "configuration", action: "fetch", error: error)
            }
        } else {
            remote = nil
        }

        func value(_ key: String, default fallback: Bool) -> Bool {
            guard let remote, let suffix = settings.remoteConfigSuffix else { return fallback }
            return remote["\(key)_\(suffix)"].boolValue
        }

        func remoteNumber(_ key: String) -> Double? {
            guard let remote, let suffix = settings.remoteConfigSuffix else { return nil }
            let remoteValue = remote["\(key)_\(suffix)"]
            guard remoteValue.source == .remote else { return nil }
            let text = remoteValue.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return Double(text)
        }

        applyFrequencyPolicyOverrides(number: remoteNumber)

        var google = settings.google
        var yandex = settings.yandex ?? AdUnits()
        #if DEBUG
        let override = RegionDetectionManager.shared.debugProviderOverride()
        if override == .googleMediation || value("enableTestAds", default: false) { google = googleTest }
        if settings.enableYandex && (override == .yandex || value("enableYandexTestAds", default: false)) { yandex = yandexTest }
        #endif

        func enabled(_ key: String, _ unit: String) -> String {
            value(key, default: true) ? unit.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        }

        AdDiagnostics.configRevision += 1
        let ids = AdsId.shared
        ids.BANNER_ID = enabled("bannerAdStatus", google.banner)
        ids.NATIVE_ID = enabled("nativeAdStatus", google.native)
        ids.INTERSTITIAL_ID = enabled("interstitialAdStatus", google.interstitial)
        ids.FREQUENCY_INTERSTITIAL_ID = enabled("frequencyinterstitialAdStatus", google.frequencyInterstitial)
        ids.APP_OPEN_ID = enabled("appOpenAdStatus", google.appOpen)
        ids.FREQUENCY_APP_OPEN_ID = enabled("frequency_appOpenAdStatus", google.frequencyAppOpen)
        ids.REWARDED_ID = enabled("rewardedAdStatus", google.rewarded)
        ids.YANDEX_BANNER_ID = enabled("bannerAdStatus", yandex.banner)
        ids.YANDEX_NATIVE_ID = enabled("nativeAdStatus", yandex.native)
        ids.YANDEX_INTERSTITIAL_ID = enabled("interstitialAdStatus", yandex.interstitial)
        ids.YANDEX_FREQUENCY_INTERSTITIAL_ID = enabled("frequencyinterstitialAdStatus", yandex.frequencyInterstitial)
        ids.YANDEX_APP_OPEN_ID = enabled("appOpenAdStatus", yandex.appOpen)
        ids.YANDEX_FREQUENCY_APP_OPEN_ID = enabled("frequency_appOpenAdStatus", yandex.frequencyAppOpen)
        ids.YANDEX_REWARDED_ID = enabled("rewardedAdStatus", yandex.rewarded)
    }
}
