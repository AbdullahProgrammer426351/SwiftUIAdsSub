import UIKit

extension UIApplication {
    @MainActor
    func topViewController() -> UIViewController? {
        let root = connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .compactMap(\.keyWindow)
            .first?.rootViewController
        return visibleController(from: root)
    }

    @MainActor
    private func visibleController(from controller: UIViewController?) -> UIViewController? {
        if let presented = controller?.presentedViewController {
            return visibleController(from: presented)
        }
        if let navigation = controller as? UINavigationController {
            return visibleController(from: navigation.visibleViewController)
        }
        if let tabs = controller as? UITabBarController {
            return visibleController(from: tabs.selectedViewController)
        }
        return controller
    }
}
