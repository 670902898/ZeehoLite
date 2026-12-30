import CryptoKit
import Foundation
import UIKit

/// 纯 Swift 原生系统能力协议（替代原 KMP IosSystemSurfacesDelegate 导出协议，保持 SystemSurfacesBridge 零侵入兼容）
protocol IosSystemSurfacesDelegate: AnyObject {
    func appGroupIdentifier() -> String
    func synchronize(payload: String) -> String
    func pollAction() -> String?
}

/// 纯 Swift CarPlay 会话桥接协议
protocol IosCarPlayDelegate: AnyObject {
    var previewView: UIView { get }
    func start(options: [String: String]) -> Bool
    func stop() -> Bool
    func action(action: String) -> Bool
    func wifiPassword(ssid: String) -> String
    func saveWifiPassword(ssid: String, password: String) -> Bool
}

/// 纯 Swift 投屏与离屏导航推流基类（保持 NativeScreenCastDelegate 现有 override 签名 100% 兼容）
class IosScreenCastDelegate: NSObject {
    var pickerView: UIView { UIView() }
    var previewView: UIView { UIView() }
    var targetAvailable: Bool { false }
    func start() -> Bool { false }
    func stop() -> Bool { false }
    func status() -> Int32 { 0 }
    func hasPreviewFrame() -> Bool { false }

    var navigationPreviewView: UIView { UIView() }
    func startNavigationCast(argsJson: String) -> Bool { false }
    func updateNavigationHud(argsJson: String) {}
    func stopNavigationCast() -> Bool { false }
    func isNavigationCastRunning() -> Bool { false }
    func isNavigationVehicleConnected() -> Bool { false }
    func navigationSpeedKph() -> Double { 0 }
    func navigationLogs() -> [String] { [] }
}

/// 纯 Swift 仪表应用认证签名与局域网地址辅助器
final class NativeMeterApps: NSObject {
    static let shared = NativeMeterApps()

    func wifiAddress() -> String? {
        ReceiverConfiguration.wifiIPv4Address()
    }

    func sign(seed: Data, challenge: Data) -> Data? {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        return try? key.signature(for: challenge)
    }
}
