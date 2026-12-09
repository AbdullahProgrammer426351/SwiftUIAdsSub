#if os(iOS)
import Foundation
import GoogleMobileAds
import YandexMobileAds

enum AdDiagnostics {
    #if DEBUG
    @MainActor private static var requestSequence: UInt64 = 0

    @MainActor private static func nextRequestSequence() -> UInt64 {
        requestSequence += 1
        return requestSequence
    }
    #endif

    static func event(_ area: String, _ message: String) {
        #if DEBUG
        print("[Ads][\(area)] \(message)")
        #endif
    }

    static func request(provider: String, format: String, idMode: String) {
        event(provider, "request started format=\(format), idMode=\(idMode)")
    }

    @MainActor static func googleRequest(format: String, adUnitID: String) {
        let mode = adUnitID.contains("3940256099942544") ? "test" : "production"
        let npa = TrackingManager.shared.isPersonalizedAdsAllowed ? "not_set" : "1"
        #if DEBUG
        let version = MobileAds.shared.versionNumber
        let testDevices = MobileAds.shared.requestConfiguration.testDeviceIdentifiers?.count ?? 0
        event("Google", "request config format=\(format), sequence=\(nextRequestSequence()), att=\(TrackingManager.shared.attStatus.rawValue), testDevices=\(testDevices), sdk=\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
        #endif
        event("Google", "request started format=\(format), unitID=\(adUnitID.isEmpty ? "missing" : adUnitID), mode=\(mode), personalized=\(TrackingManager.shared.isPersonalizedAdsAllowed), npa=\(npa)")
    }

    static func error(provider: String, format: String, action: String, error: Error) {
        let nsError = error as NSError
        event(provider, "\(action) failed format=\(format), domain=\(nsError.domain), code=\(nsError.code), description=\(nsError.localizedDescription)")
        #if DEBUG
        debugErrorTree(nsError, label: "\(provider) \(action) format=\(format)")
        #endif
    }

    static func logLoaded(_ responseInfo: ResponseInfo?, format: String) {
        guard let responseInfo else {
            event("Google", "loaded format=\(format), responseInfo=unavailable")
            return
        }

        let winner = responseInfo.loadedAdNetworkResponseInfo
        let network = winner?.adSourceName ?? winner?.adNetworkClassName ?? "unknown"
        let adapter = winner?.adNetworkClassName ?? "unknown"
        let latency = String(format: "%.2fs", winner?.latency ?? 0)
        event("Google", "loaded format=\(format), network=\(network), adapter=\(adapter), latency=\(latency), responseID=\(responseInfo.responseIdentifier ?? "n/a")")

        logWaterfall(responseInfo, format: format)
    }

    static func logFailure(_ error: Error, format: String) {
        let nsError = error as NSError
        self.error(provider: "Google", format: format, action: "load", error: error)
        #if DEBUG
        debugFailureClassification(nsError, format: format)
        #endif
        let responseInfo = nsError.userInfo[GADErrorUserInfoKeyResponseInfo] as? ResponseInfo
        if let responseInfo {
            logWaterfall(responseInfo, format: format)
        } else {
            event("Google", "failure format=\(format), userInfo=\(nsError.userInfo)")
        }
    }

    static func metaErrorCode(in error: Error) -> Int? {
        let nsError = error as NSError
        var errors: [NSError] = []
        collectErrors(nsError, into: &errors)
        if let responseInfo = nsError.userInfo[GADErrorUserInfoKeyResponseInfo] as? ResponseInfo {
            for entry in responseInfo.adNetworkInfoArray {
                if let entryError = entry.error as NSError? { collectErrors(entryError, into: &errors) }
            }
        }
        return errors.first { $0.domain.lowercased().contains("facebook") }?.code
    }

    private static func collectErrors(_ error: NSError, depth: Int = 0, into errors: inout [NSError]) {
        guard depth < 5 else { return }
        errors.append(error)
        for value in error.userInfo.values {
            if let nested = value as? NSError {
                collectErrors(nested, depth: depth + 1, into: &errors)
            } else if let nestedErrors = value as? [NSError] {
                for nested in nestedErrors { collectErrors(nested, depth: depth + 1, into: &errors) }
            }
        }
    }

    static func logAdapterStatuses(_ status: InitializationStatus) {
        let version = MobileAds.shared.versionNumber
        event("Google", "SDK version=\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")

        let adapters = status.adapterStatusesByClassName.sorted { $0.key < $1.key }
        guard !adapters.isEmpty else {
            event("Mediation", "no mediation adapters reported")
            return
        }

        event("Mediation", "adapter statuses count=\(adapters.count)")
        for (name, adapterStatus) in adapters {
            let state = adapterStatus.state == .ready ? "ready" : "notReady"
            let latency = String(format: "%.2fs", adapterStatus.latency)
            event("Mediation", "adapter=\(name), state=\(state), latency=\(latency), description=\(adapterStatus.description)")
        }

        let notReady = adapters.filter { $0.value.state != .ready }.map(\.key)
        event("Mediation", "not ready adapters=\(notReady.isEmpty ? "none" : notReady.joined(separator: ","))")
    }

    static func logPaidEvent(_ value: AdValue, format: String) {
        let precision: String
        switch value.precision {
        case .unknown: precision = "unknown"
        case .estimated: precision = "estimated"
        case .publisherProvided: precision = "publisherProvided"
        case .precise: precision = "precise"
        @unknown default: precision = "unknown(\(value.precision.rawValue))"
        }
        event("Google", "paid format=\(format), amount=\(value.value), currency=\(value.currencyCode), precision=\(precision)")
    }

    private static func logWaterfall(_ responseInfo: ResponseInfo, format: String) {
        let entries = responseInfo.adNetworkInfoArray
        guard !entries.isEmpty else {
            event("Google", "waterfall format=\(format): no adapter responses")
            return
        }

        event("Google", "waterfall format=\(format), attempts=\(entries.count)")
        for (index, entry) in entries.enumerated() {
            let source = entry.adSourceName ?? "unknown"
            let adapter = entry.adNetworkClassName
            let sourceID = entry.adSourceID ?? "n/a"
            let instance = entry.adSourceInstanceName ?? "n/a"
            let instanceID = entry.adSourceInstanceID ?? "n/a"
            let latency = String(format: "%.2fs", entry.latency)

            if let error = entry.error as NSError? {
                event("Google", "waterfall[\(index)] format=\(format), source=\(source), adapter=\(adapter), sourceID=\(sourceID), instance=\(instance), instanceID=\(instanceID), latency=\(latency), result=failed(domain=\(error.domain), code=\(error.code), description=\(error.localizedDescription))")
                #if DEBUG
                event("Google", "waterfall[\(index)] debug format=\(format), adapter=\(adapter), mapping=\(entry.adUnitMapping), dictionary=\(entry.dictionaryRepresentation)")
                debugErrorTree(error, label: "waterfall[\(index)] \(adapter) format=\(format)")
                #endif
            } else {
                event("Google", "waterfall[\(index)] format=\(format), source=\(source), adapter=\(adapter), sourceID=\(sourceID), instance=\(instance), instanceID=\(instanceID), latency=\(latency), result=noError")
                #if DEBUG
                event("Google", "waterfall[\(index)] debug format=\(format), adapter=\(adapter), mapping=\(entry.adUnitMapping)")
                #endif
            }
        }
    }

    #if DEBUG
    private static func debugFailureClassification(_ error: NSError, format: String) {
        var errors: [NSError] = []
        collectErrors(error, into: &errors)
        if let responseInfo = error.userInfo[GADErrorUserInfoKeyResponseInfo] as? ResponseInfo {
            for entry in responseInfo.adNetworkInfoArray {
                if let entryError = entry.error as NSError? { collectErrors(entryError, into: &errors) }
            }
        }
        let metaErrors = errors.filter { $0.domain.lowercased().contains("facebook") }
        if metaErrors.contains(where: { $0.code == 1002 }) {
            event("Diagnosis", "format=\(format), classification=meta_rate_limited, code=1002, meaning=Meta load frequency limit hit; wait before requesting again")
            return
        }
        if let noFill = metaErrors.first(where: { $0.code == 1001 || $0.localizedDescription.lowercased().contains("no fill") || ($0.localizedFailureReason?.lowercased().contains("no fill") ?? false) }) {
            event("Diagnosis", "format=\(format), classification=meta_no_fill, code=\(noFill.code), meaning=Meta auction returned no ad; not an invalid placement/config error")
            return
        }
        if let metaError = metaErrors.first {
            event("Diagnosis", "format=\(format), classification=meta_error, domain=\(metaError.domain), code=\(metaError.code), meaning=inspect Meta placement/account/test-device configuration")
            return
        }

        if error.domain == GADErrorDomain && error.code == 0 {
            event("Diagnosis", "format=\(format), classification=google_invalid_request, meaning=check ad unit, placement, or request configuration")
            return
        }

        if error.domain == GADErrorDomain && error.code == 1 {
            event("Diagnosis", "format=\(format), classification=google_no_fill, meaning=no ad returned; back off before requesting again")
            return
        }

        event("Diagnosis", "format=\(format), classification=unclassified, domain=\(error.domain), code=\(error.code)")
    }

    private static func debugErrorTree(_ error: NSError, label: String, depth: Int = 0) {
        guard depth < 4 else {
            event("Error", "\(label) depth=\(depth) recursion-limit")
            return
        }

        let indent = String(repeating: "  ", count: depth)
        event("Error", "\(label)\(indent) domain=\(error.domain), code=\(error.code), description=\(error.localizedDescription)")
        if let reason = error.localizedFailureReason {
            event("Error", "\(label)\(indent) failureReason=\(reason)")
        }
        if let suggestion = error.localizedRecoverySuggestion {
            event("Error", "\(label)\(indent) recoverySuggestion=\(suggestion)")
        }

        for key in error.userInfo.keys.sorted() {
            guard let value = error.userInfo[key] else { continue }
            if key == GADErrorUserInfoKeyResponseInfo {
                event("Error", "\(label)\(indent) userInfo[\(key)]=<ResponseInfo>")
            } else if let nested = value as? NSError {
                event("Error", "\(label)\(indent) userInfo[\(key)]=<NSError>")
                debugErrorTree(nested, label: "\(label) underlying", depth: depth + 1)
            } else if let nestedErrors = value as? [NSError], !nestedErrors.isEmpty {
                event("Error", "\(label)\(indent) userInfo[\(key)]=<NSError array count=\(nestedErrors.count)>")
                for (nestedIndex, nested) in nestedErrors.enumerated() {
                    debugErrorTree(nested, label: "\(label) underlying[\(nestedIndex)]", depth: depth + 1)
                }
            } else {
                event("Error", "\(label)\(indent) userInfo[\(key)]=\(String(describing: value))")
            }
        }
    }
    #endif
}

@MainActor
final class AdRequestTrace {
    private struct TelemetryContext {
        let id: UUID
        let revision: UInt64
        let started: ContinuousClock.Instant
    }

