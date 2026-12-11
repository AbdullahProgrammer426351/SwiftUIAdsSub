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

The original `AdSettings` initializer uses general-audience treatment. For an age-restricted audience, pass `audienceTreatment: .childDirected` or `audienceTreatment: .underAgeOfConsent` when creating `AdSettings`. Both options tag the UMP request, enable age restrictions for Yandex, and skip the ATT prompt. Google receives child or teen treatment respectively.

If your AdMob setup uses Meta, pass `isMetaMediationConfigured: true` with the audience-treatment initializer. Pass `audienceTreatment: .generalAudience` for a general audience. The library checks Meta Additional Consent only when the host declares Meta configured and enables mediation.

Set a Remote Config suffix to enable the existing keys. For a suffix of `myapp`, the keys are:

- `bannerAdStatus_myapp`, `nativeAdStatus_myapp`, `interstitialAdStatus_myapp`, `frequencyinterstitialAdStatus_myapp`
- `appOpenAdStatus_myapp`, `frequency_appOpenAdStatus_myapp`, `rewardedAdStatus_myapp`
- `enableTestAds_myapp`, `enableYandexTestAds_myapp` in debug builds

Ad formats default to enabled when the corresponding placement ID is supplied. Debug builds can also set the Xcode scheme environment variable `ADS_PROVIDER_OVERRIDE` to `google` or `yandex` to select that provider and its built-in test units. Production builds use app-supplied placement IDs.

### Banner refresh

`BannerAd()` uses the SDK and dashboard refresh policy. If automatic refresh is disabled for the placement, use `BannerAd(refreshPolicy: .retryOnFailure)` to allow two retries while visible. Google banners use the large anchored adaptive size by default. For compact placements, use `BannerAd(sizeMode: .inlineAdaptive(maxHeight: 60))`; the large adaptive mode remains the default.

Fullscreen calls use the single active key window. In multi-window use, a call with more than one active key window safely skips presentation. A delayed fullscreen request is tied to the screen that was visible when the call began.

### Demand-driven fullscreen ads

`start()` resolves configuration and consent, then opens the splash opportunity once consent/ATT and SDK initialization finish. Call `completeLaunch()` when your app leaves its launch screen. With no explicit call, the opportunity ends after its configured deadline or when the splash placement resolves. If the launch UI must wait before requesting the splash, call `waitUntilConsentAndSDKReady(timeout:)` first. Foreground App Open warms after launch. Keep calling `sceneDidBecomeActive()` from the host's activation hook. The library records background entry from UIKit and consumes each sufficiently long background interval once per scene.

Register an interstitial or rewarded screen while it is reachable. Use a different placement ID for screens that can be active independently.

```swift
monetization.setInterstitialPlacementActive(true, placementID: "export")
monetization.setInterstitialPlacementActive(false, placementID: "export")

monetization.prepareRewarded(placementID: "credits")
monetization.setRewardedPlacementActive(false, placementID: "credits")
```

`frequency: true` selects the frequency interstitial slot. The existing `showAd` can warm one ad for the next opportunity when its cache is empty. `showAdWhenReady` and an explicit rewarded tap can wait briefly for a fill in the same scene. Cap and cooldown checks apply to both SDK loads and shows.

| Placement | Per app session | Rolling 24 hours |
| --- | ---: | ---: |
| Splash App Open | 1 | 3 |
| Foreground App Open | 2 | 5 |
| Interstitial | 4 | 10 |
| Frequency interstitial | 2 | 5 |
| Rewarded | Unlimited | Unlimited |

The default 35-second fullscreen cooldown applies to splash App Open, foreground App Open, interstitial, and frequency interstitial. Rewarded uses an independent cooldown of 0 seconds by default. To set a rewarded interval, pass `frequencyPolicy: .init(rewardedCooldownInterval: 15)` in `AdSettings`. Any configured rewarded impression caps still apply, and the shared presentation lock allows one fullscreen ad on screen at a time.

Foreground App Open requires 30 seconds of background time by default. The splash opportunity defaults to 10 seconds. Session counters reset on process restart. Confirmed impressions and pacing timestamps persist in local app preferences.

With a Remote Config suffix, the following optional keys override host pacing and caps. Absent, empty, or non-numeric values keep the host value. For caps, negative means unlimited and `0` means a hard zero cap. Intervals ignore negative values.

- `fullscreenMinimumInterval_<suffix>`, `foregroundMinimumBackgroundDuration_<suffix>`, `rewardedCooldownInterval_<suffix>`
- `splashAppOpen_sessionCap_<suffix>`, `splashAppOpen_24hCap_<suffix>`
- `frequencyAppOpen_sessionCap_<suffix>`, `frequencyAppOpen_24hCap_<suffix>`
- `interstitial_sessionCap_<suffix>`, `interstitial_24hCap_<suffix>`
- `frequencyInterstitial_sessionCap_<suffix>`, `frequencyInterstitial_24hCap_<suffix>`

### Telemetry and debugging

Pass `telemetrySink:` together with `frequencyPolicy:` in `AdSettings`, or install a sink using `monetization.setAdTelemetrySink`. The sink receives structured events on the main actor. Correlate by `requestID` and distinguish library-issued requests from SDK-managed banner refreshes and rejected opportunities using `origin`. For SDK refresh, elapsed time begins at the first observed SDK callback. A Google request that fills through Meta reports `.metaMediated` from fill onward. The event payload excludes unit IDs, consent strings, account identifiers, and raw SDK payloads.

Use `debugStateSnapshot()` for fullscreen and Google native-pool cache ages, the active fullscreen placement, impression counters, and current fullscreen retry eligibility.
