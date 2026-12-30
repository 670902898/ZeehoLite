import CryptoKit
import SwiftUI
import UIKit
import WebKit
import ZeehoCoui

/// 使用普通根 UIViewController 同时托管：
/// 1) 唯一常驻的 Kotlin/Compose 主视图控制器（终身不迁移、不触发 removeFromParent / ON_DESTROY）；
/// 2) 上层透明透传的标准原生 UITabBarController，在 iOS 26/27 上原生渲染 Liquid Glass 液态玻璃浮动胶囊底部栏；
/// 3) 左下角独立原生 Liquid Glass 圆形收起态按钮：主页面上滑或进入二级菜单时平滑收起为一个圆球，
///    同时彻底隐藏全屏透传容器以恢复 120Hz Direct-to-Display 渲染帧率；点击圆球可弹簧展开完整四格胶囊。
struct ComposeView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        RootLiquidTabHostController()
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}

private enum NativeTabMode: Int {
    case hidden = 0
    case expanded = 1
    case collapsed = 2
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
/// 当二级页面临时展开完整导航栏时，点击导航栏上方任意区域会在不拦截该次触摸的前提下自动收起回左下角圆球。
private final class PassthroughTabOverlayView: UIView {
    weak var tabController: UITabBarController?
    var isTabBarVisible = true
    var shouldCollapseOnOutsideTouch = false
    var onOutsideTouch: (() -> Void)?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isTabBarVisible, !isHidden, let tc = tabController, !tc.tabBar.isHidden, tc.tabBar.alpha > 0.01 else {
            return nil
        }
        guard let hit = super.hitTest(point, with: event) else {
            notifyOutsideIfNeeded()
            return nil
        }
        if hit === self || hit === tc.view {
            notifyOutsideIfNeeded()
            return nil
        }
        if let selectedView = tc.selectedViewController?.view,
           hit === selectedView || hit.isDescendant(of: selectedView) {
            notifyOutsideIfNeeded()
            return nil
        }
        if hit.isDescendant(of: tc.tabBar) {
            return hit
        }
        let className = NSStringFromClass(type(of: hit))
        if className.contains("TransitionView") || className.contains("WrapperView") {
            notifyOutsideIfNeeded()
            return nil
        }
        let barHeight = max(tc.tabBar.frame.height, 84)
        let bottomBand = barHeight + safeAreaInsets.bottom + 24
        if point.y >= bounds.height - bottomBand {
            return hit
        }
        notifyOutsideIfNeeded()
        return nil
    }

    private func notifyOutsideIfNeeded() {
        guard shouldCollapseOnOutsideTouch else { return }
        shouldCollapseOnOutsideTouch = false
        DispatchQueue.main.async { [weak self] in
            self?.onOutsideTouch?()
        }
    }
}

/// 左下角收起态原生 Liquid Glass 圆形按钮（iOS 26/27 使用 UIGlassEffect(style: .regular) + isInteractive，旧系统回退毛玻璃）。
private final class CollapsedGlassCircleButton: UIControl {
    static let diameter: CGFloat = 52

    private let effectView: UIVisualEffectView
    private let iconView = UIImageView()
    private let fallbackBorderLayer = CALayer()
    private let usesNativeGlass: Bool

