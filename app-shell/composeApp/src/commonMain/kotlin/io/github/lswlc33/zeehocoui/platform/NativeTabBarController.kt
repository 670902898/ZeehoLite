package io.github.lswlc33.zeehocoui.platform

import androidx.compose.runtime.staticCompositionLocalOf
import kotlinx.coroutines.flow.StateFlow

/**
 * 平台原生底部导航栏控制器：
 * - iOS 端由原生 UITabBarController 渲染系统级 iOS 26/27 Liquid Glass 悬浮胶囊导航栏；
 * - Android 端保持为 null，继续使用 COUI FloatingNavigationBar。
 */
public interface NativeTabBarController {
    public val selectedTab: StateFlow<Int>
    public fun setSelectedTab(index: Int)
    public fun setVisible(visible: Boolean)
    public fun setDark(dark: Boolean)
}

public val LocalNativeTabBarController = staticCompositionLocalOf<NativeTabBarController?> { null }

/** 弹层（CouiBottomSheet / CouiOverlayDialog）打开时临时通知宿主隐藏原生底部栏，关闭时恢复。 */
public val LocalNativeTabBarOverlayHold = staticCompositionLocalOf<((Boolean) -> Unit)?> { null }
