package io.github.lswlc33.zeehocoui.platform

import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow

/** Swift 宿主实现的原生 UITabBarController 回调基类（仅使用基础原始类型，避免 ObjC 泛型装箱问题）。 */
public open class IosNativeTabBarDelegate {
    public open fun onTabSelectedFromKotlin(index: Int) {}
    public open fun onVisibilityChanged(visible: Boolean) {}
    /** 0 = Hidden（隐藏），1 = Expanded（完整四格胶囊），2 = Collapsed（左下角液态玻璃圆形按钮）。 */
    public open fun onModeChanged(mode: Int) {}
    public open fun onDarkChanged(dark: Boolean) {}
}

/** Swift 原生 Liquid Glass UITabBarController 与 Compose DashboardPage 之间的双向状态桥接。 */
public object IosNativeTabBarBridge : NativeTabBarController {
    private val mutableTab = MutableStateFlow(0)
    private val mutableReturnToRoot = MutableSharedFlow<Int>(extraBufferCapacity = 4)
    private val mutableHomeScrollCollapsed = MutableStateFlow(false)
    private var delegate: IosNativeTabBarDelegate? = null
    private var lastVisible: Boolean = true
    private var lastMode: NativeTabBarMode = NativeTabBarMode.Expanded
    private var lastDark: Boolean? = null

    override val selectedTab: StateFlow<Int> = mutableTab.asStateFlow()
    override val returnToRootTab: SharedFlow<Int> = mutableReturnToRoot.asSharedFlow()
    override val homeScrollCollapsed: StateFlow<Boolean> = mutableHomeScrollCollapsed.asStateFlow()

    public val enabled: Boolean
        get() = delegate != null

    public fun attach(delegate: IosNativeTabBarDelegate) {
        this.delegate = delegate
        delegate.onTabSelectedFromKotlin(mutableTab.value)
        delegate.onVisibilityChanged(lastVisible)
        delegate.onModeChanged(lastMode.code)
        lastDark?.let { delegate.onDarkChanged(it) }
    }

    public fun detach(delegate: IosNativeTabBarDelegate) {
        if (this.delegate === delegate) this.delegate = null
    }

    /** 用户点击或滑动拖拽原生 iOS Liquid Glass UITabBar 切换标签页时由 Swift 调用。 */
    public fun selectFromNative(index: Int) {
        val clamped = index.coerceIn(0, 3)
        mutableHomeScrollCollapsed.value = false
        if (mutableTab.value != clamped) mutableTab.value = clamped
    }

    /** 用户在二级页面点击展开的底部栏任意标签时由 Swift 调用：回到首页并切换到目标标签。 */
    public fun selectTabAndReturnToRoot(index: Int) {
        val clamped = index.coerceIn(0, 3)
        mutableHomeScrollCollapsed.value = false
        if (mutableTab.value != clamped) mutableTab.value = clamped
        mutableReturnToRoot.tryEmit(clamped)
    }

    /** 用户点击左下角收起态圆形液态玻璃按钮时由 Swift 调用：若当前在主页面则取消上滑收起状态。 */
    public fun expandFromNative() {
        if (mutableHomeScrollCollapsed.value) {
            mutableHomeScrollCollapsed.value = false
        }
    }

    /** Compose HorizontalPager 手势滑页或代码切页时同步原生 UITabBar 选中状态。 */
    override fun setSelectedTab(index: Int) {
        val clamped = index.coerceIn(0, 3)
        if (mutableTab.value != clamped) mutableTab.value = clamped
        delegate?.onTabSelectedFromKotlin(clamped)
    }

    override fun setVisible(visible: Boolean) {
        lastVisible = visible
        val mode = if (visible) NativeTabBarMode.Expanded else NativeTabBarMode.Hidden
        lastMode = mode
        delegate?.onVisibilityChanged(visible)
        delegate?.onModeChanged(mode.code)
    }

    override fun setMode(mode: NativeTabBarMode) {
        lastMode = mode
        lastVisible = mode != NativeTabBarMode.Hidden
        delegate?.onModeChanged(mode.code)
    }

    override fun setHomeScrollCollapsed(collapsed: Boolean) {
        if (mutableHomeScrollCollapsed.value != collapsed) {
            mutableHomeScrollCollapsed.value = collapsed
        }
    }

    override fun setDark(dark: Boolean) {
        lastDark = dark
        delegate?.onDarkChanged(dark)
    }
}
