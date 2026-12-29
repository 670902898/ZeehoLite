@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)

package io.github.lswlc33.zeehocoui.platform

import platform.UIKit.UIView

/** Host-side seam for the system ReplayKit picker, Broadcast Upload extension, and offscreen navigation cast. */
public open class IosScreenCastDelegate {
    public open val pickerView: UIView get() = UIView()
    public open val previewView: UIView get() = UIView()
    public open val targetAvailable: Boolean get() = false
    public open fun start(): Boolean = false
    public open fun stop(): Boolean = false
    public open fun status(): Int = 0
    public open fun hasPreviewFrame(): Boolean = false

    // iOS 离屏地图导航推流（MapKit MKMapSnapshotter + CoreGraphics HUD + VideoToolbox H.264 + CastWire TCP）
    public open val navigationPreviewView: UIView get() = UIView()
    public open fun startNavigationCast(argsJson: String): Boolean = false
    public open fun updateNavigationHud(argsJson: String) {}
    public open fun stopNavigationCast(): Boolean = false
    public open fun isNavigationCastRunning(): Boolean = false
    public open fun isNavigationVehicleConnected(): Boolean = false
    public open fun navigationSpeedKph(): Double = -1.0
    public open fun navigationLogs(): List<String> = emptyList()
}
