package io.github.lswlc33.zeehocoui.platform

import androidx.compose.runtime.staticCompositionLocalOf
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow

/** 原生底部导航栏展示形态：Hidden 完全隐藏、Expanded 完整四格悬浮胶囊、Collapsed 左下角液态玻璃圆形按钮。 */
public enum class NativeTabBarMode(public val code: Int) {
    Hidden(0),
    Expanded(1),
    Collapsed(2),
}

/**
 * 平台原生底部导航栏控制器：
 * - iOS 端由原生 UITabBarController 渲染系统级 iOS 26/27 Liquid Glass 悬浮胶囊底部栏，
 *   支持主页面上滑及进入二级菜单后自动收起为左下角圆形液态玻璃按钮；
 * - Android 端保持为 null，继续使用 COUI FloatingNavigationBar。
 */
public interface NativeTabBarController {
    public val selectedTab: StateFlow<Int>
    /** 二级页面展开底部栏并点击任意标签（含当前已选中标签）时发出目标索引，通知根导航回到对应主页。 */
    public val returnToRootTab: SharedFlow<Int>
    /** 主页面列表上滑收起标志：上滑收起为圆形按钮，下滑/回顶/点击圆球重新展开。 */
    public val homeScrollCollapsed: StateFlow<Boolean>
    public fun setSelectedTab(index: Int)
    public fun setVisible(visible: Boolean)
    public fun setMode(mode: NativeTabBarMode)
    public fun setHomeScrollCollapsed(collapsed: Boolean)
    public fun setDark(dark: Boolean)
}

public val LocalNativeTabBarController = staticCompositionLocalOf<NativeTabBarController?> { null }

/** 弹层（CouiBottomSheet / CouiOverlayDialog）打开时临时通知宿主隐藏原生底部栏，关闭时恢复。 */
public val LocalNativeTabBarOverlayHold = staticCompositionLocalOf<((Boolean) -> Unit)?> { null }
