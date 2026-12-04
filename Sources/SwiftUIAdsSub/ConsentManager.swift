#if os(iOS)
import AppTrackingTransparency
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

        let parameters = RequestParameters()
        parameters.isTaggedForUnderAgeOfConsent = false


        ConsentInformation.shared.requestConsentInfoUpdate(with: parameters) { [weak self] error in
            guard let self else { return }

            if let error {
                print("❌ Consent info update failed: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.finishConsentFlow(completion: completion)
                }
                return
            }

            print("ℹ️ Consent Status = \(ConsentInformation.shared.consentStatus.rawValue)")
            print("ℹ️ Form Status = \(ConsentInformation.shared.formStatus.rawValue)")

            DispatchQueue.main.async {
                ConsentForm.load { form, loadError in
                    if let loadError {
                        print("❌ Failed to load consent form: \(loadError.localizedDescription)")
                        DispatchQueue.main.async {
                            self.finishConsentFlow(completion: completion)
                        }
                        return
                    }

                    DispatchQueue.main.async {
                        guard ConsentInformation.shared.formStatus == .available,
                              let form,
                              let rootViewController = UIApplication.rootViewController else {
                            self.finishConsentFlow(completion: completion)
                            return
                        }

                        form.present(from: rootViewController) { dismissError in
                            DispatchQueue.main.async {
                                if let dismissError {
                                    print("❌ Failed to show consent form: \(dismissError.localizedDescription)")
                                }
                                self.finishConsentFlow(completion: completion)
                            }
                        }
                    }
                }
            }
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
            TrackingManager.shared.updateConsentState(canRequestAds: false, allowsPersonalizedAds: false)
            completion(false, false)
            return
        }

        // UMP consent and ATT are separate. Request ATT after the UMP form
        // finishes so the two system presentations never compete.
        TrackingManager.shared.requestATT { _ in
            let decision = AdPersonalizationResolver.resolve(
                consentStatus: ConsentInformation.shared.consentStatus,
                attStatus: TrackingManager.shared.attStatus
            )
            let gdpr = decision.gdprApplies.map { $0 ? "true" : "false" } ?? "unknown"
            AdDiagnostics.event(
                "Consent",
                "personalization personalized=\(decision.allowsPersonalizedAds), reason=\(decision.reason), gdprApplies=\(gdpr), attAuthorized=\(decision.attAuthorized), umpStatus=\(ConsentInformation.shared.consentStatus.rawValue), tcfString=\(decision.hasTCString), acString=\(decision.hasAdditionalConsentString), googlePurposes=\(decision.googlePurposesConsent), googleVendor=\(decision.googleVendorConsent), metaAC=\(decision.metaAdditionalConsent)"
            )
            TrackingManager.shared.updateConsentState(
                canRequestAds: true,
                allowsPersonalizedAds: decision.allowsPersonalizedAds
            )
            completion(true, decision.allowsPersonalizedAds)
        }
    }

    func presentPrivacyOptions() {
        guard isPrivacyOptionsRequired else { return }
        Task { @MainActor in
            do {
                try await ConsentForm.presentPrivacyOptionsForm(from: UIApplication.rootViewController)
            } catch {
                print("❌ Failed to present privacy options: \(error.localizedDescription)")
            }
            consentStatus = ConsentInformation.shared.consentStatus
            isPrivacyOptionsRequired = ConsentInformation.shared.privacyOptionsRequirementStatus == .required
            let canRequestAds = ConsentInformation.shared.canRequestAds
            let wasServingAllowed = TrackingManager.shared.isAdServingAllowed
            let decision = AdPersonalizationResolver.resolve(
                consentStatus: ConsentInformation.shared.consentStatus,
                attStatus: TrackingManager.shared.attStatus
            )
            TrackingManager.shared.updateConsentState(
                canRequestAds: canRequestAds,
                allowsPersonalizedAds: canRequestAds && decision.allowsPersonalizedAds
            )
            if canRequestAds && !wasServingAllowed {
                NotificationCenter.default.post(name: .adsConsentDidBecomeAvailable, object: nil)
            }
        }
    }
}

extension UIApplication {
    static var rootViewController: UIViewController? {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.windows.first(where: { $0.isKeyWindow }) }
            .first?
            .rootViewController
    }
}
#endif
