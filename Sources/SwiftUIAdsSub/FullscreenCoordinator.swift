import UIKit

enum FullscreenOutcome {
    enum SkipReason {
        case ineligible, unavailable, expired, busy, noPresenter, splashTimeout
        case policy(AdTelemetryEvent.DiscardReason)
    }

    case dismissed, skipped(SkipReason), timedOut, cancelled, failed(Error)
}

@MainActor
final class FullscreenOpportunity {
    let presentationID = UUID()
    let placement: AdPlacement
    fileprivate var trace: AdRequestTrace?
    fileprivate weak var window: UIWindow?
    fileprivate weak var presenter: UIViewController?
    fileprivate let sceneID: String?
    fileprivate let deadline: ContinuousClock.Instant?
    fileprivate var timeoutTask: Task<Void, Never>?
    var releasePresentation: (() -> Void)?
    fileprivate var completion: ((FullscreenOutcome) -> Void)?

    var isPending: Bool { completion != nil }

    fileprivate init(placement: AdPlacement, window: UIWindow?, presenter: UIViewController?, timeout: TimeInterval?,
                     completion: @escaping (FullscreenOutcome) -> Void) {
        self.placement = placement
        self.window = window
        self.presenter = presenter
        sceneID = window?.windowScene?.session.persistentIdentifier
        deadline = timeout.map { ContinuousClock.now.advanced(by: .seconds($0)) }
        self.completion = completion
    }
}

@MainActor
final class FullscreenCoordinator: NSObject {
    static let shared = FullscreenCoordinator()

    private var pending: [UUID: FullscreenOpportunity] = [:]
    private var active: FullscreenOpportunity?

