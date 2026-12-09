import Foundation


#if os(iOS)
import AppTrackingTransparency
import GoogleMobileAds
import UIKit
import UserMessagingPlatform
#if canImport(FBAudienceNetwork)
import FBAudienceNetwork
#endif
import YandexMobileAds

@MainActor
final class TrackingManager {
    static let shared = TrackingManager()

    enum InitializationState: String {
        case notStarted, initializing, initialized, failed
    }

    private(set) var isPersonalizedAdsAllowed = false
    private(set) var isAdServingAllowed = false
    private(set) var attStatus: ATTrackingManager.AuthorizationStatus
    private(set) var privacyRevision: UInt64 = 0
    private var latestConsentStatus: ConsentStatus?
    private var pendingATTCompletions: [(ATTrackingManager.AuthorizationStatus) -> Void] = []
    private var isRequestingATT = false
    private var activationObserver: NSObjectProtocol?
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
        attStatus = ATTrackingManager.trackingAuthorizationStatus
        activationObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshATTOnActivation()
            }
        }
    }

    deinit {
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
    }

    func requestATT(completion: @escaping (ATTrackingManager.AuthorizationStatus) -> Void) {
        pendingATTCompletions.append(completion)
        refreshATTOnActivation()
    }

    func refreshATTOnActivation() {
        updateATTStatus(ATTrackingManager.trackingAuthorizationStatus)
        guard !isRequestingATT, !pendingATTCompletions.isEmpty else { return }
        guard attStatus == .notDetermined,
              !AdSettings.current.audienceTreatment.isAgeRestricted,
              let usageDescription = Bundle.main.object(forInfoDictionaryKey: "NSUserTrackingUsageDescription") as? String,
              !usageDescription.isEmpty else {
            finishATTRequest()
            return
        }
        guard UIApplication.shared.applicationState == .active else { return }

        isRequestingATT = true
        ATTrackingManager.requestTrackingAuthorization { [weak self] newStatus in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isRequestingATT = false
                self.updateATTStatus(newStatus)
                if newStatus == .notDetermined, UIApplication.shared.applicationState != .active {
                    return
                }
                self.finishATTRequest()
            }
        }
    }

    private func finishATTRequest() {
        let completions = pendingATTCompletions
        pendingATTCompletions.removeAll()
        completions.forEach { $0(attStatus) }
    }

    private func updateATTStatus(_ status: ATTrackingManager.AuthorizationStatus) {
        guard attStatus != status else { return }
        attStatus = status
        if let latestConsentStatus {
            updateConsentState(canRequestAds: ConsentInformation.shared.canRequestAds, consentStatus: latestConsentStatus)
        } else {
            advancePrivacyRevision()
        }
    }

    @discardableResult
    func updateConsentState(canRequestAds: Bool, consentStatus: ConsentStatus) -> Bool {
        latestConsentStatus = consentStatus
        let decision = AdPersonalizationResolver.resolve(
            consentStatus: consentStatus, attStatus: attStatus,
            requiresMetaAdditionalConsent: shouldUseGoogleAds && AdSettings.current.usesMetaMediation,
            isAgeRestricted: AdSettings.current.audienceTreatment.isAgeRestricted
        )
        isAdServingAllowed = canRequestAds
        isPersonalizedAdsAllowed = canRequestAds && decision.allowsPersonalizedAds
        if shouldUseYandexAds {
            YandexAds.setUserConsent(isPersonalizedAdsAllowed)
        }
        #if canImport(FBAudienceNetwork)
        if shouldUseGoogleAds, AdSettings.current.enableMetaMediation, #unavailable(iOS 17) {
            FBAdSettings.setAdvertiserTrackingEnabled(
                AdSettings.current.usesMetaMediation && isPersonalizedAdsAllowed && isTrackingAuthorized
            )
        }
        #endif

        AdDiagnostics.event(
            "Consent",
            "runtime state updated canRequestAds=\(isAdServingAllowed), personalized=\(isPersonalizedAdsAllowed), reason=\(decision.reason), gdprApplies=\(decision.gdprApplies.map(String.init) ?? "unknown"), attAuthorized=\(decision.attAuthorized), umpStatus=\(consentStatus.rawValue), tcfString=\(decision.hasTCString), acString=\(decision.hasAdditionalConsentString), googlePurposes=\(decision.googlePurposesConsent), googleVendor=\(decision.googleVendorConsent), metaAC=\(decision.metaAdditionalConsent)"
        )
        advancePrivacyRevision()
        return isPersonalizedAdsAllowed
    }

    private func advancePrivacyRevision() {
        privacyRevision += 1
        AdCacheInvalidator.invalidateAll()
        NotificationCenter.default.post(name: .adsConsentStateDidChange, object: nil)
    }

    func applyAudienceTreatment(for provider: RegionDetectionManager.AdProvider) {
        let treatment = AdSettings.current.audienceTreatment
        switch provider {
        case .googleMediation:
            switch treatment {
            case .generalAudience: MobileAds.shared.requestConfiguration.ageRestrictedTreatment = .unspecified
            case .underAgeOfConsent: MobileAds.shared.requestConfiguration.ageRestrictedTreatment = .teen
            case .childDirected: MobileAds.shared.requestConfiguration.ageRestrictedTreatment = .child
            }
        case .yandex:
            YandexAds.setAgeRestricted(treatment.isAgeRestricted)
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
            let previousProvider = RegionDetectionManager.shared.provider
            let provider = RegionDetectionManager.shared.selectProviderAtLaunch()
            if provider != previousProvider, let latestConsentStatus {
                updateConsentState(canRequestAds: isAdServingAllowed, consentStatus: latestConsentStatus)
            }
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
        applyAudienceTreatment(for: provider)
        switch provider {
        case .yandex:
            YandexAds.setUserConsent(isPersonalizedAdsAllowed)
            YandexAds.initializeSDK { [weak self] in
                DispatchQueue.main.async { [weak self] in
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