    let placement: AdPlacement
    var provider: AdTelemetryEvent.Provider
    let origin: AdTelemetryEvent.Origin
    private let telemetry: TelemetryContext?
    var impression = false
    var paid = false
    var presented = false
    var showRequested = false
    var discarded = false

    init(_ placement: AdPlacement, provider: AdTelemetryEvent.Provider, origin: AdTelemetryEvent.Origin) {
        self.placement = placement
        self.provider = provider
        self.origin = origin
        telemetry = AdDiagnostics.telemetrySink.map { _ in
            TelemetryContext(id: UUID(), revision: AdDiagnostics.configRevision, started: .now)
        }
    }

    func emit(_ kind: AdTelemetryEvent.Kind) {
        guard let telemetry, let sink = AdDiagnostics.telemetrySink else { return }
        let event = AdTelemetryEvent(requestID: telemetry.id, placement: placement, provider: provider, origin: origin,
                                     configRevision: telemetry.revision, elapsed: telemetry.started.duration(to: .now).adSeconds, kind: kind)
        DispatchQueue.main.async { sink(event) }
    }

    func loadFailed(_ error: Error) {
        guard telemetry != nil, AdDiagnostics.telemetrySink != nil else { return }
        let error = error as NSError
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let domain = error.domain.count <= 100 && error.domain.unicodeScalars.allSatisfy(safe.contains)
            ? error.domain : "other"
        emit(.loadFailed(code: error.code, domain: domain))
    }

