#if os(iOS)
import UIKit
import YandexMobileAds

@MainActor
final class YandexFullscreenAdManager: NSObject, InterstitialAdDelegate, AppOpenAdDelegate {
    static let shared = YandexFullscreenAdManager()
    enum Slot: Hashable { case interstitial, frequencyInterstitial, splashAppOpen, frequencyAppOpen }

    private var interstitialLoaders: [Slot: InterstitialAdLoader] = [:]
    private var interstitialAds: [Slot: YandexMobileAds.InterstitialAd] = [:]
    // Keep a strong reference while an ad is on screen. The SDK delegate is the
    // only reliable point at which navigation continuations may be released.
    private var presentedInterstitialAds: [Slot: YandexMobileAds.InterstitialAd] = [:]
    private var appOpenLoaders: [Slot: AppOpenAdLoader] = [:]
    private var appOpenAds: [Slot: YandexMobileAds.AppOpenAd] = [:]
    // Same as interstitials: the presented ad must outlive the show call,
    // otherwise the dismiss delegate never fires and continuations hang.
    private var presentedAppOpenAds: [Slot: YandexMobileAds.AppOpenAd] = [:]
    private var interstitialLoadCompletions: [Slot: [(Bool) -> Void]] = [:]
    private var appOpenLoadCompletions: [Slot: [(Bool) -> Void]] = [:]
    private var dismissHandlers: [Slot: () -> Void] = [:]
    private var showingInterstitialSlot: Slot?
    private var showingAppOpenSlot: Slot?
    private var loadGeneration = 0

    func loadInterstitial(slot: Slot, unitID: String, completion: ((Bool) -> Void)? = nil) {
        if let completion {
            interstitialLoadCompletions[slot, default: []].append(completion)
        }
        if interstitialAds[slot] != nil {
            resolveInterstitialLoad(for: slot, success: true)
            return
        }
        guard canRequest, !unitID.isEmpty else {
            AdDiagnostics.event("Yandex", "load skipped format=\(slot), servingAllowed=\(TrackingManager.shared.isAdServingAllowed), sdkReady=\(TrackingManager.shared.isAdsSDKReady), selected=\(TrackingManager.shared.shouldUseYandexAds), unitIDPresent=\(!unitID.isEmpty), alreadyLoaded=\(interstitialAds[slot] != nil)")
            resolveInterstitialLoad(for: slot, success: false)
            return
        }
        // A request is already in flight. Its completion will resolve all callers.
        guard interstitialLoaders[slot] == nil else { return }
        AdDiagnostics.request(provider: "Yandex", format: "\(slot)", idMode: unitID.hasPrefix("demo-") ? "demo" : "production")
        let loader = InterstitialAdLoader()
        let generation = loadGeneration
        interstitialLoaders[slot] = loader
        loader.loadAd(with: AdRequest(adUnitID: unitID)) { [weak self] ad, error in
            guard let self else { return }
            guard self.loadGeneration == generation else { return }
            self.interstitialLoaders[slot] = nil
            if let error {
                AdDiagnostics.error(provider: "Yandex", format: "\(slot)", action: "load", error: error)
                self.resolveInterstitialLoad(for: slot, success: false)
                return
            }
            guard self.canRequest else {
                self.resolveInterstitialLoad(for: slot, success: false)
                return
            }
            self.interstitialAds[slot] = ad
            ad?.delegate = self
            AdDiagnostics.event("Yandex", "loaded format=\(slot)")
            self.resolveInterstitialLoad(for: slot, success: ad != nil)
        }
    }

    func showInterstitial(slot: Slot, from viewController: UIViewController, onDismiss: @escaping () -> Void) {
        guard canRequest else {
            AdDiagnostics.event("Yandex", "presentation skipped format=\(slot), reason=consentSdkOrProviderNotReady")
            onDismiss()
            return
        }
        guard showingInterstitialSlot == nil else {
            AdDiagnostics.event("Yandex", "presentation skipped format=\(slot), reason=anotherInterstitialShowing")
            onDismiss()
            return
        }
        guard let ad = interstitialAds[slot] else { AdDiagnostics.event("Yandex", "presentation skipped format=\(slot), reason=notLoaded"); onDismiss(); return }
        dismissHandlers[slot] = onDismiss
        interstitialAds[slot] = nil
        presentedInterstitialAds[slot] = ad
        showingInterstitialSlot = slot
        AdDiagnostics.event("Yandex", "presented format=\(slot)")
        ad.show(from: viewController)
    }

    func loadAppOpen(slot: Slot, unitID: String, completion: ((Bool) -> Void)? = nil) {
        if let completion {
            appOpenLoadCompletions[slot, default: []].append(completion)
        }
        if appOpenAds[slot] != nil {
            resolveAppOpenLoad(for: slot, success: true)
            return
        }
        guard canRequest, !unitID.isEmpty else {
            AdDiagnostics.event("Yandex", "load skipped format=\(slot), servingAllowed=\(TrackingManager.shared.isAdServingAllowed), sdkReady=\(TrackingManager.shared.isAdsSDKReady), selected=\(TrackingManager.shared.shouldUseYandexAds), unitIDPresent=\(!unitID.isEmpty), alreadyLoaded=\(appOpenAds[slot] != nil)")
            resolveAppOpenLoad(for: slot, success: false)
            return
        }
        // A request is already in flight. Its completion will resolve all callers.
        guard appOpenLoaders[slot] == nil else { return }
        AdDiagnostics.event("AppOpen", "eligible format=\(slot), provider=Yandex")
        AdDiagnostics.request(provider: "Yandex", format: "\(slot)", idMode: unitID.hasPrefix("demo-") ? "demo" : "production")
        let loader = AppOpenAdLoader()
        let generation = loadGeneration
        appOpenLoaders[slot] = loader
        loader.loadAd(with: AdRequest(adUnitID: unitID)) { [weak self] ad, error in
            guard let self else { return }
            guard self.loadGeneration == generation else { return }
            self.appOpenLoaders[slot] = nil
            if let error {
                AdDiagnostics.error(provider: "Yandex", format: "\(slot)", action: "load", error: error)
                self.resolveAppOpenLoad(for: slot, success: false)
                return
            }
            guard self.canRequest else {
                self.resolveAppOpenLoad(for: slot, success: false)
                return
            }
            self.appOpenAds[slot] = ad
            ad?.delegate = self
            AdDiagnostics.event("Yandex", "loaded format=\(slot)")
            self.resolveAppOpenLoad(for: slot, success: ad != nil)
        }
    }

