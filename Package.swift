// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SwiftUIAdsSub",
    defaultLocalization: "en",
    platforms: [.iOS(.v16)],
    products: [.library(name: "SwiftUIAdsSub", targets: ["SwiftUIAdsSub"])],
    dependencies: [
        .package(url: "https://github.com/googleads/swift-package-manager-google-mobile-ads", from: "13.11.0"),
        .package(url: "https://github.com/googleads/googleads-mobile-ios-mediation-meta.git", from: "6.22.100"),
        .package(url: "https://github.com/yandexmobile/yandex-ads-sdk-ios", exact: "8.7.1"),
        .package(url: "https://github.com/firebase/firebase-ios-sdk", from: "12.4.0"),
    ],
    targets: [.target(name: "SwiftUIAdsSub", dependencies: [
        .product(name: "GoogleMobileAds", package: "swift-package-manager-google-mobile-ads"),
        .product(name: "MetaAdapterTarget", package: "googleads-mobile-ios-mediation-meta"),
        .product(name: "YandexMobileAds", package: "yandex-ads-sdk-ios"),
        .product(name: "FirebaseCore", package: "firebase-ios-sdk"),
        .product(name: "FirebaseRemoteConfig", package: "firebase-ios-sdk"),
    ], resources: [.process("Resources")])],
    swiftLanguageModes: [.v5]
)
