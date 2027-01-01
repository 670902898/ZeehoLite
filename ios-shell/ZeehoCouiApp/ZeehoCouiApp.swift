import Foundation
import SwiftUI
import UIKit

/// 全局界面方向控制器：进入「手机横屏仪表模式」或「CarPlay 全屏触控」时强制旋转至横屏，退出后恢复竖屏
final class AppOrientationManager {
    static let shared = AppOrientationManager()

    private let lock = NSLock()
    private var _allowedMask: UIInterfaceOrientationMask = .allButUpsideDown

    var allowedMask: UIInterfaceOrientationMask {
        lock.lock()
        defer { lock.unlock() }
        return _allowedMask
    }

    @MainActor
    func lockLandscape() {
        lock.lock()
        _allowedMask = .landscape
        lock.unlock()
        applyGeometryUpdate(target: .landscapeRight, fallback: .landscape)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
            guard let self, self.allowedMask == .landscape else { return }
            self.applyGeometryUpdate(target: .landscapeRight, fallback: .landscape)
        }
    }

    @MainActor
    func unlockToPortrait() {
        lock.lock()
        _allowedMask = .allButUpsideDown
        lock.unlock()
        applyGeometryUpdate(target: .portrait, fallback: .portrait)
    }

    @MainActor
    private func applyGeometryUpdate(target: UIInterfaceOrientationMask, fallback: UIInterfaceOrientationMask) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                var vc = window.rootViewController
                while let current = vc {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = current.presentedViewController
                }
            }
            if #available(iOS 16.0, *) {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
                    if target != fallback {
                        scene.requestGeometryUpdate(.iOS(interfaceOrientations: fallback)) { _ in }
                    }
                    _ = error
                }
            }
        }
    }
}

final class ZeehoAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        AppOrientationManager.shared.allowedMask
    }
}

@main
struct ZeehoCouiApp: App {
    @UIApplicationDelegateAdaptor(ZeehoAppDelegate.self) private var appDelegate

    init() {
        UserDefaults.standard.set(["zh-Hans"], forKey: "AppleLanguages")
        NSSetUncaughtExceptionHandler { exception in
            let symbols = exception.callStackSymbols.prefix(18).joined(separator: "\n")
            let text = "ObjCException: \(exception.name.rawValue) | \(exception.reason ?? "no-reason")\n\(symbols)"
            UserDefaults.standard.set(text, forKey: "zeehocoui.last_crash_report.v1")
            UserDefaults.standard.synchronize()
        }
        VehicleNotificationBridge.shared.configureOnLaunch()
    }

    var body: some Scene {
        WindowGroup {
            ComposeView()
                .onOpenURL { IosSystemSurfaces.shared.handleOpenURL($0) }
        }
    }
}
