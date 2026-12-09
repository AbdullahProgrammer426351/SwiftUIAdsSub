#if os(iOS)
import Combine
import Foundation
import UIKit
import UserMessagingPlatform

@MainActor
final class ConsentManager: ObservableObject {
    static let shared = ConsentManager()

    @Published var consentStatus: ConsentStatus = .unknown
    @Published private(set) var isPrivacyOptionsRequired = false

    private init() {}

    func requestConsent(
        alwaysShow: Bool = false,
        completion: @escaping (_ canRequestAds: Bool, _ allowsPersonalizedAds: Bool) -> Void
    ) {
        if alwaysShow { ConsentInformation.shared.reset() }

        let provider = RegionDetectionManager.shared.provider
        TrackingManager.shared.applyAudienceTreatment(for: provider)
        let parameters = RequestParameters()
        parameters.isTaggedForUnderAgeOfConsent = AdSettings.current.audienceTreatment.isAgeRestricted

        Task { @MainActor in
            do {
                try await ConsentInformation.shared.requestConsentInfoUpdate(with: parameters)
                try await ConsentForm.loadAndPresentIfRequired(from: UIApplication.shared.topViewController())
            } catch {
                AdDiagnostics.error(provider: "UMP", format: "consent", action: "update or present", error: error)
            }
            finishConsentFlow(completion: completion)
        }
    }

    private func finishConsentFlow(
        completion: @escaping (_ canRequestAds: Bool, _ allowsPersonalizedAds: Bool) -> Void
    ) {
        consentStatus = ConsentInformation.shared.consentStatus
        isPrivacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
        let canRequestAds = ConsentInformation.shared.canRequestAds

        AdDiagnostics.event("Consent", "UMP completed; canRequestAds=\(canRequestAds), privacyOptionsRequired=\(isPrivacyOptionsRequired)")

        guard canRequestAds else {
            AdDiagnostics.event("Consent", "ad SDK initialization blocked: UMP does not permit ad requests")
            TrackingManager.shared.updateConsentState(canRequestAds: false, consentStatus: consentStatus)
            completion(false, false)
            return
        }

        // UMP consent and ATT are separate. Request ATT after the UMP form
        // finishes so the two system presentations never compete.
        TrackingManager.shared.requestATT { _ in
            let canRequestAds = ConsentInformation.shared.canRequestAds
            let personalized = TrackingManager.shared.updateConsentState(
                canRequestAds: canRequestAds, consentStatus: ConsentInformation.shared.consentStatus
            )
            completion(canRequestAds, personalized)
        }
    }

    func presentPrivacyOptions() {
        guard isPrivacyOptionsRequired else { return }
        Task { @MainActor in
            do {
                try await ConsentForm.presentPrivacyOptionsForm(from: UIApplication.shared.topViewController())
            } catch {
                print("❌ Failed to present privacy options: \(error.localizedDescription)")
            }
            consentStatus = ConsentInformation.shared.consentStatus
            isPrivacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
            let canRequestAds = ConsentInformation.shared.canRequestAds
            let wasServingAllowed = TrackingManager.shared.isAdServingAllowed
            TrackingManager.shared.updateConsentState(
                canRequestAds: canRequestAds, consentStatus: consentStatus
            )
            if canRequestAds && !wasServingAllowed {
                NotificationCenter.default.post(name: .adsConsentDidBecomeAvailable, object: nil)
            }
        }
    }
}
#endif
