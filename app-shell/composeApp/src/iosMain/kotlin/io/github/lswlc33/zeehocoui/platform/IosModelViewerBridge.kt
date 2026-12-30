@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)

package io.github.lswlc33.zeehocoui.platform

import platform.WebKit.WKWebViewConfiguration

/** 接收 WKWebView 内 3D 车模加载状态（ready / error:* / progress:*）的回调接口。 */
public interface IosModelViewerStatusSink {
    public fun onStatus(status: String)
}

/** Swift 宿主实现的离线 3D 模型 WKWebView 配置器（挂载 zeeho-model:// 同源离线协议与消息通道）。 */
public open class IosModelViewerConfigurator {
    public open fun configure(
        configuration: WKWebViewConfiguration,
        rootDirPath: String,
        sink: IosModelViewerStatusSink,
    ) {}
}

/** Kotlin/iOS 3D 车模视图与 Swift 原生 WKURLSchemeHandler 之间的零侵入静态桥接。 */
public object IosModelViewerBridge {
    public const val SCHEME: String = "zeeho-model"
    public const val MESSAGE_NAME: String = "zeehoModel"

    private var configurator: IosModelViewerConfigurator? = null

    public val available: Boolean
        get() = configurator != null

    public fun attach(configurator: IosModelViewerConfigurator) {
        this.configurator = configurator
    }

    internal fun apply(
        configuration: WKWebViewConfiguration,
        rootDirPath: String,
        sink: IosModelViewerStatusSink,
    ) {
        configurator?.configure(configuration, rootDirPath, sink)
    }
}
