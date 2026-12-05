

import SwiftUI
import GoogleMobileAds
import YandexMobileAds
import Combine

private struct BannerViewContainer: UIViewRepresentable {
    typealias UIViewType = BannerView
    let adSize: AdSize
    let onLoadStateChange: (Bool) -> Void
    let onHeightChange: (CGFloat) -> Void
    @StateObject var adIdViewModel = AdsId.shared

    init(_ adSize: AdSize, onLoadStateChange: @escaping (Bool) -> Void, onHeightChange: @escaping (CGFloat) -> Void) {
        self.adSize = adSize
        self.onLoadStateChange = onLoadStateChange
        self.onHeightChange = onHeightChange
    }

    func makeUIView(context: Context) -> BannerView {
        let banner = BannerView(adSize: adSize)
        banner.adUnitID = adIdViewModel.BANNER_ID
        guard TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              TrackingManager.shared.shouldUseGoogleAds else {
            return banner
        }
        banner.delegate = context.coordinator
        AdDiagnostics.googleRequest(format: "Banner", adUnitID: adIdViewModel.BANNER_ID)
        banner.load(AdRequestHelper.createRequest())
        return banner
    }

    func updateUIView(_ uiView: BannerView, context: Context) {}

    func makeCoordinator() -> BannerCoordinator {
        BannerCoordinator(onLoadStateChange: onLoadStateChange, onHeightChange: onHeightChange)
    }
}

fileprivate final class BannerCoordinator: NSObject, BannerViewDelegate {
    private let onLoadStateChange: (Bool) -> Void
    private let onHeightChange: (CGFloat) -> Void

    init(onLoadStateChange: @escaping (Bool) -> Void, onHeightChange: @escaping (CGFloat) -> Void) {
        self.onLoadStateChange = onLoadStateChange
        self.onHeightChange = onHeightChange
    }

    func bannerViewDidReceiveAd(_ bannerView: BannerView) {
        onLoadStateChange(true)
        let height = max(bannerView.bounds.height, bannerView.adSize.size.height)
        DispatchQueue.main.async { self.onHeightChange(height) }
        AdDiagnostics.logLoaded(bannerView.responseInfo, format: "Banner")
    }

    func bannerView(_ bannerView: BannerView, didFailToReceiveAdWithError error: Error) {
        onLoadStateChange(false)
        AdDiagnostics.logFailure(error, format: "Banner")
    }

    func bannerViewDidRecordImpression(_ bannerView: BannerView) {
        AdDiagnostics.event("Google", "impression format=Banner")
    }

    func bannerViewDidRecordClick(_ bannerView: BannerView) {
        AdDiagnostics.event("Google", "click format=Banner")
    }

    func bannerView(_ bannerView: BannerView, didRecordPaidEventWith value: AdValue) {
        AdDiagnostics.logPaidEvent(value, format: "Banner")
    }

    func bannerViewWillPresentScreen(_ bannerView: BannerView) {
        AdDiagnostics.event("Google", "will present full screen format=Banner")
    }

    func bannerViewWillDismissScreen(_ bannerView: BannerView) {
        AdDiagnostics.event("Google", "will dismiss full screen format=Banner")
    }

    func bannerViewDidDismissScreen(_ bannerView: BannerView) {
        AdDiagnostics.event("Google", "dismissed full screen format=Banner")
    }
}

private struct YandexBannerViewContainer: UIViewRepresentable {
    let width: CGFloat
    let onLoadStateChange: (Bool) -> Void
    let onHeightChange: (CGFloat) -> Void
    func makeUIView(context: Context) -> YandexMobileAds.BannerAdView {
        let view = YandexMobileAds.BannerAdView(adSize: .sticky(containerWidth: width))
        guard TrackingManager.shared.isAdServingAllowed,
              TrackingManager.shared.isAdsSDKReady,
              TrackingManager.shared.shouldUseYandexAds,
              !AdsId.shared.YANDEX_BANNER_ID.isEmpty else {
            AdDiagnostics.event(
                "Yandex",
                "banner skipped servingAllowed=\(TrackingManager.shared.isAdServingAllowed), sdkReady=\(TrackingManager.shared.isAdsSDKReady), selected=\(TrackingManager.shared.shouldUseYandexAds), unitIDPresent=\(!AdsId.shared.YANDEX_BANNER_ID.isEmpty)"
            )
            return view
        }
        view.delegate = context.coordinator
        AdDiagnostics.request(provider: "Yandex", format: "banner", idMode: AdsId.shared.YANDEX_BANNER_ID.hasPrefix("demo-") ? "demo" : "production")
        view.loadAd(with: YandexMobileAds.AdRequest(adUnitID: AdsId.shared.YANDEX_BANNER_ID))
        return view
    }
    func updateUIView(_ uiView: YandexMobileAds.BannerAdView, context: Context) {}
    func makeCoordinator() -> YandexBannerCoordinator { YandexBannerCoordinator(onLoadStateChange: onLoadStateChange, onHeightChange: onHeightChange) }
}