    func hasLoadedInterstitial(slot: Slot) -> Bool { interstitialAds[slot] != nil }
    func hasLoadedAppOpen(slot: Slot) -> Bool { appOpenAds[slot] != nil }

    func showAppOpen(slot: Slot, from viewController: UIViewController, onDismiss: @escaping () -> Void) {
        guard canRequest else {
            AdDiagnostics.event("AppOpen", "skipped format=\(slot), reason=consentSdkOrProviderNotReady")
            onDismiss()
            return
        }
        guard showingAppOpenSlot == nil else { AdDiagnostics.event("AppOpen", "skipped format=\(slot), reason=anotherAppOpenShowing"); onDismiss(); return }
        guard let ad = appOpenAds[slot] else { AdDiagnostics.event("AppOpen", "skipped format=\(slot), reason=notLoaded"); onDismiss(); return }
        dismissHandlers[slot] = onDismiss
        appOpenAds[slot] = nil
        presentedAppOpenAds[slot] = ad
        showingAppOpenSlot = slot
        AdDiagnostics.event("Yandex", "presented format=\(slot)")
        ad.show(from: viewController)
    }

    func interstitialAd(_ ad: YandexMobileAds.InterstitialAd, didFailToShow error: Error) { AdDiagnostics.error(provider: "Yandex", format: "interstitial", action: "presentation", error: error); finishInterstitial(ad) }
    func interstitialAdDidShow(_ ad: YandexMobileAds.InterstitialAd) {}
    func interstitialAdDidDismiss(_ ad: YandexMobileAds.InterstitialAd) { finishInterstitial(ad) }
    func interstitialAdDidClick(_ ad: YandexMobileAds.InterstitialAd) {}
    func interstitialAd(_ ad: YandexMobileAds.InterstitialAd, didTrackImpression impressionData: (any ImpressionData)?) {}
    func appOpenAd(_ ad: YandexMobileAds.AppOpenAd, didFailToShow error: Error) { AdDiagnostics.error(provider: "Yandex", format: "appOpen", action: "presentation", error: error); finishAppOpen(ad) }
    func appOpenAdDidShow(_ ad: YandexMobileAds.AppOpenAd) {}
    func appOpenAdDidDismiss(_ ad: YandexMobileAds.AppOpenAd) { finishAppOpen(ad) }
    func appOpenAdDidClick(_ ad: YandexMobileAds.AppOpenAd) {}
    func appOpenAd(_ ad: YandexMobileAds.AppOpenAd, didTrackImpression impressionData: (any ImpressionData)?) {}

    private var canRequest: Bool { TrackingManager.shared.isAdServingAllowed && TrackingManager.shared.isAdsSDKReady && TrackingManager.shared.shouldUseYandexAds }

    func invalidateAll() {
        loadGeneration += 1
        interstitialAds.removeAll()
        appOpenAds.removeAll()
        presentedAppOpenAds.removeAll()
        interstitialLoaders.removeAll()
        appOpenLoaders.removeAll()
        let interstitialCompletions = interstitialLoadCompletions.values.flatMap { $0 }
        let appOpenCompletions = appOpenLoadCompletions.values.flatMap { $0 }
        interstitialLoadCompletions.removeAll()
        appOpenLoadCompletions.removeAll()
        interstitialCompletions.forEach { $0(false) }
        appOpenCompletions.forEach { $0(false) }
    }

    private func resolveInterstitialLoad(for slot: Slot, success: Bool) {
        let completions = interstitialLoadCompletions.removeValue(forKey: slot) ?? []
        completions.forEach { $0(success) }
    }

    private func resolveAppOpenLoad(for slot: Slot, success: Bool) {
        let completions = appOpenLoadCompletions.removeValue(forKey: slot) ?? []
        completions.forEach { $0(success) }
    }
    private func finishInterstitial(_ ad: YandexMobileAds.InterstitialAd) {
        guard let slot = showingInterstitialSlot else { return }
        showingInterstitialSlot = nil
        presentedInterstitialAds[slot] = nil
        AdDiagnostics.event("Yandex", "dismissed format=\(slot)")
        dismissHandlers.removeValue(forKey: slot)?()
    }
    private func finishAppOpen(_ ad: YandexMobileAds.AppOpenAd) {
        guard let slot = showingAppOpenSlot else { return }
        showingAppOpenSlot = nil
        presentedAppOpenAds[slot] = nil
        AdDiagnostics.event("Yandex", "dismissed format=\(slot)")
        dismissHandlers.removeValue(forKey: slot)?()
    }
}
#endif
