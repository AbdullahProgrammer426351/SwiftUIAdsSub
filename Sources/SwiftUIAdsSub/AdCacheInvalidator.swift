#if os(iOS)
import Foundation

@MainActor
enum AdCacheInvalidator {
    static func invalidateAll() {
        AdDemand.shared.cancelScheduledWork()
        InterstitialAdViewModel.shared.invalidateCachedAd()
        InterstitialAdViewModel.f_shared.invalidateCachedAd()
        AppOpenAdViewModel.shared.invalidateCachedAd()
        FrequncyAppOpenAdManager.shared.invalidateCachedAd()
        RewardedAdManager.shared.invalidateCachedAd()
        NativeAdPool.shared.invalidateAll()
        YandexFullscreenAdManager.shared.invalidateAll()
    }
}
#endif