private final class YandexBannerCoordinator: NSObject, YandexMobileAds.BannerAdViewDelegate {
    private let onLoadStateChange: (Bool) -> Void
    private let onHeightChange: (CGFloat) -> Void

    init(onLoadStateChange: @escaping (Bool) -> Void, onHeightChange: @escaping (CGFloat) -> Void) {
        self.onLoadStateChange = onLoadStateChange
        self.onHeightChange = onHeightChange
    }

    func bannerAdViewDidLoad(_ bannerAdView: YandexMobileAds.BannerAdView) {
        onLoadStateChange(true)
        let height = max(bannerAdView.bounds.height, bannerAdView.intrinsicContentSize.height)
        DispatchQueue.main.async { self.onHeightChange(max(height, 1)) }
        AdDiagnostics.event("Yandex", "loaded format=banner")
    }
    func bannerAdViewDidFailLoading(_ bannerAdView: YandexMobileAds.BannerAdView, error: Error) {
        onLoadStateChange(false)
        AdDiagnostics.error(provider: "Yandex", format: "banner", action: "load", error: error)
    }
    func bannerAdViewDidClick(_ bannerAdView: YandexMobileAds.BannerAdView) {}
    func bannerAdView(_ bannerAdView: YandexMobileAds.BannerAdView, didTrackImpression impressionData: (any YandexMobileAds.ImpressionData)?) {}
}



public struct BannerAd: View {
    @StateObject var adIdViewModel = AdsId.shared
    @StateObject var subHandler = AdFlowEntitlement.shared
    private let onLoadStateChange: (Bool) -> Void
    @State private var bannerHeight: CGFloat = 0
    @State private var isSDKReady = TrackingManager.shared.isAdsSDKReady
    @State private var consentRevision = 0

    public init(onLoadStateChange: @escaping (Bool) -> Void = { _ in }) {
        self.onLoadStateChange = onLoadStateChange
    }
    public var body: some View {
        Group {
            if isSDKReady,
               TrackingManager.shared.isAdServingAllowed,
               !subHandler.hasActiveSubscription {
                GeometryReader { g in
                    let width = g.size.width.rounded(.down)

                    if width > 0, TrackingManager.shared.shouldUseYandexAds {
                        YandexBannerViewContainer(width: width, onLoadStateChange: onLoadStateChange, onHeightChange: updateHeight)
                            .id(Int(width))
                            .frame(width: width, height: bannerHeight)
                    } else if width > 0, !adIdViewModel.BANNER_ID.isEmpty {
                        let adSize = currentOrientationAnchoredAdaptiveBanner(width: width)
                        BannerViewContainer(adSize, onLoadStateChange: onLoadStateChange, onHeightChange: updateHeight)
                            .id(width)
                            .frame(width: adSize.size.width, height: adSize.size.height)
                            .frame(height: bannerHeight)
                            .clipped()
                    }
                }
                .frame(height: bannerHeight, alignment: .center)
                .id(consentRevision)
            }
        }
        .onAppear {
            isSDKReady = TrackingManager.shared.isAdsSDKReady
        }
        .onReceive(NotificationCenter.default.publisher(for: .adsSDKDidInitialize)) { _ in
            isSDKReady = TrackingManager.shared.isAdsSDKReady
        }
        .onReceive(NotificationCenter.default.publisher(for: .adsConsentStateDidChange)) { _ in
            bannerHeight = 0
            consentRevision += 1
        }
    }

    private func updateHeight(_ height: CGFloat) {
        guard height > 0 else { return }
        bannerHeight = height
    }
}