    private override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sceneDidEnterBackground(_:)), name: UIScene.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneDidDisconnect(_:)), name: UIScene.didDisconnectNotification, object: nil)
    }

    static var unambiguousActiveWindow: UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .compactMap(\.keyWindow)
        return windows.count == 1 ? windows.first : nil
    }

    var activePlacement: AdPlacement? { active?.placement }

    func makeOpportunity(placement: AdPlacement, timeout: TimeInterval? = nil,
                         completion: @escaping (FullscreenOutcome) -> Void) -> FullscreenOpportunity {
        let window = Self.unambiguousActiveWindow
        let timeout = timeout.map { $0.isFinite ? max(0, $0) : 4 }
        let opportunity = FullscreenOpportunity(placement: placement, window: window, presenter: window.flatMap(safePresenter),
                                                timeout: timeout, completion: completion)
        if active != nil {
            resolve(opportunity, .skipped(.busy))
        } else if opportunity.presenter == nil {
            resolve(opportunity, .skipped(.noPresenter))
        } else {
            pending[opportunity.presentationID] = opportunity
            if let deadline = opportunity.deadline {
                opportunity.timeoutTask = Task { @MainActor [weak self, weak opportunity] in
                    do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                    guard let opportunity, !Task.isCancelled else { return }
                    self?.resolve(opportunity, .timedOut)
                }
            }
        }
        return opportunity
    }

    func reserve(_ opportunity: FullscreenOpportunity, creative: AnyObject) -> UIViewController? {
        guard pending[opportunity.presentationID] != nil else { return nil }
        if let reason = AdFrequencyGovernor.shared.block(for: opportunity.placement) {
            resolve(opportunity, .skipped(.policy(reason)))
            return nil
        }
        if let deadline = opportunity.deadline, ContinuousClock.now >= deadline {
            resolve(opportunity, .timedOut)
            return nil
        }
        guard active == nil else {
            resolve(opportunity, .skipped(.busy))
            return nil
        }
        guard let window = opportunity.window, let presenter = opportunity.presenter,
              safePresenter(in: window) === presenter else {
            resolve(opportunity, .cancelled)
            return nil
        }
        pending[opportunity.presentationID] = nil
        opportunity.timeoutTask?.cancel()
        opportunity.timeoutTask = nil
        active = opportunity
        opportunity.trace = AdDiagnostics.trace(for: creative)
        AdDiagnostics.requestShow(opportunity.trace)
        watchForMissingCallback(opportunity)
        return presenter
    }

    func resolve(_ opportunity: FullscreenOpportunity, _ outcome: FullscreenOutcome) {
        guard let completion = opportunity.completion else { return }
        opportunity.completion = nil
        opportunity.timeoutTask?.cancel()
        opportunity.timeoutTask = nil
        pending[opportunity.presentationID] = nil
        if active === opportunity { active = nil }
        let releasePresentation = opportunity.releasePresentation
        opportunity.releasePresentation = nil
        releasePresentation?()
        AdDiagnostics.event("Fullscreen", "id=\(opportunity.presentationID), outcome=\(outcome)")
        if let reason = outcome.telemetryDiscardReason(for: opportunity.placement) {
            if let trace = opportunity.trace {
                trace.discard(reason)
            } else {
                AdDiagnostics.opportunityDiscarded(opportunity.placement, reason: reason, showRequested: true)
            }
        }
        completion(outcome)
    }

    private func watchForMissingCallback(_ opportunity: FullscreenOpportunity) {
        // Release a stuck SDK callback only after the scene has returned to a presentable state.
        opportunity.timeoutTask = Task { @MainActor [weak self, weak opportunity] in
            do { try await ContinuousClock().sleep(for: .seconds(120)) } catch { return }
            while !Task.isCancelled {
                if self?.recoverAbandonedPresentation(opportunity) != false { return }
                do { try await ContinuousClock().sleep(for: .seconds(5)) } catch { return }
            }
        }
    }

    private func recoverAbandonedPresentation(_ opportunity: FullscreenOpportunity?) -> Bool {
        guard let opportunity, active === opportunity else { return true }
        guard let window = opportunity.window, Self.unambiguousActiveWindow === window,
              safePresenter(in: window) != nil else { return false }
        resolve(opportunity, .timedOut)
        return true
    }

    @objc private func sceneDidEnterBackground(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene else { return }
        let sceneID = scene.session.persistentIdentifier
        let cancelled = pending.values.filter { $0.sceneID == sceneID }
        cancelled.forEach { resolve($0, .cancelled) }
    }

    @objc private func sceneDidDisconnect(_ notification: Notification) {
        sceneDidEnterBackground(notification)
        if let scene = notification.object as? UIWindowScene,
           let active, active.sceneID == scene.session.persistentIdentifier {
            resolve(active, .cancelled)
        }
    }

    private func safePresenter(in window: UIWindow) -> UIViewController? {
        guard !window.isHidden, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive,
              var controller = window.rootViewController else { return nil }
        while true {
            guard controller.presentedViewController == nil, controller.transitionCoordinator == nil,
                  !controller.isBeingDismissed, !controller.isBeingPresented,
                  !controller.isMovingFromParent else { return nil }
            if let navigation = controller as? UINavigationController, let visible = navigation.visibleViewController {
                controller = visible
            } else if let tabs = controller as? UITabBarController, let selected = tabs.selectedViewController {
                controller = selected
            } else if let split = controller as? UISplitViewController,
                      let visible = split.viewControllers.last(where: { $0.viewIfLoaded?.window === window }) {
                controller = visible
            } else {
                let visibleChildren = controller.children.filter { child in
                    guard let view = child.viewIfLoaded, view.window === window, !view.isHidden,
                          view.alpha > 0.01 else { return false }
                    return view.convert(view.bounds, to: window).intersects(window.bounds)
                }
                guard visibleChildren.count <= 1 else { return nil }
                if let child = visibleChildren.first {
                    controller = child
                } else {
                    return controller.viewIfLoaded?.window === window ? controller : nil
                }
            }
        }
    }
}

@MainActor
final class RewardDelivery {
    private var action: (() -> Void)?

    init(_ action: @escaping () -> Void) { self.action = action }

    func grant() {
        let action = action
        self.action = nil
        action?()
    }

    func discard() { action = nil }
}

extension FullscreenOutcome {
    func telemetryDiscardReason(for placement: AdPlacement) -> AdTelemetryEvent.DiscardReason? {
        switch self {
        case .dismissed: return nil
        case .failed: return .presentationFailed
        case .cancelled: return .cancelled
        case .timedOut: return placement == .splashAppOpen ? .splashTimeout : .timeout
        case .skipped(let reason):
            switch reason {
            case .policy(let reason): return reason
            case .ineligible: return .consentOrEntitlementChanged
            case .unavailable: return .unavailable
            case .expired: return .expiredTTL
            case .busy: return .busy
            case .noPresenter: return .noActiveScene
            case .splashTimeout: return .splashTimeout
            }
        }
    }
}
