import Foundation
import UIKit
import ZeehoCoui

/// Kotlin/Native adapter for the real CarPlaySessionController facade.
/// The controller owns the verified accessory, RTSP session, and H264Surface preview.
final class NativeCarPlayDelegate: NSObject, IosCarPlayDelegate {
    static let shared = NativeCarPlayDelegate()

    private let controller = CarPlaySessionController.shared

    var previewView: UIView { controller.previewView }
    var onState: ((String, String) -> Void)?
    var onLog: ((String) -> Void)?
    var onPreviewState: ((String) -> Void)?

    private override init() {
        super.init()
        controller.onState = { [weak self] phase, message in
            self?.onState?(phase.rawValue, message)
        }
        controller.onLog = { [weak self] message in
            self?.onLog?(message)
        }
        controller.onPreviewState = { [weak self] ready in
            self?.onPreviewState?(ready ? "true" : "false")
        }
    }

    @discardableResult
    func start(options: [String: String]) -> Bool {
        controller.start(options: options)
    }

    @discardableResult
    func stop() -> Bool {
        controller.stop()
    }

    @discardableResult
    func action(action: String) -> Bool {
        controller.action(action)
    }

    func wifiPassword(ssid: String) -> String {
        guard let password = try? WiFiCredentials.password(for: ssid) else { return "" }
        return password ?? ""
    }

    @discardableResult
    func saveWifiPassword(ssid: String, password: String) -> Bool {
        do {
            try WiFiCredentials.save(password, for: ssid)
            return true
        } catch {
            return false
        }
    }
}
