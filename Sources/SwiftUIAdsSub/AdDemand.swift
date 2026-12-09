import UIKit

@MainActor
final class AdDemand: NSObject {
    static let shared = AdDemand()

    private var interests: [AdPlacement: Set<String>] = [:]
    private var backgroundAt: [String: ContinuousClock.Instant] = [:]
    private var scheduled: [AdPlacement: Task<Void, Never>] = [:]
    private var launchTimer: Task<Void, Never>?
    private var launchDeadline: ContinuousClock.Instant?
    private(set) var launchFinished = false

    private override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(backgrounded(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(disconnected(_:)), name: UIScene.didDisconnectNotification, object: nil)
    }

    func beginLaunch() {
        guard launchDeadline == nil, !launchFinished else { return }
        let deadline = ContinuousClock.now.advanced(by: .seconds(AdFrequencyGovernor.shared.policy.splashOpportunityDuration))
        launchDeadline = deadline
        launchTimer = Task { @MainActor in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            AppOpenAdViewModel.shared.endLaunchOpportunity(.skipped(.splashTimeout))
        }
    }

    var splashAllowed: Bool {
        !launchFinished && (launchDeadline.map { ContinuousClock.now < $0 } ?? true)
    }

    func finishLaunch() {
        if launchFinished {
            Task { @MainActor [weak self] in self?.warmReachablePlacements() }
            return
        }
        launchFinished = true
        launchTimer?.cancel()
        launchTimer = nil
        Task { @MainActor [weak self] in self?.warmReachablePlacements() }
    }

    func setActive(_ active: Bool, placement: AdPlacement, identifier: String) {
        if active {
            if interests[placement, default: []].insert(identifier).inserted { warm(placement) }
        } else {
            interests[placement]?.remove(identifier)
            if interests[placement]?.isEmpty == true {
                interests[placement] = nil
                scheduled.removeValue(forKey: placement)?.cancel()
            }
        }
    }

    func isArmed(_ placement: AdPlacement) -> Bool {
        launchFinished && FullscreenCoordinator.shared.activePlacement != .splashAppOpen &&
            (placement == .frequencyAppOpen || interests[placement]?.isEmpty == false)
    }

    func warmReachablePlacements() {
        for placement in [AdPlacement.frequencyAppOpen, .interstitial, .frequencyInterstitial, .rewarded] {
            warm(placement)
        }
    }

    func warm(_ placement: AdPlacement) {
        guard isArmed(placement), AdLoadPolicy.isConfigured(placement), TrackingManager.shared.isAdsSDKReady,
              TrackingManager.shared.isAdServingAllowed, !AdFlowEntitlement.shared.hasActiveSubscription else { return }
        switch AdFrequencyGovernor.shared.block(for: placement) {
        case .frequencyCapped:
            AdDiagnostics.opportunityDiscarded(placement, reason: .frequencyCapped)
            return
        case .cooldownActive:
            let delay = AdFrequencyGovernor.shared.cooldown(for: placement)
            guard scheduled[placement] == nil else { return }
            AdDiagnostics.opportunityDiscarded(placement, reason: .cooldownActive)
            guard delay > 0, delay < 300 else { return }
            scheduled[placement] = Task { @MainActor [weak self] in
                do { try await ContinuousClock().sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.scheduled[placement] = nil
                self.warm(placement)
            }
        default:
            scheduled.removeValue(forKey: placement)?.cancel()
            switch placement {
            case .frequencyAppOpen: FrequncyAppOpenAdManager.shared.loadAd()
            case .interstitial: InterstitialAdViewModel.shared.loadInterstitial()
            case .frequencyInterstitial: InterstitialAdViewModel.f_shared.loadInterstitial()
            case .rewarded: RewardedAdManager.shared.load()
            default: break
            }
        }
    }

    func cancelScheduledWork() {
        scheduled.values.forEach { $0.cancel() }
        scheduled.removeAll()
    }

    func noteBackground(_ scene: UIWindowScene?) {
        guard let scene, scene.activationState == .background else { return }
        let id = scene.session.persistentIdentifier
        if backgroundAt[id] == nil { backgroundAt[id] = .now }
    }

    func consumeForeground(_ scene: UIWindowScene?) -> Bool {
        guard let scene, scene.activationState == .foregroundActive,
              let start = backgroundAt.removeValue(forKey: scene.session.persistentIdentifier) else { return false }
        return start.duration(to: .now).adSeconds >= AdFrequencyGovernor.shared.policy.foregroundMinimumBackgroundDuration
    }

    @objc private func backgrounded(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene else { return }
        backgroundAt[scene.session.persistentIdentifier] = .now
    }

    @objc private func disconnected(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene else { return }
        backgroundAt[scene.session.persistentIdentifier] = nil
    }
}
