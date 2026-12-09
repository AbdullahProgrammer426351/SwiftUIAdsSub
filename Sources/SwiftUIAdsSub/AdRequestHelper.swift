import Swift

#if os(iOS)
import GoogleMobileAds

struct AdRequestHelper {
    @MainActor static func createRequest() -> Request {
        let request = Request()

        if !TrackingManager.shared.isPersonalizedAdsAllowed {
            let extras = Extras()
            extras.additionalParameters = ["npa": "1"]
            request.register(extras)
        }

        return request
    }
}
#endif
