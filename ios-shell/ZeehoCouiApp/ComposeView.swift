import CryptoKit
import SwiftUI
import UIKit
import WebKit
import ZeehoCoui

/// 使用普通根 UIViewController 同时托管：
/// 1) 唯一常驻的 Kotlin/Compose 主视图控制器（终身不迁移、不触发 removeFromParent / ON_DESTROY）；
/// 2) 上层透明透传的标准原生 UITabBarController，在 iOS 26/27 上原生渲染 Liquid Glass 液态玻璃浮动胶囊底部栏，
///    完全遵循 UIKit 视图控制器父子层级一致性规范，避免 UITabBarController.addChild 引发的层级断言闪退。
struct ComposeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        RootLiquidTabHostController()
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

private final class TransparentTabSlotController: UIViewController {
    override func loadView() {
        let placeholder = UIView()
        placeholder.backgroundColor = .clear
        placeholder.isOpaque = false
        placeholder.isUserInteractionEnabled = false
        view = placeholder
    }
}

/// 仅将触摸事件交给底部原生 UITabBar / Liquid Glass 液态玻璃胶囊区域，其余区域 100% 透传给底层 Compose 界面。
private final class PassthroughTabOverlayView: UIView {
    weak var tabController: UITabBarController?
    var isTabBarVisible = true

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isTabBarVisible, let tc = tabController, !tc.tabBar.isHidden, tc.tabBar.alpha > 0.01 else {
            return nil
        }
        guard let hit = super.hitTest(point, with: event) else {
            return nil
        }
        if hit === self || hit === tc.view {
            return nil
        }
        if let selectedView = tc.selectedViewController?.view,
           hit === selectedView || hit.isDescendant(of: selectedView) {
            return nil
        }
        if hit.isDescendant(of: tc.tabBar) {
            return hit
        }
        // 兼容 iOS 26/27 液态玻璃胶囊作为 tabBar 兄弟视图挂在 UITabBarController.view 下的场景：
        // 排除内容过渡容器，仅放行底部栏高度带内的系统交互视图
        let className = NSStringFromClass(type(of: hit))
        if className.contains("TransitionView") || className.contains("WrapperView") {
            return nil
        }
        let barHeight = max(tc.tabBar.frame.height, 84)
        let bottomBand = barHeight + safeAreaInsets.bottom + 24
        if point.y >= bounds.height - bottomBand {
            return hit
        }
        return nil
    }
}

private final class NativeTabBarBridgeAdapter: IosNativeTabBarDelegate {
    private weak var owner: RootLiquidTabHostController?

