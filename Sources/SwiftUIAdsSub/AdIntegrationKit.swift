import Foundation

/// Portable constants for the direct Google/Meta and Yandex ad integration.
/// Keep app-specific production placement IDs in Remote Config or the host app's configuration layer.
enum AdIntegrationKit {
    enum Testing {
        static let providerOverrideEnvironmentKey = "ADS_PROVIDER_OVERRIDE"
        static let yandexOverride = "yandex"
        static let googleOverride = "google"
    }

    enum RemoteConfigKey {
        static let yandexTestAds = "enableYandexTestAds_OC"
    }

    enum YandexDemoPlacement {
        static let banner = "demo-banner-yandex"
        static let native = "demo-native-app-yandex"
        static let interstitial = "demo-interstitial-yandex"
        static let appOpen = "demo-appopenad-yandex"
    }
}