    override init(frame: CGRect) {
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular)
            glass.isInteractive = true
            self.effectView = UIVisualEffectView(effect: glass)
            self.usesNativeGlass = true
        } else {
            self.effectView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
            self.usesNativeGlass = false
        }
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false

        effectView.isUserInteractionEnabled = false
        effectView.layer.cornerRadius = Self.diameter / 2
        effectView.clipsToBounds = true
        addSubview(effectView)

        if !usesNativeGlass {
            layer.shadowColor = UIColor.black.cgColor
            layer.shadowOpacity = 0.16
            layer.shadowRadius = 12
            layer.shadowOffset = CGSize(width: 0, height: 4)
            fallbackBorderLayer.cornerRadius = Self.diameter / 2
            fallbackBorderLayer.borderWidth = 0.5
            fallbackBorderLayer.borderColor = UIColor.separator.withAlphaComponent(0.35).cgColor
            effectView.layer.addSublayer(fallbackBorderLayer)
        }

        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .systemBlue
        iconView.isUserInteractionEnabled = false
        effectView.contentView.addSubview(iconView)
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        effectView.frame = bounds
        effectView.layer.cornerRadius = min(bounds.width, bounds.height) / 2
        fallbackBorderLayer.frame = effectView.bounds
        fallbackBorderLayer.cornerRadius = effectView.layer.cornerRadius
        let iconSide: CGFloat = 24
        iconView.frame = CGRect(
            x: (bounds.width - iconSide) / 2,
            y: (bounds.height - iconSide) / 2,
            width: iconSide,
            height: iconSide
        )
    }

    func setIcon(image: UIImage?, accessibilityLabel: String) {
        iconView.image = image
        self.accessibilityLabel = accessibilityLabel
    }

    override var isHighlighted: Bool {
        didSet {
            let scale: CGFloat = isHighlighted ? 0.90 : 1.0
            UIView.animate(withDuration: 0.18, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.transform = CGAffineTransform(scaleX: scale, y: scale)
            }
        }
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
            self?.owner?.applyTabBarMode(visible ? .expanded : .hidden)
        }
    }

    override func onModeChanged(mode: Int32) {
        let parsed = NativeTabMode(rawValue: Int(mode)) ?? .expanded
        DispatchQueue.main.async { [weak self] in
            self?.owner?.applyTabBarMode(parsed)
        }
    }

    override func onDarkChanged(dark: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.owner?.applyDarkStyle(dark)
        }
    }
}

private final class RootLiquidTabHostController: UIViewController, UITabBarControllerDelegate {
    private struct TabSpec {
        let title: String
        let symbol: String
        let fallback: String
    }

    private var composeController: UIViewController?
    private let tabController = UITabBarController()
    private let overlayView = PassthroughTabOverlayView()
    private let collapsedCircle = CollapsedGlassCircleButton()
    private var tabDelegate: NativeTabBarBridgeAdapter?
    private var tabSpecs: [TabSpec] = []
    private var currentMode: NativeTabMode = .expanded
    private var temporarilyExpandedOnCollapsed = false
    private var transitionEpoch = 0