    func discard(_ reason: AdTelemetryEvent.DiscardReason) {
        guard !discarded, !impression else { return }
        discarded = true
        emit(.discarded(reason: reason))
    }
}

@MainActor
extension AdDiagnostics {
    static var telemetrySink: (@MainActor (AdTelemetryEvent) -> Void)?
    static var configRevision: UInt64 = 0
    private static let traces = NSMapTable<AnyObject, AdRequestTrace>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )

    static var selectedProvider: AdTelemetryEvent.Provider {
        TrackingManager.shared.shouldUseYandexAds ? .yandex : .google
    }

    static func begin(_ placement: AdPlacement, provider: AdTelemetryEvent.Provider,
                      origin: AdTelemetryEvent.Origin = .libraryRequest) -> AdRequestTrace? {
        guard telemetrySink != nil || placement.isFullscreen else { return nil }
        let trace = AdRequestTrace(placement, provider: provider, origin: origin)
        trace.emit(.requestStarted)
        return trace
    }

    static func filled(_ trace: AdRequestTrace?, creative: AnyObject, response: ResponseInfo? = nil) {
        guard let trace else { return }
        if telemetrySink != nil, let winner = response?.loadedAdNetworkResponseInfo {
            let names = [winner.adSourceName, winner.adNetworkClassName].compactMap { $0?.lowercased() }
            if names.contains(where: { $0.contains("facebook") || $0.contains("meta") }) {
                trace.provider = .metaMediated
            }
        }
        traces.setObject(trace, forKey: creative)
        trace.emit(.filled)
    }

