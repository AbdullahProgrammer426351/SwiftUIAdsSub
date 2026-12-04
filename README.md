# SwiftUIAdsSub

An iOS 16+ Swift package for consent, ads, and StoreKit 2. The app supplies production IDs and owns its paywalls, purchase messages, and navigation.

## Set up

Add the package to the app target in Xcode. Set `GADApplicationIdentifier` and the required privacy and SKAdNetwork entries in the **app's** Info.plist. Include your app's `GoogleService-Info.plist` if you use Firebase Remote Config. Configure UMP for the app and enable Meta bidding on the applicable ad units in the AdMob dashboard.

Keep one instance for the app's lifetime:

```swift
import SwiftUIAdsSub

@MainActor
enum AppMonetization {
    static let shared = Monetization(
        ads: AdSettings(
            google: AdUnits(banner: "YOUR_GOOGLE_BANNER_UNIT"),
            yandex: AdUnits(banner: "YOUR_YANDEX_BANNER_UNIT"),
            remoteConfigSuffix: "myapp"
        ),
        productIDs: ["myapp.monthly", "myapp.yearly"]
    )
}
```

Call `await AppMonetization.shared.start()` from the first view's `.task`. Call `sceneDidBecomeActive()` on a return from the background if using foreground app open ads. Render an ad placement with `BannerAd()` or `NativeAdSwiftUIView()`, or use `InterstitialAdViewModel.shared.showAd { ... }` to continue after an interstitial. Use `subscriptions` to fetch products, purchase, restore, and observe `activeProductIDs`.

## Ad selection and Remote Config

The app uses direct Yandex when the device region is Russia or its time zone matches the Russia list and Yandex units are configured. It otherwise uses AdMob. Set `enableYandex: false` to select AdMob for every market. If `russianMarketUsesAdsInsteadOfSubscription` is enabled, use `hasPremiumAccess` for feature gating and `subscriptions.hasActiveSubscription` for paid status. Paid subscribers skip ad placements.

Set `enableMetaMediation: false` before startup to skip mediation adapter initialization. Use AdMob-only ad units for that configuration so the AdMob dashboard does not request Meta bids.

Set a Remote Config suffix to enable the existing keys. For a suffix of `myapp`, the keys are:

- `bannerAdStatus_myapp`, `nativeAdStatus_myapp`, `interstitialAdStatus_myapp`, `frequencyinterstitialAdStatus_myapp`
- `appOpenAdStatus_myapp`, `frequency_appOpenAdStatus_myapp`, `rewardedAdStatus_myapp`
- `enableTestAds_myapp`, `enableYandexTestAds_myapp` in debug builds

Ad formats default to enabled when the corresponding placement ID is supplied. Debug builds can also set the Xcode scheme environment variable `ADS_PROVIDER_OVERRIDE` to `google` or `yandex` to select that provider and its built-in test units. Production builds use app-supplied placement IDs.