    override var childForStatusBarStyle: UIViewController? { composeController }
    override var childForStatusBarHidden: UIViewController? { composeController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { composeController }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        // 1. 配置标准原生 UITabBarController（仅包含透明占位槽位，严禁向 UITabBarController 直接 addChild）
        tabController.delegate = self
        tabController.view.backgroundColor = .clear
        tabController.view.isOpaque = false
        tabController.tabBar.tintColor = .systemBlue

        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        tabSpecs = [
            TabSpec(title: chinese ? "车辆" : "Vehicle", symbol: "car.fill", fallback: "bicycle"),
            TabSpec(title: chinese ? "今日行程" : "Rides", symbol: "point.topleft.down.to.point.bottomright.curvepath.fill", fallback: "map.fill"),
            TabSpec(title: chinese ? "参数" : "Params", symbol: "square.grid.2x2.fill", fallback: "square.grid.2x2"),
            TabSpec(title: chinese ? "设置" : "Settings", symbol: "gearshape.fill", fallback: "gearshape"),
        ]
        tabController.viewControllers = tabSpecs.enumerated().map { idx, spec in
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

        // 4. 上层透明透传容器挂载原生 UITabBarController
        overlayView.backgroundColor = .clear
        overlayView.isOpaque = false
        overlayView.tabController = tabController
        overlayView.onOutsideTouch = { [weak self] in
            guard let self, self.currentMode == .collapsed, self.temporarilyExpandedOnCollapsed else { return }
            self.temporarilyExpandedOnCollapsed = false
            self.applyPresentation(animated: true)
        }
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

        // 5. 左下角收起态原生 Liquid Glass 圆形按钮（仅占 52x52，不覆盖页面其余区域）
        collapsedCircle.isHidden = true
        collapsedCircle.alpha = 0
        collapsedCircle.addTarget(self, action: #selector(handleCollapsedCircleTap), for: .touchUpInside)
        view.addSubview(collapsedCircle)
        updateCollapsedCircleIcon(for: tabController.selectedIndex)
        applyPresentation(animated: false)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        composeController?.view.frame = view.bounds
        overlayView.frame = view.bounds
        tabController.view.frame = overlayView.bounds
        let size = CollapsedGlassCircleButton.diameter
        let leftInset = max(view.safeAreaInsets.left, 0) + 20
        let bottomInset = max(view.safeAreaInsets.bottom, 16) + 4
        collapsedCircle.frame = CGRect(
            x: leftInset,
            y: view.bounds.height - bottomInset - size,
            width: size,
            height: size
        )
    }

    deinit {
        if let adapter = tabDelegate {
            IosNativeTabBarBridge.shared.detach(delegate: adapter)
        }
    }

    private func updateCollapsedCircleIcon(for index: Int) {
        guard index >= 0, index < tabSpecs.count else { return }
        let spec = tabSpecs[index]
        let config = UIImage.SymbolConfiguration(pointSize: 21, weight: .semibold)
        let img = UIImage(systemName: spec.symbol, withConfiguration: config)
            ?? UIImage(systemName: spec.fallback, withConfiguration: config)
        collapsedCircle.setIcon(image: img, accessibilityLabel: spec.title)
    }

    @objc private func handleCollapsedCircleTap() {
        guard currentMode == .collapsed else { return }
        // 主页面上滑收起时：通知 Kotlin 解除上滑收起态直接切回 .expanded；
        // 二级菜单页时：mode 维持 .collapsed，由宿主临时弹簧展开完整四格液态玻璃胶囊
        temporarilyExpandedOnCollapsed = true
        IosNativeTabBarBridge.shared.expandFromNative()
        applyPresentation(animated: true)
    }

    func tabBarController(_ tabBarController: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
        let idx = tabBarController.viewControllers?.firstIndex(of: viewController) ?? tabBarController.selectedIndex
        updateCollapsedCircleIcon(for: idx)
        if currentMode == .collapsed && temporarilyExpandedOnCollapsed {
            // 二级页面临时展开后点击任意 Tab（包含点击当前已选中 Tab）：立即退出二级页面返回对应主 Tab 首页
            temporarilyExpandedOnCollapsed = false
            tabBarController.selectedIndex = idx
            IosNativeTabBarBridge.shared.selectTabAndReturnToRoot(index: Int32(idx))
            return false
        }
        return true
    }

    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        let idx = tabBarController.selectedIndex
        updateCollapsedCircleIcon(for: idx)
        IosNativeTabBarBridge.shared.selectFromNative(index: Int32(idx))
    }

    fileprivate func applyKotlinSelectedTab(_ index: Int) {
        guard let vcs = tabController.viewControllers, index >= 0, index < vcs.count else { return }
        if tabController.selectedIndex != index {
            tabController.selectedIndex = index
        }
        updateCollapsedCircleIcon(for: index)
    }

    fileprivate func applyTabBarMode(_ mode: NativeTabMode) {
        if currentMode == mode {
            // 若在二级页面展开后 Kotlin 重新切到 .expanded，清理临时标记
            if mode != .collapsed && temporarilyExpandedOnCollapsed {
                temporarilyExpandedOnCollapsed = false
                applyPresentation(animated: view.window != nil)
            }
            return
        }
        currentMode = mode
        temporarilyExpandedOnCollapsed = false
        applyPresentation(animated: view.window != nil)
    }

    private func applyPresentation(animated: Bool) {
        transitionEpoch += 1
        let epoch = transitionEpoch

        let showFullBar = (currentMode == .expanded) || (currentMode == .collapsed && temporarilyExpandedOnCollapsed)
        let showCircle = (currentMode == .collapsed && !temporarilyExpandedOnCollapsed)

        overlayView.isTabBarVisible = showFullBar
        overlayView.isUserInteractionEnabled = showFullBar
        overlayView.shouldCollapseOnOutsideTouch = (currentMode == .collapsed && temporarilyExpandedOnCollapsed)

        if showFullBar {
            // 展开完整四格胶囊前恢复透传容器可见
            overlayView.isHidden = false
            tabController.view.isHidden = false
            if #available(iOS 18.0, *) {
                tabController.setTabBarHidden(false, animated: animated)
            } else {
                tabController.tabBar.isHidden = false
            }
        } else {
            if #available(iOS 18.0, *) {
                tabController.setTabBarHidden(true, animated: animated)
            } else {
                tabController.tabBar.isHidden = true
            }
            // 收起或隐藏时彻底隐藏全屏透传容器，释放 WindowServer 全屏离屏合成压力、恢复 120Hz 帧率
            if !animated {
                overlayView.isHidden = true
                tabController.view.isHidden = true
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
                    guard let self, self.transitionEpoch == epoch else { return }
                    if !self.overlayView.isTabBarVisible {
                        self.overlayView.isHidden = true
                        self.tabController.view.isHidden = true
                    }
                }
            }
        }

        if showCircle {
            updateCollapsedCircleIcon(for: tabController.selectedIndex)
            let wasHidden = collapsedCircle.isHidden || collapsedCircle.alpha < 0.05
            collapsedCircle.isHidden = false
            collapsedCircle.isUserInteractionEnabled = true
            if animated && wasHidden {
                collapsedCircle.alpha = 0
                collapsedCircle.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
                UIView.animate(
                    withDuration: 0.34,
                    delay: 0,
                    usingSpringWithDamping: 0.80,
                    initialSpringVelocity: 0.6,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.collapsedCircle.alpha = 1
                    self.collapsedCircle.transform = .identity
                }
            } else {
                collapsedCircle.alpha = 1
                collapsedCircle.transform = .identity
            }
        } else {
            collapsedCircle.isUserInteractionEnabled = false
            if animated && !collapsedCircle.isHidden {
                UIView.animate(
                    withDuration: 0.22,
                    delay: 0,
                    options: [.allowUserInteraction, .beginFromCurrentState, .curveEaseOut],
                    animations: {
                        self.collapsedCircle.alpha = 0
                        self.collapsedCircle.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
                    },
                    completion: { [weak self] _ in
                        guard let self, self.transitionEpoch == epoch else { return }
                        self.collapsedCircle.isHidden = true
                        self.collapsedCircle.transform = .identity
                    }
                )
            } else {
                collapsedCircle.alpha = 0
                collapsedCircle.isHidden = true
                collapsedCircle.transform = .identity
            }
        }
    }

    fileprivate func applyDarkStyle(_ dark: Bool) {
        let style: UIUserInterfaceStyle = dark ? .dark : .light
        overrideUserInterfaceStyle = style
        tabController.overrideUserInterfaceStyle = style
        collapsedCircle.overrideUserInterfaceStyle = style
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

        let total = data.count
        var statusCode = 200
        var payload = data
        var headers: [String: String] = [
            "Content-Type": mime,
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store",
        ]
        if let rangeHeader = urlSchemeTask.request.value(forHTTPHeaderField: "Range"),
           rangeHeader.hasPrefix("bytes="), total > 0 {
            let spec = rangeHeader.dropFirst("bytes=".count).split(separator: ",").first ?? ""
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 {
                let start = Int(parts[0]) ?? 0
                let end = parts[1].isEmpty ? (total - 1) : min(Int(parts[1]) ?? (total - 1), total - 1)
                if start >= 0 && start <= end && end < total {
                    statusCode = 206
                    payload = data.subdata(in: start..<(end + 1))
                    headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
                }
            }
        }
        headers["Content-Length"] = "\(payload.count)"

        if let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(payload)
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
