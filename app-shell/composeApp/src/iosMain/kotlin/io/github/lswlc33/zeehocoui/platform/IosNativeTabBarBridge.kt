package io.github.lswlc33.zeehocoui.platform

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Swift 宿主实现的原生 UITabBarController 回调基类（仅使用基础原始类型，避免 ObjC 泛型装箱问题）。 */
public open class IosNativeTabBarDelegate {
    public open fun onTabSelectedFromKotlin(index: Int) {}
    public open fun onVisibilityChanged(visible: Boolean) {}
    public open fun onDarkChanged(dark: Boolean) {}
}

/** Swift 原生 Liquid Glass UITabBarController 与 Compose DashboardPage 之间的双向状态桥接。 */
public object IosNativeTabBarBridge : NativeTabBarController {
    private val mutableTab = MutableStateFlow(0)
    private var delegate: IosNativeTabBarDelegate? = null
    private var lastVisible: Boolean = true
    private var lastDark: Boolean? = null

    override val selectedTab: StateFlow<Int> = mutableTab.asStateFlow()

    public val enabled: Boolean
        get() = delegate != null

    public fun attach(delegate: IosNativeTabBarDelegate) {
        this.delegate = delegate
        delegate.onTabSelectedFromKotlin(mutableTab.value)
        delegate.onVisibilityChanged(lastVisible)
        lastDark?.let { delegate.onDarkChanged(it) }
    }

    public fun detach(delegate: IosNativeTabBarDelegate) {
        if (this.delegate === delegate) this.delegate = null
    }

    /** 用户点击或滑动拖拽原生 iOS Liquid Glass UITabBar 切换标签页时由 Swift 调用。 */
    public fun selectFromNative(index: Int) {
        val clamped = index.coerceIn(0, 3)
        if (mutableTab.value != clamped) mutableTab.value = clamped
    }

    /** Compose HorizontalPager 手势滑页或代码切页时同步原生 UITabBar 选中状态。 */
    override fun setSelectedTab(index: Int) {
        val clamped = index.coerceIn(0, 3)
        if (mutableTab.value != clamped) mutableTab.value = clamped
        delegate?.onTabSelectedFromKotlin(clamped)
    }

    override fun setVisible(visible: Boolean) {
        lastVisible = visible
        delegate?.onVisibilityChanged(visible)
    }

    override fun setDark(dark: Boolean) {
        lastDark = dark
        delegate?.onDarkChanged(dark)
    }
}