    static func trace(for creative: AnyObject) -> AdRequestTrace? { traces.object(forKey: creative) }

    static func discard<Creative>(_ cache: CachedAd<Creative>?, reason: AdTelemetryEvent.DiscardReason) {
        guard let cache else { return }
        trace(for: cache.creative as AnyObject)?.discard(reason)
    }

    static func opportunityDiscarded(_ placement: AdPlacement, reason: AdTelemetryEvent.DiscardReason,
                                     showRequested: Bool = false) {
        guard telemetrySink != nil else { return }
        let trace = AdRequestTrace(placement, provider: selectedProvider, origin: .opportunity)
        if showRequested { trace.emit(.showRequested) }
        trace.discard(reason)
    }

    static func requestShow(_ trace: AdRequestTrace?) {
        guard let trace, !trace.showRequested else { return }
        trace.showRequested = true
        trace.emit(.showRequested)
    }

    static func presented(_ creative: AnyObject) {
        guard let trace = trace(for: creative), !trace.presented else { return }
        requestShow(trace)
        trace.presented = true
        trace.emit(.presented)
    }

    static func confirmed(_ creative: AnyObject) {
        guard let trace = trace(for: creative), !trace.impression else { return }
        presented(creative)
        trace.impression = true
        AdFrequencyGovernor.shared.recordImpression(trace.placement)
        trace.emit(.impressionConfirmed)
    }

    static func paid(_ creative: AnyObject, value: AdValue) {
        guard telemetrySink != nil, let trace = trace(for: creative), !trace.paid else { return }
        let precision: String
        switch value.precision {
        case .unknown: precision = "unknown"
        case .estimated: precision = "estimated"
        case .publisherProvided: precision = "publisherProvided"
        case .precise: precision = "precise"
        @unknown default: precision = "unknown"
        }
        trace.paid = true
        trace.emit(.paidValue(value: value.value.decimalValue, currency: value.currencyCode, precision: precision))
    }

    static func yandexImpression(_ creative: AnyObject, data: (any ImpressionData)?) {
        confirmed(creative)
        guard telemetrySink != nil, let trace = trace(for: creative), !trace.paid,
              let raw = data?.rawData.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let currency = json["currency"] as? String, currency.utf8.count == 3,
              currency.utf8.allSatisfy({ (65...90).contains($0) }),
              let amount = (json["revenue"] as? String) ?? (json["revenue"] as? NSNumber)?.stringValue,
              let value = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")), !value.isNaN else { return }
        let rawPrecision = (json["precision"] as? String)?.lowercased() ?? ""
        let precision = ["precise", "estimated", "publisher_defined"].contains(rawPrecision)
            ? rawPrecision : "unknown"
        trace.paid = true
        trace.emit(.paidValue(value: value, currency: currency, precision: precision))
    }

    nonisolated static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated { work() } }
        else { DispatchQueue.main.async { work() } }
    }
}
#endif
