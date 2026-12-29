import CryptoKit
import SwiftUI
import UIKit
import ZeehoCoui

/// 使用系统原生 UITabBarController 承载 iOS 26/27 Liquid Glass 液态玻璃浮动胶囊底部栏，
/// 内部仅托管唯一一份 Kotlin/Compose 主视图控制器，避免多实例与重复渲染。
struct ComposeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        NativeLiquidTabContainerController()
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

private final class TabHostSlotViewController: UIViewController {
    override func loadView() {
        let hostView = UIView()
        hostView.backgroundColor = .clear
        view = hostView
    }
}

private final class NativeTabBarBridgeAdapter: IosNativeTabBarDelegate {
    private weak var owner: NativeLiquidTabContainerController?

    init(owner: NativeLiquidTabContainerController) {
        self.owner = owner
        super.init()
    }

    override func onTabSelectedFromKotlin(index: Int32) {
        let target = Int(index)
        DispatchQueue.main.async { [weak self] in
            self?.owner?.applyKotlinSelectedTab(target)
        }
    }

    override func onVisibilityChanged(visible: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.owner?.applyTabBarVisibility(visible)
        }
    }

    override func onDarkChanged(dark: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.owner?.applyDarkStyle(dark)
        }
    }
}

private final class NativeLiquidTabContainerController: UITabBarController, UITabBarControllerDelegate {
    private var composeController: UIViewController?
    private var tabDelegate: NativeTabBarBridgeAdapter?
    private var currentVisible = true

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        view.backgroundColor = .clear
        tabBar.tintColor = .systemBlue

        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let specs: [(title: String, symbol: String, fallback: String)] = [
            (chinese ? "车辆" : "Vehicle", "car.fill", "bicycle"),
            (chinese ? "今日行程" : "Rides", "point.topleft.down.to.point.bottomright.curvepath.fill", "map.fill"),
            (chinese ? "参数" : "Params", "square.grid.2x2.fill", "square.grid.2x2"),
            (chinese ? "设置" : "Settings", "gearshape.fill", "gearshape"),
        ]
        viewControllers = specs.enumerated().map { idx, spec in
            let slot = TabHostSlotViewController()
            slot.edgesForExtendedLayout = .all
            slot.extendedLayoutIncludesOpaqueBars = true
            let image = UIImage(systemName: spec.symbol) ?? UIImage(systemName: spec.fallback)
            slot.tabBarItem = UITabBarItem(title: spec.title, image: image, tag: idx)
            return slot
        }

        // 先挂载桥接再构造 Compose 主控制器，确保首帧即启用原生 Liquid Glass 底部栏
        let adapter = NativeTabBarBridgeAdapter(owner: self)
        tabDelegate = adapter
        IosNativeTabBarBridge.shared.attach(delegate: adapter)

        let compose = MainViewControllerKt.MainViewController(delegate: IosSystemSurfaces.shared, carPlay: NativeCarPlayDelegate.shared, screenCast: NativeScreenCastDelegate.shared, meterApps: NativeMeterApps.shared)
        composeController = compose
        if let first = viewControllers?.first {
            mountComposeView(into: first)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let selected = selectedViewController {
            mountComposeView(into: selected)
        }
    }

    deinit {
        if let adapter = tabDelegate {
            IosNativeTabBarBridge.shared.detach(delegate: adapter)
        }
    }

    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        mountComposeView(into: viewController)
        IosNativeTabBarBridge.shared.selectFromNative(index: Int32(selectedIndex))
    }

    fileprivate func applyKotlinSelectedTab(_ index: Int) {
        guard let vcs = viewControllers, index >= 0, index < vcs.count else { return }
        if selectedIndex != index {
            selectedIndex = index
            mountComposeView(into: vcs[index])
        }
    }

    fileprivate func applyTabBarVisibility(_ visible: Bool) {
        guard currentVisible != visible else { return }
        currentVisible = visible
        if #available(iOS 18.0, *) {
            setTabBarHidden(!visible, animated: true)
        } else {
            tabBar.isHidden = !visible
        }
    }

    fileprivate func applyDarkStyle(_ dark: Bool) {
        overrideUserInterfaceStyle = dark ? .dark : .light
    }

    /// 遵循苹果标准 UITabBarController 视图树：把唯一 Compose 视图控制器规范迁入当前激活的 Tab 宿主控制器，
    /// 保证 parent 与 superview 一致（避免 UIViewControllerHierarchyInconsistency 闪退），同时保持 Liquid Glass 折射与触摸分发正常。
    private func mountComposeView(into host: UIViewController) {
        guard let compose = composeController else { return }
        let target = host.view!
        if compose.parent === host && compose.view.superview === target {
            if compose.view.frame != target.bounds {
                compose.view.frame = target.bounds
            }
            return
        }
        if compose.parent != nil {
            compose.willMove(toParent: nil)
            compose.view.removeFromSuperview()
            compose.removeFromParent()
        }
        host.addChild(compose)
        compose.view.translatesAutoresizingMaskIntoConstraints = true
        compose.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        compose.view.frame = target.bounds
        target.addSubview(compose.view)
        compose.didMove(toParent: host)
    }
}

private final class NativeMeterApps: NSObject, IosMeterAppsDelegate {
    static let shared = NativeMeterApps()

    func wifiAddress() -> String? { ReceiverConfiguration.wifiIPv4Address() }

    func sign(seed: Data, challenge: Data) -> Data? {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { return nil }
        return try? key.signature(for: challenge)
    }
}