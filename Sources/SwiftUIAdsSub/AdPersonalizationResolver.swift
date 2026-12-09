import Foundation

#if os(iOS)
import AppTrackingTransparency
import UserMessagingPlatform

struct AdPersonalizationDecision {
    let allowsPersonalizedAds: Bool
    let reason: String
    let gdprApplies: Bool?
    let hasTCString: Bool
    let hasAdditionalConsentString: Bool
    let googlePurposesConsent: Bool
    let googleVendorConsent: Bool
    let metaAdditionalConsent: Bool
    let attAuthorized: Bool
}

enum AdPersonalizationResolver {
    private static let googleVendorID = 755
    private static let metaAdditionalConsentID = 89

    static func resolve(
        consentStatus: ConsentStatus,
        attStatus: ATTrackingManager.AuthorizationStatus,
        requiresMetaAdditionalConsent: Bool,
        isAgeRestricted: Bool
    ) -> AdPersonalizationDecision {
        let defaults = UserDefaults.standard
        let gdprApplies = boolValue(forKey: "IABTCF_gdprApplies", defaults: defaults)
        let purposeConsents = defaults.string(forKey: "IABTCF_PurposeConsents")
        let purposeLI = defaults.string(forKey: "IABTCF_PurposeLegitimateInterests")
        let vendorConsents = defaults.string(forKey: "IABTCF_VendorConsents")
        let vendorLI = defaults.string(forKey: "IABTCF_VendorLegitimateInterests")
        let additionalConsent = defaults.string(forKey: "IABTCF_AddtlConsent")
        let hasTCString = !(defaults.string(forKey: "IABTCF_TCString") ?? "").isEmpty
        let hasAdditionalConsentString = !(additionalConsent ?? "").isEmpty

        let googleVendorConsent = hasBit(vendorConsents, at: googleVendorID)
        let googleVendorLI = hasBit(vendorLI, at: googleVendorID)
        let googlePurposesConsent =
            hasBit(purposeConsents, at: 1) &&
            hasBit(purposeConsents, at: 3) &&
            hasBit(purposeConsents, at: 4)
        let googleAdditionalPurposes =
            hasConsentOrLI(
                purpose: 2,
                purposeConsents: purposeConsents,
                purposeLI: purposeLI,
                vendorConsent: googleVendorConsent,
                vendorLI: googleVendorLI
            ) &&
            hasConsentOrLI(
                purpose: 7,
                purposeConsents: purposeConsents,
                purposeLI: purposeLI,
                vendorConsent: googleVendorConsent,
                vendorLI: googleVendorLI
            ) &&
            hasConsentOrLI(
                purpose: 9,
                purposeConsents: purposeConsents,
                purposeLI: purposeLI,
                vendorConsent: googleVendorConsent,
                vendorLI: googleVendorLI
            ) &&
            hasConsentOrLI(
                purpose: 10,
                purposeConsents: purposeConsents,
                purposeLI: purposeLI,
                vendorConsent: googleVendorConsent,
                vendorLI: googleVendorLI
            )
        let metaAdditionalConsent = hasAdditionalConsent(metaAdditionalConsentID, in: additionalConsent)
        let attAuthorized = attStatus == .authorized

        let decision: (allowsPersonalizedAds: Bool, reason: String)
        if isAgeRestricted {
            decision = (false, "age_restricted")
        } else if !attAuthorized {
            decision = (false, "att_not_authorized")
        } else if let gdprApplies {
            if gdprApplies {
                decision = resolveGDPR(
                    hasTCString: hasTCString,
                    googlePurposesConsent: googlePurposesConsent,
                    googleVendorConsent: googleVendorConsent,
                    googleAdditionalPurposes: googleAdditionalPurposes,
                    hasRequiredMetaConsent: !requiresMetaAdditionalConsent || metaAdditionalConsent
                )
            } else {
                decision = (true, "gdpr_not_applicable")
            }
        } else {
            switch consentStatus {
            case .notRequired:
                decision = (true, "consent_not_required")
            case .obtained:
                decision = resolveGDPR(
                    hasTCString: hasTCString,
                    googlePurposesConsent: googlePurposesConsent,
                    googleVendorConsent: googleVendorConsent,
                    googleAdditionalPurposes: googleAdditionalPurposes,
                    hasRequiredMetaConsent: !requiresMetaAdditionalConsent || metaAdditionalConsent
                )
            case .required, .unknown:
                decision = (false, "ump_consent_required_or_unknown")
            @unknown default:
                decision = (false, "ump_consent_status_unknown")
            }
        }

        return AdPersonalizationDecision(
            allowsPersonalizedAds: decision.allowsPersonalizedAds,
            reason: decision.reason,
            gdprApplies: gdprApplies,
            hasTCString: hasTCString,
            hasAdditionalConsentString: hasAdditionalConsentString,
            googlePurposesConsent: googlePurposesConsent,
            googleVendorConsent: googleVendorConsent,
            metaAdditionalConsent: metaAdditionalConsent,
            attAuthorized: attAuthorized
        )
    }

    private static func resolveGDPR(
        hasTCString: Bool,
        googlePurposesConsent: Bool,
        googleVendorConsent: Bool,
        googleAdditionalPurposes: Bool,
        hasRequiredMetaConsent: Bool
    ) -> (allowsPersonalizedAds: Bool, reason: String) {
        if !hasTCString { return (false, "gdpr_consent_missing") }
        if !googlePurposesConsent { return (false, "gdpr_google_purposes_incomplete") }
        if !googleVendorConsent { return (false, "gdpr_google_vendor_missing") }
        if !googleAdditionalPurposes { return (false, "gdpr_google_consent_or_li_incomplete") }
        if !hasRequiredMetaConsent { return (false, "gdpr_meta_additional_consent_missing") }
        return (true, "gdpr_personalized_consent_complete")
    }

    private static func hasConsentOrLI(
        purpose: Int,
        purposeConsents: String?,
        purposeLI: String?,
        vendorConsent: Bool,
        vendorLI: Bool
    ) -> Bool {
        (hasBit(purposeConsents, at: purpose) && vendorConsent) ||
            (hasBit(purposeLI, at: purpose) && vendorLI)
    }

    private static func hasBit(_ value: String?, at index: Int) -> Bool {
        guard let value, index > 0 else { return false }
        let characters = Array(value)
        guard index <= characters.count else { return false }
        return characters[index - 1] == "1"
    }

    private static func hasAdditionalConsent(_ id: Int, in value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        let components = value.split(separator: "~", omittingEmptySubsequences: false)
        guard components.count >= 2 else { return false }
        return components[1].split(separator: ".").contains { Int($0) == id }
    }

    private static func boolValue(forKey key: String, defaults: UserDefaults) -> Bool? {
        if let number = defaults.object(forKey: key) as? NSNumber {
            return number.boolValue
        }
        switch (defaults.string(forKey: key) ?? "").lowercased() {
        case "1", "true": return true
        case "0", "false": return false
        default: return nil
        }
    }
}
#endif