    init(owner: RootLiquidTabHostController) {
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

private final class RootLiquidTabHostController: UIViewController, UITabBarControllerDelegate {
    private var composeController: UIViewController?
    private let tabController = UITabBarController()
    private let overlayView = PassthroughTabOverlayView()
    private var tabDelegate: NativeTabBarBridgeAdapter?
    private var currentVisible = true

    override var childForStatusBarStyle: UIViewController? { composeController }
    override var childForStatusBarHidden: UIViewController? { composeController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { composeController }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        // 1. 先配置标准原生 UITabBarController（仅包含透明占位槽位，严禁向 UITabBarController 直接 addChild）
        tabController.delegate = self
        tabController.view.backgroundColor = .clear
        tabController.view.isOpaque = false
        tabController.tabBar.tintColor = .systemBlue

        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let specs: [(title: String, symbol: String, fallback: String)] = [
            (chinese ? "车辆" : "Vehicle", "car.fill", "bicycle"),
            (chinese ? "今日行程" : "Rides", "point.topleft.down.to.point.bottomright.curvepath.fill", "map.fill"),
            (chinese ? "参数" : "Params", "square.grid.2x2.fill", "square.grid.2x2"),
            (chinese ? "设置" : "Settings", "gearshape.fill", "gearshape"),
        ]
        tabController.viewControllers = specs.enumerated().map { idx, spec in
            let slot = TransparentTabSlotController()
            let image = UIImage(systemName: spec.symbol) ?? UIImage(systemName: spec.fallback)
            slot.tabBarItem = UITabBarItem(title: spec.title, image: image, tag: idx)
            return slot
        }

        // 2. 先挂载桥接再创建 Compose 主控制器，确保首帧即启用原生 Liquid Glass 底部栏与离线 3D 模型同源协议
        IosModelViewerBridge.shared.attach(configurator: NativeModelViewerConfigurator.shared)
        let adapter = NativeTabBarBridgeAdapter(owner: self)
        tabDelegate = adapter
        IosNativeTabBarBridge.shared.attach(delegate: adapter)

        // 3. 标准子控制器挂载底层 Compose（全屏常驻，永不迁出）
        let compose = MainViewControllerKt.MainViewController(delegate: IosSystemSurfaces.shared, carPlay: NativeCarPlayDelegate.shared, screenCast: NativeScreenCastDelegate.shared, meterApps: NativeMeterApps.shared)
        composeController = compose
        addChild(compose)
        compose.view.translatesAutoresizingMaskIntoConstraints = true
        compose.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        compose.view.frame = view.bounds
        view.addSubview(compose.view)
        compose.didMove(toParent: self)

        // 4. 在上层透明透传容器中标准挂载 UITabBarController，保证父子层级 100% 合法且完整折射底层画面
        overlayView.backgroundColor = .clear
        overlayView.isOpaque = false
        overlayView.tabController = tabController
        overlayView.translatesAutoresizingMaskIntoConstraints = true
        overlayView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlayView.frame = view.bounds
        view.addSubview(overlayView)

        addChild(tabController)
        tabController.view.translatesAutoresizingMaskIntoConstraints = true
        tabController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tabController.view.frame = overlayView.bounds
        overlayView.addSubview(tabController.view)
        tabController.didMove(toParent: self)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        composeController?.view.frame = view.bounds
        overlayView.frame = view.bounds
        tabController.view.frame = overlayView.bounds
    }

    deinit {
        if let adapter = tabDelegate {
            IosNativeTabBarBridge.shared.detach(delegate: adapter)
        }
    }

    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        IosNativeTabBarBridge.shared.selectFromNative(index: Int32(tabBarController.selectedIndex))
    }

    fileprivate func applyKotlinSelectedTab(_ index: Int) {
        guard let vcs = tabController.viewControllers, index >= 0, index < vcs.count else { return }
        if tabController.selectedIndex != index {
            tabController.selectedIndex = index
        }
    }

    fileprivate func applyTabBarVisibility(_ visible: Bool) {
        guard currentVisible != visible else { return }
        currentVisible = visible
        overlayView.isTabBarVisible = visible
        overlayView.isUserInteractionEnabled = visible
        let animate = view.window != nil
        if #available(iOS 18.0, *) {
            tabController.setTabBarHidden(!visible, animated: animate)
        } else {
            tabController.tabBar.isHidden = !visible
        }
    }

    fileprivate func applyDarkStyle(_ dark: Bool) {
        let style: UIUserInterfaceStyle = dark ? .dark : .light
        overrideUserInterfaceStyle = style
        tabController.overrideUserInterfaceStyle = style
    }
}

private final class NativeModelViewerSchemeHandler: NSObject, WKURLSchemeHandler {
    private let rootURL: URL

    init(rootPath: String) {
        self.rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL))
            return
        }
        let rel = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rel.isEmpty, !rel.contains("..") else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return
        }
        let fileURL = rootURL.appendingPathComponent(rel).standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard fileURL.path.hasPrefix(rootPrefix),
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return
        }
        let mime: String
        switch fileURL.pathExtension.lowercased() {
        case "html": mime = "text/html; charset=utf-8"
        case "js": mime = "application/javascript; charset=utf-8"
        case "wasm": mime = "application/wasm"
        case "glb": mime = "model/gltf-binary"
        case "gltf": mime = "model/gltf+json"
        case "json": mime = "application/json; charset=utf-8"
        default: mime = "application/octet-stream"
        }
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store",
        ]
        if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

private final class NativeModelViewerMessageHandler: NSObject, WKScriptMessageHandler {
    private let sink: IosModelViewerStatusSink

    init(sink: IosModelViewerStatusSink) {
        self.sink = sink
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String else { return }
        DispatchQueue.main.async { [sink] in
            sink.onStatus(status: text)
        }
    }
}

private final class NativeModelViewerConfigurator: IosModelViewerConfigurator {
    static let shared = NativeModelViewerConfigurator()

    override func configure(
        configuration: WKWebViewConfiguration,
        rootDirPath: String,
        sink: IosModelViewerStatusSink
    ) {
        configuration.setURLSchemeHandler(
            NativeModelViewerSchemeHandler(rootPath: rootDirPath),
            forURLScheme: IosModelViewerBridge.shared.SCHEME
        )
        configuration.userContentController.add(
            NativeModelViewerMessageHandler(sink: sink),
            name: IosModelViewerBridge.shared.MESSAGE_NAME
        )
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
