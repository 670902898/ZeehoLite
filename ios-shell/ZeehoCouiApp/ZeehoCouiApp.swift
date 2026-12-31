import Foundation
import SwiftUI

@main
struct ZeehoCouiApp: App {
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
