import Foundation


#if os(iOS)
import AppTrackingTransparency
import GoogleMobileAds
#if canImport(FBAudienceNetwork)
import FBAudienceNetwork
#endif
import YandexMobileAds

final class TrackingManager {
    static let shared = TrackingManager()

    enum InitializationState: String {
        case notStarted, initializing, initialized, failed
    }

    var isPersonalizedAdsAllowed = false
    var isAdServingAllowed = false
    private(set) var attStatus: ATTrackingManager.AuthorizationStatus
    private(set) var initializationState: InitializationState = .notStarted
    private var pendingInitializationCompletions: [() -> Void] = []
    private var initializedProvider: RegionDetectionManager.AdProvider?
    private var initializationStartDate: Date?
    private var initializationAttempt: UUID?
    private var initializationTimeout: DispatchWorkItem?
    private let initializationTimeoutInterval: TimeInterval = 15
    private var hasStartedAdsInitialization = false
    var isAdsSessionActive: Bool { hasStartedAdsInitialization }
    var isAdsSDKReady: Bool { initializationState == .initialized }
    var shouldUseGoogleAds: Bool { RegionDetectionManager.shared.provider == .googleMediation }
    var shouldUseYandexAds: Bool { RegionDetectionManager.shared.provider == .yandex }

    private init() {
        if #available(iOS 14, *) {
            attStatus = ATTrackingManager.trackingAuthorizationStatus
        } else {
            attStatus = .authorized
        }
    }

    func requestATT(completion: @escaping (ATTrackingManager.AuthorizationStatus) -> Void) {
        guard #available(iOS 14, *) else {
            updateATTStatus(.authorized)
            completion(.authorized)
            return
        }

        let status = ATTrackingManager.trackingAuthorizationStatus
        guard status == .notDetermined,
              let usageDescription = Bundle.main.object(forInfoDictionaryKey: "NSUserTrackingUsageDescription") as? String,
              !usageDescription.isEmpty else {
            updateATTStatus(status)
            completion(status)
            return
        }

        ATTrackingManager.requestTrackingAuthorization { [weak self] newStatus in
            DispatchQueue.main.async {
                self?.updateATTStatus(newStatus)
                completion(newStatus)
            }
        }
    }

    func updateATTStatus(_ status: ATTrackingManager.AuthorizationStatus) {
        attStatus = status
    }

    @MainActor
    func updateConsentState(canRequestAds: Bool, allowsPersonalizedAds: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        let servingChanged = isAdServingAllowed != canRequestAds
        let personalizationChanged = isPersonalizedAdsAllowed != allowsPersonalizedAds
        isAdServingAllowed = canRequestAds
        isPersonalizedAdsAllowed = canRequestAds && allowsPersonalizedAds
        if shouldUseYandexAds {
            YandexAds.setUserConsent(isPersonalizedAdsAllowed)
        }
        #if canImport(FBAudienceNetwork)
        if shouldUseGoogleAds, AdSettings.current.enableMetaMediation, #unavailable(iOS 17) {
            FBAdSettings.setAdvertiserTrackingEnabled(isPersonalizedAdsAllowed && isTrackingAuthorized)
        }
        #endif

        guard servingChanged || personalizationChanged else { return }
        AdDiagnostics.event(
            "Consent",
            "runtime state updated canRequestAds=\(isAdServingAllowed), personalized=\(isPersonalizedAdsAllowed)"
        )
        NotificationCenter.default.post(name: .adsConsentStateDidChange, object: nil)
        if !canRequestAds || personalizationChanged {
            AdCacheInvalidator.invalidateAll()
        }
    }

    var isTrackingAuthorized: Bool {
        attStatus == .authorized
    }

    func startAds(completion: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            self?.startAdsOnMain(completion: completion)
        }
    }

    /// An explicit retry path. It is intentionally never invoked automatically.
    func retryAdsInitialization(completion: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.initializationState == .failed else {
                self.startAdsOnMain(completion: completion)
                return
            }
            self.initializationState = .notStarted
            self.initializedProvider = nil
            self.initializationAttempt = nil
            self.startAdsOnMain(completion: completion)
        }
    }

    private func startAdsOnMain(completion: @escaping () -> Void) {
        guard isAdServingAllowed else {
            AdDiagnostics.event("Provider", "initialization waiting/skipped: UMP cannot request ads")
            completion()
            return
        }

        switch initializationState {
        case .initialized:
            AdDiagnostics.event("Provider", "initialization prevented: already initialized provider=\(initializedProvider?.rawValue ?? "unknown")")
            completion()
        case .initializing:
            pendingInitializationCompletions.append(completion)
            AdDiagnostics.event("Provider", "initialization prevented: already initializing; caller queued")
        case .failed:
            AdDiagnostics.event("Provider", "initialization blocked: prior failure; explicit retry required")
            completion()
        case .notStarted:
            pendingInitializationCompletions.append(completion)
            let provider = RegionDetectionManager.shared.selectProviderAtLaunch()
            hasStartedAdsInitialization = true
            initializedProvider = provider
            initializationState = .initializing
            initializationStartDate = Date()
            let attempt = UUID()
            initializationAttempt = attempt
            AdDiagnostics.event("Provider", "initialization started provider=\(provider.rawValue)")
            scheduleInitializationTimeout(for: provider, attempt: attempt)
            initialize(provider: provider, attempt: attempt)
        }
    }

    private func initialize(provider: RegionDetectionManager.AdProvider, attempt: UUID) {
        switch provider {
        case .yandex:
            YandexAds.initializeSDK { [weak self] in
                DispatchQueue.main.async {
                    self?.finishInitialization(for: provider, attempt: attempt)
                }
            }
        case .googleMediation:
            if !AdSettings.current.enableMetaMediation {
                MobileAds.shared.disableMediationInitialization()
            }
            AdDiagnostics.event("Google", "mediation initialization started ATT=\(attStatusDescription), personalized=\(isPersonalizedAdsAllowed), servingAllowed=\(isAdServingAllowed)")
            AdDiagnostics.event("Meta", "tracking source=ATT (iOS 17+), att=\(attStatusDescription), personalized=\(isPersonalizedAdsAllowed)")
            MobileAds.shared.start { [weak self] initializationStatus in
                AdDiagnostics.logAdapterStatuses(initializationStatus)
                DispatchQueue.main.async {
                    self?.finishInitialization(for: provider, attempt: attempt)
                }
            }
        }
    }

    private func finishInitialization(for provider: RegionDetectionManager.AdProvider, attempt: UUID) {
        guard initializationState == .initializing,
              initializedProvider == provider,
              initializationAttempt == attempt else { return }
        initializationTimeout?.cancel()
        initializationTimeout = nil
        initializationState = .initialized
        let duration = initializationStartDate.map { String(format: "%.2fs", Date().timeIntervalSince($0)) } ?? "unavailable"
        AdDiagnostics.event("Provider", "initialization succeeded provider=\(provider.rawValue), duration=\(duration)")
        let completions = pendingInitializationCompletions
        pendingInitializationCompletions.removeAll()
        NotificationCenter.default.post(name: .adsSDKDidInitialize, object: nil)
        completions.forEach { $0() }
    }

    private func scheduleInitializationTimeout(for provider: RegionDetectionManager.AdProvider, attempt: UUID) {
        initializationTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self,
                  self.initializationState == .initializing,
                  self.initializedProvider == provider,
                  self.initializationAttempt == attempt else { return }
            self.initializationState = .failed
            self.initializationAttempt = nil
            self.initializationTimeout = nil
            let completions = self.pendingInitializationCompletions
            self.pendingInitializationCompletions.removeAll()
            AdDiagnostics.event(
                "Provider",
                "initialization failed provider=\(provider.rawValue), reason=timeout, retry=explicitOnly"
            )
            completions.forEach { $0() }
        }
        initializationTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + initializationTimeoutInterval, execute: timeout)
    }

    private var attStatusDescription: String {
        switch attStatus {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown(\(attStatus.rawValue))"
        }
    }
}
#endif

extension Notification.Name {
    static let adsSDKDidInitialize = Notification.Name("SwiftUIAdsSub.adsSDKDidInitialize")
    static let adsConsentStateDidChange = Notification.Name("SwiftUIAdsSub.adsConsentStateDidChange")
    static let adsConsentDidBecomeAvailable = Notification.Name("SwiftUIAdsSub.adsConsentDidBecomeAvailable")
}
