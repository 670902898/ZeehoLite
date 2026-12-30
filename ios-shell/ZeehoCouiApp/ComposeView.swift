import Combine
import SwiftUI
import UIKit

/// 纯 Swift 根容器：
/// 1) 底层全屏常驻 UIHostingController(rootView: NativeRootView())，100% 原生 Metal 120Hz SwiftUI 渲染；
/// 2) 上层仅拦截底部导航条区域的透明透传标准 UITabBarController，在 iOS 26/27 上呈现真正原生的 Liquid Glass 液态玻璃浮动四格胶囊；
/// 3) 左下角独立原生 UIGlassEffect 液态玻璃圆形收起按钮（52×52pt）：进入任何二级菜单或主页面上滑浏览时，
///    平滑弹簧收起为一个左下角液态圆球并彻底隐藏透传容器（零掉帧）；点击圆球可随时弹簧展开四格胶囊一键跳回任意首页。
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

/// 仅将底部原生 UITabBar / Liquid Glass 胶囊区域的触摸交给 UITabBarController，其余区域 100% 透传给底层 SwiftUI NavigationStack。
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

/// 左下角收起态原生 Liquid Glass 圆形按钮（iOS 26/27 原生 UIGlassEffect(style: .regular) + isInteractive）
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
        let iconSide: CGFloat = 23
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
            UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                self.transform = CGAffineTransform(scaleX: scale, y: scale)
            }
        }
    }
}

private final class RootLiquidTabHostController: UIViewController, UITabBarControllerDelegate {
    private struct TabSpec {
        let title: String
        let symbol: String
        let fallback: String
    }

    private var hostingController: UIHostingController<NativeRootView>?
    private let tabController = UITabBarController()
    private let overlayView = PassthroughTabOverlayView()
    private let collapsedCircle = CollapsedGlassCircleButton()
    private var tabSpecs: [TabSpec] = []
    private var currentMode: NativeTabMode = .expanded
    private var temporarilyExpandedOnCollapsed = false
    private var transitionEpoch = 0
    private var cancellables = Set<AnyCancellable>()

    override var childForStatusBarStyle: UIViewController? { hostingController }
    override var childForStatusBarHidden: UIViewController? { hostingController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { hostingController }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        // 1. 配置标准四格原生 UITabBarController（车辆 / 今日行程 / 参数 / 设置）
        tabController.delegate = self
        tabController.view.backgroundColor = .clear
        tabController.view.isOpaque = false
        tabController.tabBar.tintColor = .systemBlue

        tabSpecs = [
            TabSpec(title: "车辆", symbol: "car.fill", fallback: "bicycle"),
            TabSpec(title: "今日行程", symbol: "point.topleft.down.to.point.bottomright.curvepath.fill", fallback: "map.fill"),
            TabSpec(title: "参数", symbol: "square.grid.2x2.fill", fallback: "square.grid.2x2"),
            TabSpec(title: "设置", symbol: "gearshape.fill", fallback: "gearshape"),
        ]
        tabController.viewControllers = tabSpecs.enumerated().map { idx, spec in
            let slot = TransparentTabSlotController()
            let image = UIImage(systemName: spec.symbol) ?? UIImage(systemName: spec.fallback)
            slot.tabBarItem = UITabBarItem(title: spec.title, image: image, tag: idx)
            return slot
        }

        // 2. 挂载纯 SwiftUI 根视图
        let host = UIHostingController(rootView: NativeRootView())
        hostingController = host
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = true
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.frame = view.bounds
        view.addSubview(host.view)
        host.didMove(toParent: self)

        // 3. 上层透明透传容器挂载原生 Liquid Glass UITabBarController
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

        // 4. 左下角收起态原生 Liquid Glass 圆球按钮
        collapsedCircle.isHidden = true
        collapsedCircle.alpha = 0
        collapsedCircle.addTarget(self, action: #selector(handleCollapsedCircleTap), for: .touchUpInside)
        view.addSubview(collapsedCircle)
        updateCollapsedCircleIcon(for: 0)
        applyPresentation(animated: false)

        // 5. 订阅纯 Swift 全局状态，零延迟驱动液态玻璃展开 / 圆球收起 / 全屏隐藏
        bindState()
    }

    private func bindState() {
        let appState = NativeAppState.shared

        appState.$activeTabIndex
            .receive(on: RunLoop.main)
            .sink { [weak self] idx in
                guard let self else { return }
                if self.tabController.selectedIndex != idx, idx >= 0, idx < self.tabSpecs.count {
                    self.tabController.selectedIndex = idx
                }
                self.updateCollapsedCircleIcon(for: idx)
                self.recomputeMode(appState: appState)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            appState.isLoggedInPublisher,
            appState.$subpageDepthByTab,
            appState.$homeScrolledDownCollapse,
            appState.$isFullscreenOverlayPresented
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            guard let self else { return }
            self.recomputeMode(appState: appState)
        }
        .store(in: &cancellables)
    }

    private func recomputeMode(appState: NativeAppState) {
        if !appState.isLoggedIn || appState.isFullscreenOverlayPresented {
            applyTabBarMode(.hidden)
            return
        }
        let depth = appState.subpageDepthByTab[appState.activeTabIndex] ?? 0
        if depth > 0 || appState.homeScrolledDownCollapse {
            applyTabBarMode(.collapsed)
        } else {
            applyTabBarMode(.expanded)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        hostingController?.view.frame = view.bounds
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
        let appState = NativeAppState.shared
        let depth = appState.subpageDepthByTab[appState.activeTabIndex] ?? 0
        if depth == 0 && appState.homeScrolledDownCollapse {
            // 主页面上滑收起态：点击圆球直接恢复完整液态玻璃导航栏
            appState.homeScrolledDownCollapse = false
            return
        }
        // 二级菜单页：弹簧临时展开四格液态玻璃胶囊
        temporarilyExpandedOnCollapsed = true
        applyPresentation(animated: true)
    }

    func tabBarController(_ tabBarController: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
        let idx = tabBarController.viewControllers?.firstIndex(of: viewController) ?? tabBarController.selectedIndex
        let appState = NativeAppState.shared
        updateCollapsedCircleIcon(for: idx)

        if currentMode == .collapsed && temporarilyExpandedOnCollapsed {
            temporarilyExpandedOnCollapsed = false
            tabBarController.selectedIndex = idx
            appState.homeScrolledDownCollapse = false
            appState.activeTabIndex = idx
            appState.subpageDepthByTab[idx] = 0
            appState.popToRootTrigger = UUID()
            applyPresentation(animated: true)
            return false
        }

        if appState.activeTabIndex == idx {
            appState.homeScrolledDownCollapse = false
            appState.subpageDepthByTab[idx] = 0
            appState.popToRootTrigger = UUID()
        } else {
            appState.homeScrolledDownCollapse = false
            appState.activeTabIndex = idx
        }
        return true
    }

    private func applyTabBarMode(_ mode: NativeTabMode) {
        if currentMode == mode {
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
}

extension NativeAppState {
    var isLoggedInPublisher: AnyPublisher<Bool, Never> {
        $accountSnapshot
            .map { snap in
                let acc = snap.accounts.first(where: { $0.id == snap.activeAccountId }) ?? snap.accounts.first
                return !(acc?.token ?? "").isEmpty
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}
